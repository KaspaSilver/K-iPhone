import Foundation

/// K has no Nextcloud of its own since 5.6 (owner, 2026-12-19): no connection, no contacts sync, nothing sent
/// through one. A Nextcloud link someone else sends still shows as a photo, video or voice note (`LinkPreviewService`).
///
/// What a connection left on this phone goes once: each saved login's app password is revoked on its server
/// (owner: "Revoke and forget"), then the login and every `kachat_nextcloud…` setting are deleted. Files on the
/// server stay. A server that can't be reached is tried again on later launches, and forgotten after the fifth.
@MainActor
enum NextcloudRetirement {
    private static let triesKey = "kachat_nextcloud_retire_tries"
    private static let lastTryKey = "kachat_nextcloud_retire_last_try"
    private static let maxTries = 5
    /// At most one try counted a day: background launches and a phone offline for an afternoon don't use the five up
    /// (audit 2026-12-19).
    private static let tryGap: TimeInterval = 20 * 3600
    private static var running = false

    /// The saved login: only what a revoke needs.
    private struct Login: Decodable {
        let serverURLString: String
        let username: String
        let appPassword: String
    }

    static func run() {
        guard !running else { return }
        let logins = KeychainService.shared.storedNextcloudLogins()
        guard !logins.isEmpty else {
            forgetSettings()
            return
        }
        running = true
        let defaults = UserDefaults.standard
        var tries = defaults.integer(forKey: triesKey)
        if Date().timeIntervalSince1970 - defaults.double(forKey: lastTryKey) >= tryGap {
            tries += 1
            defaults.set(tries, forKey: triesKey)
            defaults.set(Date().timeIntervalSince1970, forKey: lastTryKey)
        }
        Task {
            var left = 0
            for login in logins {
                if await revoke(login.data) || tries >= maxTries {
                    KeychainService.shared.deleteNextcloudLogin(keyName: login.keyName)
                } else {
                    left += 1
                }
            }
            if left == 0 { forgetSettings() }
            running = false
        }
    }

    /// True when the server confirmed it (200) or answered 401 (that password no longer works). A login that
    /// can't be read has nothing to revoke, and one that isn't https is forgotten unsent: the password never goes in the
    /// clear, nor along a redirect (audit 2026-12-19).
    private static func revoke(_ data: Data) async -> Bool {
        guard let login = try? JSONDecoder().decode(Login.self, from: data),
              let server = URL(string: login.serverURLString), server.host != nil else { return true }
        guard server.scheme?.lowercased() == "https" else { return true }
        var request = URLRequest(url: server.appendingPathComponent("ocs/v2.php/core/apppassword"))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 20
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        let token = Data("\(login.username):\(login.appPassword)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            AppLog.log("%@", "[Nextcloud] Retiring: app password revoke answered HTTP \(status)")
            return status == 200 || status == 401
        } catch {
            AppLog.log("%@", "[Nextcloud] Retiring: app password revoke failed: \(error.localizedDescription)")
            return false
        }
    }

    /// No cookies or cache, and redirects refused, so the Authorization header goes only to the server named.
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func forgetSettings() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("kachat_nextcloud") {
            defaults.removeObject(forKey: key)
        }
    }
}
