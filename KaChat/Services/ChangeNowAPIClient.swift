import Foundation

/// ChangeNOW's v2 exchange API — lets KaChat swap KAS for another coin (and back) without
/// leaving the app. Auth is a per-request `x-changenow-api-key` header.
///
/// Key sourcing: `KaChat/Secrets.xcconfig` (local, gitignored - copy Secrets.xcconfig.example)
/// feeds `$(CHANGENOW_API_KEY)` into Info.plist at build time, so archives/TestFlight builds
/// carry the key. The env-var path exists as a dev-run override only - the old env-var-ONLY
/// scheme shipped release builds with an empty key, which is exactly a ChangeNOW 401 (env
/// vars only exist when Xcode itself launches the process). Mirrors Android's compile-time
/// key from gitignored `local.properties` via BuildConfig - same client-embedded exposure.
struct ChangeNowEstimateResponse: Decodable {
    let fromAmount: Double
    let toAmount: Double
    let transactionSpeedForecast: String?
    let warningMessage: String?
}

private struct ChangeNowMinAmountResponse: Decodable {
    let minAmount: Double
}

private struct ChangeNowCreateTransactionRequest: Encodable {
    let fromCurrency: String
    let fromNetwork: String
    let toCurrency: String
    let toNetwork: String
    let fromAmount: String
    let address: String
    /// The payout's tag (XRP's destination tag, a memo), ChangeNOW v2's `extraId`; left out of the
    /// body when nil (audit 2026-11-24 #1).
    let extraId: String?
    /// Where ChangeNOW refunds a failed exchange: on a Kaspa sale, a regular address of the
    /// account (audit 2026-11-28 L6), never a quantum one whose key the deposit revealed.
    let refundAddress: String?
    let flow: String
}

/// Shape shared by "create exchange" and "check status" responses — ChangeNOW returns the same
/// fields for both.
struct ChangeNowTransactionResponse: Decodable {
    let id: String
    /// "new" | "waiting" | "confirming" | "exchanging" | "sending" | "finished" | "failed" |
    /// "refunded" | "verifying"
    let status: String?
    let payinAddress: String?
    let payoutAddress: String?
    /// The deposit's tag (XRP's destination tag): the deposit must carry it.
    let payinExtraId: String?
    let payoutExtraId: String?
    /// Where a failed exchange is refunded, as ChangeNOW recorded it (checked against the one
    /// K sent, audit 2026-12-05).
    let refundAddress: String?
    let fromAmount: Double?
    let toAmount: Double?
    let fromCurrency: String?
    let toCurrency: String?
    let fromNetwork: String?
    let toNetwork: String?
    let payinHash: String?
    let payoutHash: String?
    /// What was actually exchanged, once known (v2 `exchange/by-id`). Lenient: a number, a
    /// numeric string or null, so an odd value never breaks the status read.
    let amountFrom: ChangeNowNumber?
    let amountTo: ChangeNowNumber?
}

/// A ChangeNOW amount that may come as a number, a numeric string or null.
struct ChangeNowNumber: Decodable {
    let value: Double?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = nil }
        else if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self) { value = Double(s) }
        else { value = nil }
    }
}

enum ChangeNowError: LocalizedError {
    case invalidURL
    case noKey
    case httpError(Int, String)

    /// A translated sentence, never ChangeNOW's raw answer: that is logged where it's thrown
    /// (audit 2026-12-10-5 M11).
    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return AppLocalization.string("K couldn't build the request to ChangeNOW.")
        case .noKey:
            return AppLocalization.string("ChangeNOW swaps aren't available in this build.")
        case .httpError(let code, let body):
            return AppLocalization.string(Self.sentenceKey(status: code, body: body))
        }
    }

    /// ChangeNOW's `error` field ("pair_is_inactive", "out_of_range"...), when its answer has one.
    static func errorField(_ body: String) -> String? {
        guard let answer = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] else { return nil }
        return (answer["error"] as? String)?.lowercased()
    }

    /// Which sentence a status and answer get: too many requests, down for now, a pair it doesn't
    /// offer, an amount out of range, an address it refused, or a generic one.
    private static func sentenceKey(status: Int, body: String) -> String {
        let field = errorField(body) ?? ""
        if status == 429 || field.contains("rate_limit") || field.contains("too_many") {
            return "ChangeNOW is getting too many requests right now. Try again in a minute."
        }
        if status < 0 || status >= 500 {
            return "ChangeNOW is unavailable for the moment. Try again in a few minutes."
        }
        if field.contains("pair") || field.contains("inactive") || field.contains("not_supported") {
            return "ChangeNOW doesn't offer this pair right now. Try another coin."
        }
        if field.contains("range") || field.contains("too_small") || field.contains("too_low")
            || field.contains("too_high") || field.contains("exceeded") || field.contains("amount") {
            return "This amount is outside what ChangeNOW accepts for this pair. Try a different amount."
        }
        if field.contains("address") {
            return "ChangeNOW says this address isn't valid for this coin. Check it and try again."
        }
        return "ChangeNOW couldn't do this right now. Try again in a moment."
    }
}

