import Foundation
import WebKit

/// HTTP for Trestly's wallet logic in the hidden core page (tools/kusdt-wallet/src/shims.ts replaces
/// its `fetch` with this). Only https, and only to:
/// - the public Kaspa node resolvers their node client asks (`<name>.kaspa.stream`, `.red`, `.green`,
///   `.blue`, the same rule as kusdt-open's `NODE_HOST`), and
/// - the Trestly API host set in Settings > Advanced > Connection Settings > Trestly.
/// Anything else is refused, and so is a redirect to anywhere else (each hop is checked again).
/// Requests carry at most 64 KB; answers are read only up to 4 MB.
@MainActor
final class KusdtNetRelay: NSObject, WKScriptMessageHandlerWithReply {
    private nonisolated static let resolverHost = try! NSRegularExpression(pattern: "^[a-z0-9-]+\\.kaspa\\.(stream|red|green|blue)$")
    private nonisolated static let maxBytes = 4 * 1024 * 1024
    private static let maxRequestBytes = 64 * 1024

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }()

    nonisolated static func allowed(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return false }
        if let api = URL(string: AppSettings.load().trestlyAPIURL)?.host?.lowercased(), host == api { return true }
        let range = NSRange(host.startIndex..., in: host)
        return resolverHost.firstMatch(in: host, range: range) != nil
    }

    /// Follows a redirect only to an allowed address: the first URL's check must hold for every hop.
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if let url = request.url, KusdtNetRelay.allowed(url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any],
              let text = body["url"] as? String, text.count <= 2048, let url = URL(string: text) else {
            return (["error": "bad request"], nil)
        }
        guard Self.allowed(url) else {
            AppLog.log("[kUSDT] wallet logic asked for %@: refused", url.host ?? "?")
            return (["error": "K doesn't let this reach \(url.host ?? "that address")."], nil)
        }
        let method = ((body["method"] as? String) ?? "GET").uppercased()
        guard method == "GET" || method == "POST" else { return (["error": "method not allowed"], nil) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in (body["headers"] as? [String: String]) ?? [:] {
            let k = key.lowercased()
            // only what a JSON API needs: never cookies or credentials
            if (k == "content-type" || k == "accept"), value.count <= 200 { request.setValue(value, forHTTPHeaderField: key) }
        }
        if method == "POST", let payload = body["body"] as? String {
            guard payload.utf8.count <= Self.maxRequestBytes else { return (["error": "request too long"], nil) }
            request.httpBody = Data(payload.utf8)
        }
        do {
            let answer = try await Self.fetch(request)
            guard case .body(let http, let data) = answer else {
                if case .tooLong = answer { return (["error": "answer too long"], nil) }
                return (["error": "no answer"], nil)
            }
            var headers: [String: String] = ["content-length": String(data.count)]
            if let type = http.value(forHTTPHeaderField: "Content-Type") { headers["content-type"] = type }
            if let etag = http.value(forHTTPHeaderField: "ETag") { headers["etag"] = etag }
            return (["status": http.statusCode, "headers": headers, "body": String(decoding: data, as: UTF8.self)], nil)
        } catch {
            return (["error": error.localizedDescription], nil)
        }
    }

    private enum Answer {
        case noAnswer
        case tooLong
        case body(HTTPURLResponse, Data)
    }

    /// Reads the answer off the main actor, up to the cap and no further, whatever the server says its length is
    /// (audit 2026-12-10 L6: it was read a byte at a time on the main actor).
    private nonisolated static func fetch(_ request: URLRequest) async throws -> Answer {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { return .noAnswer }
        if http.expectedContentLength > Int64(maxBytes) { return .tooLong }
        var data = Data()
        data.reserveCapacity(max(0, min(Int(http.expectedContentLength), maxBytes)))
        var chunk = [UInt8]()
        chunk.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == 64 * 1024 {
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                if data.count > maxBytes { return .tooLong }
            }
        }
        data.append(contentsOf: chunk)
        if data.count > maxBytes { return .tooLong }
        return .body(http, data)
    }
}

/// `chrome.storage.local` for Trestly's wallet logic: what it keeps between runs (the liquidity
/// positions it made, coins it knows, transactions it's following), per network and owner key.
/// Kept as one JSON file in Application Support (not UserDefaults: it can grow), 2 MB at most in
/// all, only keys starting `kusdt.`. Nothing secret goes in it: their code keeps keys elsewhere,
/// and K hands a key in only for one call. An account's entries go with the account
/// (`forget(ownerHex:)`, from `TokenWallet.forgetLocalData`).
@MainActor
final class KusdtStoreRelay: NSObject, WKScriptMessageHandlerWithReply {
    private static let legacyDefaultsKey = "kusdt_wallet_store"
    private static let maxEntryBytes = 512 * 1024
    private static let maxTotalBytes = 2 * 1024 * 1024

