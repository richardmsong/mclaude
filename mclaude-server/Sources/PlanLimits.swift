import Foundation

/// The Claude subscription's plan limits (5-hour, weekly) for the Usage page
/// (docs/design-claude-uplift.md → Usage page → Plan limits). Reads Claude Code's sign-in from the
/// login keychain and asks Anthropic's OAuth usage endpoint. Never refreshes the token: Claude Code
/// rotates the refresh token, so using it here would sign Claude Code out.
actor PlanLimits {
    struct Credentials: Equatable {
        let accessToken: String
        let expiresAt: Date?
        let plan: String?
    }

    /// Reads the keychain item's JSON (nil when there's no item). Injectable for tests.
    typealias CredentialReader = @Sendable () -> Data?
    /// GET with headers -> (status, body). Injectable for tests.
    typealias Fetcher = @Sendable (URLRequest) async throws -> (Int, Data)

    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let cacheSeconds: TimeInterval = 60

    private let readCredentials: CredentialReader
    private let fetch: Fetcher
    private var cached: (at: Date, body: [String: Any])?

    init(readCredentials: @escaping CredentialReader = PlanLimits.keychainCredentials,
         fetch: @escaping Fetcher = PlanLimits.urlSessionFetch) {
        self.readCredentials = readCredentials
        self.fetch = fetch
    }

    /// The `GET /usage/limits` body (owner already checked). `backend` is the current Claude backend.
    func body(backend: String, now: Date = Date()) async -> [String: Any] {
        if let cached, now.timeIntervalSince(cached.at) < Self.cacheSeconds {
            var b = cached.body
            b["backend"] = backend
            return b
        }
        guard let secret = readCredentials(), let creds = Self.parseCredentials(secret) else {
            return ["available": false, "reason": "no_subscription"]
        }
        if let exp = creds.expiresAt, exp <= now { return ["available": false, "reason": "token_expired"] }
        var request = URLRequest(url: Self.usageURL, timeoutInterval: 10)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let status: Int, data: Data
        do {
            (status, data) = try await fetch(request)
        } catch {
            return ["available": false, "reason": "error", "message": "Couldn't reach Anthropic: \(error.localizedDescription)"]
        }
        if status == 401 { return ["available": false, "reason": "token_expired"] }
        guard (200..<300).contains(status) else {
            return ["available": false, "reason": "error", "message": "Anthropic returned HTTP \(status)"]
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ["available": false, "reason": "error", "message": "Unexpected response from Anthropic"]
        }
        var body = Self.summarize(json, plan: creds.plan, now: now)
        body["backend"] = backend
        cached = (now, body)
        return body
    }

    // MARK: - Parsing (static for tests)

    static func parseCredentials(_ data: Data) -> Credentials? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = (oauth["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        let expires = (oauth["expiresAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let plan = (oauth["subscriptionType"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Credentials(accessToken: token, expiresAt: expires, plan: plan)
    }

    static let limitKeys: [(id: String, label: String)] = [
        ("five_hour", "5-hour"), ("seven_day", "Weekly"),
        ("seven_day_opus", "Weekly · Opus"), ("seven_day_sonnet", "Weekly · Sonnet"),
    ]

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// "2026-12-04T11:29:59.765994+00:00" (microseconds, which ISO8601DateFormatter rejects) -> Date.
    static func parseDate(_ s: String) -> Date? {
        if let d = iso.date(from: s) ?? isoFractional.date(from: s) { return d }
        // Trim the fraction to milliseconds and retry
        guard let dot = s.firstIndex(of: "."),
              let end = s[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) else { return nil }
        let frac = s[s.index(after: dot)..<end].prefix(3)
        return isoFractional.date(from: String(s[..<dot]) + "." + frac + String(s[end...]))
    }

    /// The usage endpoint's JSON -> the `available: true` body (without `backend`).
    static func summarize(_ json: [String: Any], plan: String?, now: Date) -> [String: Any] {
        var limits: [[String: Any]] = []
        for key in limitKeys {
            guard let w = json[key.id] as? [String: Any] else { continue }
            let percent = (w["utilization_precise"] as? NSNumber ?? w["utilization"] as? NSNumber)?.doubleValue
            guard let percent else { continue }
            var item: [String: Any] = ["id": key.id, "label": key.label, "percent": percent]
            if let raw = w["resets_at"] as? String, let d = parseDate(raw) { item["resetsAt"] = iso.string(from: d) }
            limits.append(item)
        }
        var body: [String: Any] = ["available": true, "fetchedAt": iso.string(from: now), "limits": limits]
        if let plan { body["plan"] = plan }
        if let extra = json["extra_usage"] as? [String: Any] {
            let places = (extra["decimal_places"] as? NSNumber)?.intValue ?? 2
            let scale = pow(10, Double(places))
            var e: [String: Any] = ["enabled": (extra["is_enabled"] as? Bool) ?? false,
                                    "used": ((extra["used_credits"] as? NSNumber)?.doubleValue ?? 0) / scale]
            if let limit = (extra["monthly_limit"] as? NSNumber)?.doubleValue { e["limit"] = limit / scale }
            if let currency = extra["currency"] as? String { e["currency"] = currency }
            body["extraUsage"] = e
        }
        return body
    }

    // MARK: - Defaults

    /// The Claude Code credentials item's secret, read with the same tool Claude Code stores it with.
    @Sendable static func keychainCredentials() -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 && !data.isEmpty ? data : nil
    }

    @Sendable static func urlSessionFetch(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
