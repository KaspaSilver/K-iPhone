import Foundation
import UIKit
import WebKit
import CryptoKit

/// Trestly's own kUSDT transaction builders (kusdt-open `bridge/packages/core/pkg-web`, the same
/// WebAssembly their wallet runs), run inside KaChat as in KaPay (owner's call, 2026-11-19): a KCC-20 input's
/// unlock script and compute budget come from running the token contract, which only their
/// runtime does exactly.
///
/// How it's kept safe:
/// - The three files ship in the app (`Resources/KusdtCore/`) and are checked against the SHA-256s
///   below before anything loads; the WebAssembly's is the one in kusdt-open's PROVENANCE.json.
/// - They're served only through a private scheme (`kusdt-core://`) to a hidden, non-persistent web
///   view that's never shown and navigates nowhere else.
/// - K hands it one request at a time (`run`) and reads back the signed transaction. A key goes
///   in only for the address being spent from, and only for that call.
/// - Trestly's wallet logic for the pool (`kusdt-wallet.js`, `wallet(_:request:)`) runs beside it for
///   trades on Trestly's site. Its HTTP goes through `KusdtNetRelay` (the Kaspa resolvers and the
///   Trestly API only); its node client opens a WebSocket to the public Kaspa node a resolver names
///   (wss://<name>.kaspa.stream, .red, .green or .blue, as their code requires).
@MainActor
final class KusdtCore: NSObject {
    static let shared = KusdtCore()

    /// kusdt-open b70707c: `kusdt_wasm_bg.wasm` (PROVENANCE.json `wasm`), its loader, and K's page,
    /// by the name the page asks for: the bundle file (the loader ships as `.js.txt`, so Xcode copies
    /// it rather than treating it as source) and its SHA-256.
    private static let pinned: [String: (resource: String, ext: String, sha256: String)] = [
        "kusdt_wasm_bg.wasm": ("kusdt_wasm_bg", "wasm", "a7be48e962dab57902924ea71fbad31b073cd2ba2197ebcf0de83b0f2a54fd53"),
        "kusdt_wasm.js": ("kusdt_wasm.js", "txt", "be01841b7f2eb700acb38c7b36b9faef7d3deeefb7c86a233731afef0052dc78"),
        "kusdt-core.html": ("kusdt-core", "html", "b745a9a272cbf8fc593bea189af02f8ab4602c5f5a8c6317ae903e2ef12b8dc2"),
        // Trestly's own wallet logic for the pool (wallet/extension/src/kusdt at b70707c), bundled by
        // tools/kusdt-wallet (build.mjs prints this hash).
        "kusdt-wallet.js": ("kusdt-wallet.js", "txt", "6631a35d5c0fc2ceb00ac08611379442e6a8fe75aec36dbcb530343ffd439cb2"),
    ]
    private static let scheme = "kusdt-core"

