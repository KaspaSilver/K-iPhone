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
    private static let maxTries = 5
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
        let tries = UserDefaults.standard.integer(forKey: triesKey) + 1
        UserDefaults.standard.set(tries, forKey: triesKey)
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
    /// can't be read has nothing to revoke.
    private static func revoke(_ data: Data) async -> Bool {
        guard let login = try? JSONDecoder().decode(Login.self, from: data),
              let server = URL(string: login.serverURLString), server.host != nil else { return true }
        var request = URLRequest(url: server.appendingPathComponent("ocs/v2.php/core/apppassword"))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 20
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        let token = Data("\(login.username):\(login.appPassword)".utf8).base64EncodedString()
        request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            AppLog.log("%@", "[Nextcloud] Retiring: app password revoke answered HTTP \(status)")
            return status == 200 || status == 401
        } catch {
            AppLog.log("%@", "[Nextcloud] Retiring: app password revoke failed: \(error.localizedDescription)")
            return false
        }
    }

    private static func forgetSettings() {
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("kachat_nextcloud") {
            defaults.removeObject(forKey: key)
        }
    }
}