    /// Each value as its JSON text, by key.
    private static var cache: [String: String]?

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("kusdt-wallet-store.json")
    }

    /// The file is there but couldn't be read or decoded this run (before the first unlock, or damaged): nothing is
    /// written over it for the rest of the session (audit 2026-12-17-2: an empty copy was cached and the next write
    /// wiped it). A later read that works lifts it.
    private static var writesRefused = false

    private static func loadStore() -> [String: String] {
        if let cache { return cache }
        var stored: [String: String] = [:]
        if let url = fileURL, FileManager.default.fileExists(atPath: url.path) {
            let raw = try? Data(contentsOf: url)
            if let bytes = raw, let decoded = try? JSONDecoder().decode([String: String].self, from: bytes) {
                stored = decoded
                writesRefused = false
            } else if raw != nil {
                // read but damaged: copied aside, then started fresh, as `SavedList` does for lists. Refusing every write for
                // good would have lost everything Trestly keeps from then on (audit 2026-12-17-2).
                SavedList.setAside(fileAt: url)
                AppLog.log("[kUSDT] the wallet store couldn't be decoded: kept aside, starting fresh")
                writesRefused = false
            } else {
                // not read at all (the phone not yet unlocked): read again next time; nothing cached, nothing written
                if !writesRefused { AppLog.log("[kUSDT] the wallet store couldn't be read: no writes to it until it can be") }
                writesRefused = true
                return [:]
            }
        }
        // the first builds kept it in UserDefaults: moved over once
        if let legacy = UserDefaults.standard.dictionary(forKey: legacyDefaultsKey) as? [String: String] {
            stored.merge(legacy) { current, _ in current }
            UserDefaults.standard.removeObject(forKey: legacyDefaultsKey)
            save(stored)
        }
        cache = stored
        return stored
    }

    /// False when nothing was written: the saved file couldn't be read this session (`writesRefused`).
    @discardableResult
    private static func save(_ values: [String: String]) -> Bool {
        guard !writesRefused else {
            AppLog.log("[kUSDT] the wallet store wasn't written: its file couldn't be read this session")
            return false
        }
        cache = values
        guard let url = fileURL, let data = try? JSONEncoder().encode(values) else { return true }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return true
    }

    /// Drops what Trestly's code kept for one owner key: entries named after it, and records in
    /// lists (positions) that name it as their owner.
    static func forget(ownerHex: String) {
        let owner = ownerHex.lowercased()
        var all = loadStore()
        for (key, text) in all {
            if key.lowercased().contains(owner) {
                all[key] = nil
            } else if text.lowercased().contains(owner),
                      let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] {
                let kept = list.filter { (($0["owner"] as? String)?.lowercased() ?? "") != owner }
                if let data = try? JSONSerialization.data(withJSONObject: kept) {
                    all[key] = String(decoding: data, as: UTF8.self)
                }
            }
        }
        save(all)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return (["error": "bad request"], nil)
        }
        switch op {
        case "get":
            let keys = ((body["keys"] as? [String]) ?? []).prefix(64)
            let all = Self.loadStore()
            var value: [String: Any] = [:]
            for key in keys {
                if let text = all[key], let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) {
                    value[key] = parsed
                }
            }
            return (["value": value], nil)
        case "set":
            var all = Self.loadStore()
            for (key, value) in (body["values"] as? [String: Any]) ?? [:] {
                guard key.hasPrefix("kusdt."), key.count <= 256, !(value is NSNull),
                      JSONSerialization.isValidJSONObject([value]),
                      let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                      data.count <= Self.maxEntryBytes else { continue }
                all[key] = String(decoding: data, as: UTF8.self)
            }
            // over the total cap: refuse the write rather than grow without bound
            guard all.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= Self.maxTotalBytes else {
                return (["error": "store full"], nil)
            }
            guard Self.save(all) else { return (["error": "store unavailable"], nil) }
            return (["value": [:]], nil)
        case "remove":
            var all = Self.loadStore()
            for key in ((body["keys"] as? [String]) ?? []) where key.hasPrefix("kusdt.") { all[key] = nil }
            guard Self.save(all) else { return (["error": "store unavailable"], nil) }
            return (["value": [:]], nil)
        default:
            return (["error": "bad op"], nil)
        }
    }
}