    enum CoreError: LocalizedError {
        case unavailable(String)
        case refused(String)
        /// A trade's `execute` gave no answer (it ran out of time, or the hidden page died) after
        /// Trestly's code had the key: it may have sent the trade, so the caller holds the address
        /// (audit 2026-11-21, #1).
        case maybeSent(String)

        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why
            case .refused(let why): return why
            case .maybeSent(let why): return why
            }
        }
    }

    private var webView: WKWebView?
    private var files: [String: Data] = [:]
    private var ready = false
    private var waiting: [CheckedContinuation<Void, Error>] = []
    private var loadError: String?
    /// Trestly's wallet logic (`window.kapayWallet`): loaded after the core, so a failure there never
    /// stops kUSDT sends.
    private var walletReady = false
    private var walletError: String?
    private var walletWaiting: [CheckedContinuation<Void, Error>] = []
    /// The pinned files are being checked (off the main thread) before the page exists.
    private var starting = false
    /// When the last start failed: a later call tries again after a short pause, so one failure
    /// (a page killed in the background, a slow start) doesn't turn kUSDT off for the session.
    private var loadFailedAt: Date?

    /// How long the page may take to come up, and the longest any one call may take: a review or
    /// trade never spins forever (audit, 2026-11-20). Execute covers Trestly's own waits (the pool
    /// coin aging up to a minute, then up to 30 s to see the trade accepted, merges first).
    private static let startTimeout: UInt64 = 25_000_000_000
    private static func callTimeout(_ function: String) -> UInt64 {
        switch function {
        case "execute": return 240_000_000_000
        case "prepare": return 90_000_000_000
        default: return 30_000_000_000
        }
    }

    /// Calls running in the page now: each is answered at once if the page dies, rather than at
    /// the end of its timeout.
    private var inFlight: [UUID: (Error) -> Void] = [:]

    /// The page lives only while it's used: about two minutes after the last call it's closed
    /// (the 8 MB WebAssembly, the web content process and the pool code's node WebSocket with
    /// it), and the next call starts it again. It stayed up all session (audit 2026-11-25 B20).
    private static let idleTeardownAfter: UInt64 = 120_000_000_000
    /// `run` / `wallet` calls between their first line and their answer, loading included.
    private var activeCallers = 0
    /// Page scripts still running, counted until `callAsyncJavaScript` itself returns: a call
    /// that timed out (an `execute` that may still send its trade) can run on in the page, and
    /// the page must not be closed under it.
    private var pageScripts = 0
    private var idleTeardown: Task<Void, Never>?

    private func callStarted() {
        activeCallers += 1
        idleTeardown?.cancel()
        idleTeardown = nil
    }

    private func callEnded() {
        activeCallers = max(0, activeCallers - 1)
        scheduleIdleTeardown()
    }

    private func scheduleIdleTeardown() {
        guard activeCallers == 0, pageScripts == 0 else { return }
        idleTeardown?.cancel()
        idleTeardown = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleTeardownAfter)
            guard !Task.isCancelled else { return }
            self?.tearDownIfIdle()
        }
    }

    /// Closes the page when nothing uses it: no caller, no script still running in it, no start
    /// under way. Anything later starts it again (`load`).
    private func tearDownIfIdle() {
        idleTeardown = nil
        guard activeCallers == 0, pageScripts == 0, inFlight.isEmpty, !starting,
              waiting.isEmpty, walletWaiting.isEmpty, let view = webView else { return }
        AppLog.log("[kUSDT] builder page idle: closed until the next use")
        view.stopLoading()
        view.navigationDelegate = nil
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        webView = nil
        ready = false
        walletReady = false
        walletError = nil
        loadError = nil
        files = [:]
    }

    /// Runs `body`, or throws after `nanoseconds` if it hasn't answered, or as soon as the page
    /// dies. Not a task group: a group waits for every child before it returns, and
    /// `callAsyncJavaScript` doesn't stop when cancelled, so a group's timeout could only fire once
    /// the page answered anyway (audit 2026-11-21, #1). The body may still run on after this
    /// throws; whatever it answers then is dropped.
    private func withTimeout<T: Sendable>(_ nanoseconds: UInt64, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let gate = CallGate<T>()
        let id = UUID()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            gate.continuation = continuation
            gate.onFinish = { [weak self] in self?.inFlight[id] = nil }
            inFlight[id] = { error in gate.finish(.failure(error)) }
            gate.timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                gate.finish(.failure(CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder gave no answer."))))
            }
            pageScripts += 1
            Task { @MainActor [weak self] in
                // Counted until the script itself returns, even after the gate gave up on it.
                defer {
                    if let self {
                        self.pageScripts = max(0, self.pageScripts - 1)
                        self.scheduleIdleTeardown()
                    }
                }
                do {
                    let value = try await body()
                    gate.finish(.success(value))
                } catch {
                    gate.finish(.failure(error))
                }
            }
        }
    }

    /// Runs one builder command on a JSON request; answers the result as JSON, or throws the
    /// builder's own error (`{"error": …}`).
    func run(_ command: String, request: [String: Any]) async throws -> [String: Any] {
        callStarted()
        defer { callEnded() }
        try await load()
        guard let webView else { throw CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder couldn't start.")) }
        let data = try JSONSerialization.data(withJSONObject: request)
        guard let json = String(data: data, encoding: .utf8) else { throw CoreError.unavailable("bad request") }
        let answer = try await withTimeout(Self.callTimeout("run")) {
            try await webView.callAsyncJavaScript(
                "return window.kusdtCore.ready ? window.kusdtCore.run(command, request) : null",
                arguments: ["command": command, "request": json],
                in: nil,
                contentWorld: .page
            ) as? String
        }
        guard let text = answer,
              let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder gave no answer."))
        }
        if let error = parsed["error"] as? String { throw CoreError.refused(error) }
        return parsed
    }

    // MARK: Trestly's wallet logic

    /// Runs `window.kapayWallet.prepare` or `.execute` (tools/kusdt-wallet/src/entry.ts) on one
    /// request; answers its JSON, which carries `error` (and maybe `code`) when it refused.
    func wallet(_ function: String, request: [String: Any]) async throws -> [String: Any] {
        guard function == "prepare" || function == "execute" else { throw CoreError.unavailable("bad call") }
        callStarted()
        defer { callEnded() }
        // A trade can run up to four minutes: background time is held for the whole call, so
        // leaving K doesn't end it as "maybe sent"; ended once, by the call or iOS's expiry
        // (audit 2026-12-10-5 M7)
        let backgroundTime = function == "execute" ? MediaPartsBackgroundTask(name: "kusdt-execute") : nil
        defer { backgroundTime?.end() }
        try await load()
        try await loadWallet()
        guard let webView else { throw CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder couldn't start.")) }
        let data = try JSONSerialization.data(withJSONObject: request)
        guard let json = String(data: data, encoding: .utf8) else { throw CoreError.unavailable("bad request") }
        // From here on `execute` holds the key: no answer (time ran out, the page died, a thrown
        // script error) may mean the trade went out anyway, so it says so and the caller holds the
        // address (audit 2026-11-21, #1).
        let noAnswer = AppLocalization.string("Trestly's pool code gave no answer.")
        let answer: String?
        do {
            answer = try await withTimeout(Self.callTimeout(function)) {
                try await webView.callAsyncJavaScript(
                    "return await window.kapayWallet[fn](request)",
                    arguments: ["fn": function, "request": json],
                    in: nil,
                    contentWorld: .page
                ) as? String
            }
        } catch {
            if function == "execute" { throw CoreError.maybeSent(noAnswer) }
            throw error
        }
        guard let text = answer,
              let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            if function == "execute" { throw CoreError.maybeSent(noAnswer) }
            throw CoreError.unavailable(noAnswer)
        }
        return parsed
    }

    /// A quote (`prepare` with nothing signed or sent) gets 20 seconds in all, the page's start
    /// included: past that it says so and can be asked again, rather than spinning for the two minutes
    /// a trade's own limits allow. Safe because a quote moves nothing; the page's late answer is dropped.
    static let quoteLimit: UInt64 = 20_000_000_000

    /// Quotes whose page call still runs, their 20 s answer given or not: the page can't stop
    /// one, so a new quote waits for it (`waitForQuotesInPage`) rather than stacking up behind it
    /// (audit 2026-12-10-6 R6).
    private(set) var quotesInPage = 0
    private var quoteIdleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Returns once no quote's page call is running (each is bounded by `callTimeout`).
    func waitForQuotesInPage() async {
        while quotesInPage > 0 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                quoteIdleWaiters.append(continuation)
            }
        }
    }

    private func quoteInPageEnded() {
        quotesInPage = max(0, quotesInPage - 1)
        guard quotesInPage == 0 else { return }
        let waiters = quoteIdleWaiters
        quoteIdleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func quote(request: [String: Any]) async throws -> [String: Any] {
        let gate = CallGate<[String: Any]>()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            gate.continuation = continuation
            gate.timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: Self.quoteLimit)
                guard !Task.isCancelled else { return }
                gate.finish(.failure(CoreError.unavailable(AppLocalization.string("Couldn't get a quote. Try again."))))
            }
            Task { @MainActor [weak self] in
                guard let self else { return gate.finish(.failure(CancellationError())) }
                // an older quote that timed out may still run in the page: waited out here, inside this quote's 20 s
                // (the timer above already runs), so Try Again never spins past it (audit 2026-12-10-7)
                await self.waitForQuotesInPage()
                // the 20 s ran out while waiting: no page call for an answer nobody takes
                guard gate.continuation != nil else { return }
                // counted until `wallet("prepare")` returns: the page answering, or its own 90 s limit (R6)
                self.quotesInPage += 1
                defer { self.quoteInPageEnded() }
                do { gate.finish(.success(try await self.wallet("prepare", request: request))) }
                catch { gate.finish(.failure(error)) }
            }
        }
    }

    private func loadWallet() async throws {
        if walletReady { return }
        if let walletError { throw CoreError.unavailable(walletError) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            walletWaiting.append(continuation)
        }
    }

    /// The page never said whether Trestly's code loaded: give up rather than wait forever.
    private func armWalletTimeout() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.startTimeout)
            guard let self, !self.walletReady, self.walletError == nil, !self.walletWaiting.isEmpty || self.ready else { return }
            self.finishWallet(error: AppLocalization.string("Trestly's pool code couldn't start in K."))
        }
    }

    private func finishWallet(error: String?) {
        if let error { walletError = error } else { walletReady = true }
        // the page has everything it asked for: the 8 MB of files needn't stay in memory
        if ready || error != nil { files = [:] }
        let continuations = walletWaiting
        walletWaiting = []
        for c in continuations {
            if let error { c.resume(throwing: CoreError.unavailable(error)) } else { c.resume() }
        }
    }

    // MARK: Loading

    private func load() async throws {
        if ready { return }
        if let loadError {
            // a start that failed a while ago is tried again; one that just failed answers at once
            guard let failed = loadFailedAt, Date().timeIntervalSince(failed) > 10 else { throw CoreError.unavailable(loadError) }
            self.loadError = nil
            walletError = nil
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiting.append(continuation)
            guard webView == nil, !starting else { return }
            start()
        }
    }

    private func start() {
        starting = true
        // every file read and hashed off the main thread (the WebAssembly is about 8 MB), and
        // checked before the web view exists
        let pinned = Self.pinned
        Task.detached(priority: .userInitiated) {
            var checked: [String: Data] = [:]
            var refused: String?
            for (name, file) in pinned {
                guard let url = Bundle.main.url(forResource: file.resource, withExtension: file.ext),
                      let data = try? Data(contentsOf: url),
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
                    refused = name
                    break
                }
                checked[name] = data
            }
            await MainActor.run { [checked, refused] in
                self.starting = false
                if let refused {
                    AppLog.log("[kUSDT] the builder file %@ is missing or not the pinned one: refused", refused)
                    self.finish(error: AppLocalization.string("kUSDT's transaction builder isn't the pinned one, so it won't run."))
                    return
                }
                self.files = checked
                Task { @MainActor in await self.openPage() }
            }
        }
    }

    /// Every load from the page is blocked but its own files and the public Kaspa node WebSockets
    /// Trestly's pool code opens (`wss://<name>.kaspa.stream`, `.red`, `.green`, `.blue`); its HTTP
    /// goes through `KusdtNetRelay`, which has its own allow-list. The page holds a spending key
    /// during a send, so it must not reach anywhere else even if its code ever tried (KaChat audit,
    /// 2026-11-20). A content rule list, not a CSP in the page, so the pinned page hash stays.
    private static func offlineRules() async -> WKContentRuleList? {
        // the host ends at an optional port and then "/": "[:/]" let wss://x.kaspa.stream:p@evil.com/ through, the
        // userinfo standing in for the host (audit 2026-12-17-2); the identifier's version rebuilds the compiled list
        let rules = """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^\(scheme):"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^wss://[a-z0-9-]+\\\\.kaspa\\\\.stream(:[0-9]+)?/"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^wss://[a-z0-9-]+\\\\.kaspa\\\\.red(:[0-9]+)?/"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^wss://[a-z0-9-]+\\\\.kaspa\\\\.green(:[0-9]+)?/"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^wss://[a-z0-9-]+\\\\.kaspa\\\\.blue(:[0-9]+)?/"},"action":{"type":"ignore-previous-rules"}}]
        """
        return await withCheckedContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "kusdt-core-offline-v4", encodedContentRuleList: rules) { list, error in
                if let error { AppLog.log("[kUSDT] the offline rule list didn't compile: %@", error.localizedDescription) }
                continuation.resume(returning: list)
            }
        }
    }

    private func openPage() async {
        guard let ruleList = await Self.offlineRules() else {
            finish(error: AppLocalization.string("kUSDT's transaction builder couldn't start."))
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(ruleList)
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        configuration.userContentController.add(WeakMessageHandler(self), name: "kusdtCore")
        // the wallet logic's HTTP (allow-listed) and its kept records
        configuration.userContentController.addScriptMessageHandler(KusdtNetRelay(), contentWorld: .page, name: "kusdtNet")
        configuration.userContentController.addScriptMessageHandler(KusdtStoreRelay(), contentWorld: .page, name: "kusdtStore")
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        guard let url = URL(string: "\(Self.scheme)://core/kusdt-core.html") else { return }
        view.load(URLRequest(url: url))
        // a page that never reports (its module failed to load before any code ran) fails here
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.startTimeout)
            guard let self, !self.ready, self.webView === view else { return }
            self.finish(error: AppLocalization.string("kUSDT's transaction builder couldn't start."))
        }
        armWalletTimeout()
    }

    private func finish(error: String?) {
        if let error {
            loadError = error
            loadFailedAt = Date()
            webView = nil
            files = [:]
            finishWallet(error: error)
        } else {
            ready = true
        }
        let continuations = waiting
        waiting = []
        for c in continuations {
            if let error { c.resume(throwing: CoreError.unavailable(error)) } else { c.resume() }
        }
    }

    fileprivate func received(_ body: Any) {
        guard let message = body as? [String: Any] else { return }
        if message["ready"] as? Bool == true {
            AppLog.log("[kUSDT] builder ready (%@)", (message["version"] as? String) ?? "?")
            finish(error: nil)
        } else if message["walletReady"] as? Bool == true {
            AppLog.log("[kUSDT] Trestly's wallet logic ready")
            finishWallet(error: nil)
        } else if let error = message["walletError"] as? String {
            AppLog.log("[kUSDT] Trestly's wallet logic failed to load: %@", error)
            finishWallet(error: AppLocalization.string("Trestly's pool code couldn't start in K."))
        } else if let error = message["error"] as? String {
            AppLog.log("[kUSDT] builder failed to start: %@", error)
            finish(error: AppLocalization.string("kUSDT's transaction builder couldn't start."))
        }
    }
}