final class ChangeNowAPIClient {
    static let shared = ChangeNowAPIClient()
    private init() {}

    private let baseURL = "https://api.changenow.io"
    private let apiKey: String = {
        if let env = ProcessInfo.processInfo.environment["CHANGENOW_API_KEY"], !env.isEmpty {
            return env
        }
        let key = (Bundle.main.object(forInfoDictionaryKey: "ChangeNowAPIKey") as? String) ?? ""
        // an unset build setting reaches Info.plist as the literal "$(CHANGENOW_API_KEY)"
        return key.hasPrefix("$(") ? "" : key.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    /// Whether this build carries a ChangeNOW key. Info.plist no longer has the `ChangeNowAPIKey` entry (audit
    /// 2026-12-20: every App Store build shipped it, readable by anyone, while ChangeNOW is off), so only a run's
    /// CHANGENOW_API_KEY environment has one; put the entry back with exchanges. Without one, ChangeNOW coins say Swap
    /// isn't available for them.
    var hasKey: Bool { !apiKey.isEmpty }

    private func makeRequest(path: String, queryItems: [URLQueryItem] = [], method: String = "GET", body: Data? = nil) throws -> URLRequest {
        guard hasKey else { throw ChangeNowError.noKey }
        guard var components = URLComponents(string: baseURL + path) else { throw ChangeNowError.invalidURL }
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else { throw ChangeNowError.invalidURL }

        var request = URLRequest(url: url)
        request.httpMethod = method
        // Explicit cap rather than the session's 60s default - a quote that takes a minute to
        // fail is worse than one that fails in 20s and lets the user retry.
        request.timeoutInterval = 20
        request.setValue(apiKey, forHTTPHeaderField: "x-changenow-api-key")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ChangeNowError.httpError(-1, "No HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            // ChangeNOW's 4xx responses carry the real reason in the JSON body — a bare
            // "HTTP 400" tells the user nothing actionable.
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            // logged, never shown: the screen says a translated sentence (audit 2026-12-10-5 M11)
            AppLog.log("[ChangeNOW] %@ answered %d: %@", request.url?.path ?? "?", http.statusCode, String(bodyText.prefix(300)))
            throw ChangeNowError.httpError(http.statusCode, String(bodyText.prefix(300)))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// A live quote for how much `toAmount` a given `fromAmount` converts to right now.
    func getEstimatedAmount(fromCurrency: String, fromNetwork: String, toCurrency: String, toNetwork: String, fromAmount: String) async throws -> ChangeNowEstimateResponse {
        let request = try makeRequest(path: "/v2/exchange/estimated-amount", queryItems: [
            URLQueryItem(name: "fromCurrency", value: fromCurrency),
            URLQueryItem(name: "fromNetwork", value: fromNetwork),
            URLQueryItem(name: "toCurrency", value: toCurrency),
            URLQueryItem(name: "toNetwork", value: toNetwork),
            URLQueryItem(name: "fromAmount", value: fromAmount),
            URLQueryItem(name: "flow", value: "standard")
        ])
        return try await send(request)
    }

    /// The smallest `fromAmount` ChangeNOW accepts for this pair on the standard flow. There is
    /// no reverse quote on that flow (`type=reverse` answers "unsupported now in standard
    /// flow"), so SwapService derives "what do I send to get X" from direct quotes, and this is
    /// where those probes start.
    func getMinAmount(fromCurrency: String, fromNetwork: String, toCurrency: String, toNetwork: String) async throws -> Double {
        let request = try makeRequest(path: "/v2/exchange/min-amount", queryItems: [
            URLQueryItem(name: "fromCurrency", value: fromCurrency),
            URLQueryItem(name: "fromNetwork", value: fromNetwork),
            URLQueryItem(name: "toCurrency", value: toCurrency),
            URLQueryItem(name: "toNetwork", value: toNetwork),
            URLQueryItem(name: "flow", value: "standard")
        ])
        let response: ChangeNowMinAmountResponse = try await send(request)
        return response.minAmount
    }

    /// Opens a new exchange — the response's `payinAddress` is where the "from" coin needs to
    /// arrive.
    func createTransaction(fromCurrency: String, fromNetwork: String, toCurrency: String, toNetwork: String, fromAmount: String, address: String, extraId: String? = nil, refundAddress: String? = nil) async throws -> ChangeNowTransactionResponse {
        let body = ChangeNowCreateTransactionRequest(
            fromCurrency: fromCurrency,
            fromNetwork: fromNetwork,
            toCurrency: toCurrency,
            toNetwork: toNetwork,
            fromAmount: fromAmount,
            address: address,
            extraId: extraId,
            refundAddress: refundAddress,
            flow: "standard"
        )
        let bodyData = try JSONEncoder().encode(body)
        let request = try makeRequest(path: "/v2/exchange", method: "POST", body: bodyData)
        return try await send(request)
    }

    /// Current status of a previously-created exchange, by its `id`.
    func getTransactionStatus(id: String) async throws -> ChangeNowTransactionResponse {
        let request = try makeRequest(path: "/v2/exchange/by-id", queryItems: [URLQueryItem(name: "id", value: id)])
        return try await send(request)
    }
}