// MARK: - Serving the pinned files

extension KusdtCore: WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let name = urlSchemeTask.request.url?.lastPathComponent ?? ""
        guard let data = files[name] else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = name.hasSuffix(".wasm") ? "application/wasm" : name.hasSuffix(".js") ? "text/javascript" : "text/html"
        let response = HTTPURLResponse(url: urlSchemeTask.request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)"])!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

extension KusdtCore: WKNavigationDelegate {
    /// The page goes nowhere but its own files.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.request.url?.scheme == Self.scheme ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if !ready { finish(error: AppLocalization.string("kUSDT's transaction builder couldn't start.")) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !ready { finish(error: AppLocalization.string("kUSDT's transaction builder couldn't start.")) }
    }

    /// The hidden page's process was killed (memory pressure, the app in the background): start
    /// over on the next call instead of answering "no answer" until a relaunch.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        AppLog.log("[kUSDT] builder page was terminated: it starts again on the next use")
        self.webView = nil
        ready = false
        walletReady = false
        walletError = nil
        loadError = nil
        files = [:]
        let continuations = waiting
        waiting = []
        for c in continuations { c.resume(throwing: CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder couldn't start."))) }
        let walletContinuations = walletWaiting
        walletWaiting = []
        for c in walletContinuations { c.resume(throwing: CoreError.unavailable(AppLocalization.string("Trestly's pool code couldn't start in K."))) }
        // calls that were running in the dead page answer now (a trade's `execute` as "maybe sent")
        let running = inFlight
        inFlight = [:]
        for abort in running.values { abort(CoreError.unavailable(AppLocalization.string("kUSDT's transaction builder gave no answer."))) }
    }
}

/// One call's answer, given once: by the call, by its timeout or by the page dying.
@MainActor
private final class CallGate<T> {
    var continuation: CheckedContinuation<T, Error>?
    var timer: Task<Void, Never>?
    var onFinish: (() -> Void)?

    func finish(_ result: Result<T, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        onFinish?()
        onFinish = nil
        continuation.resume(with: result)
    }
}

/// The content controller holds its handler strongly; this keeps the core from holding itself.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var core: KusdtCore?
    init(_ core: KusdtCore) { self.core = core }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        Task { @MainActor in self.core?.received(body) }
    }
}
