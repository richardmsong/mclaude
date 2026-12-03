import Foundation

/// The short-term Bedrock API key every Claude process uses: `env.AWS_BEARER_TOKEN_BEDROCK` in
/// the user settings.json (docs/plan-bedrock-key.md). Read from the file whenever it's needed,
/// never cached. The key itself is never logged, printed or returned.
enum BedrockKey {
    static let envName = "AWS_BEARER_TOKEN_BEDROCK"
    static let backendEnvName = "CLAUDE_CODE_USE_BEDROCK"
    static let prefix = "bedrock-api-key-"
    static let defaultRegion = "us-east-1"
    static let checkModel = "us.anthropic.claude-haiku-4-5-20251001-v1%3A0"   // …:0, path-encoded
    static let checkTimeout: TimeInterval = 20

    /// `MCLAUDE_CLAUDE_SETTINGS` when set (tests, the :8399 test server), else ~/.claude/settings.json
    static var settingsPath: String {
        ProcessInfo.processInfo.environment["MCLAUDE_CLAUDE_SETTINGS"] ?? NSHomeDirectory() + "/.claude/settings.json"
    }

    /// `MCLAUDE_BEDROCK_RUNTIME_URL` when set (local testing), else the region's runtime endpoint
    static func runtimeBase(region: String) -> String {
        ProcessInfo.processInfo.environment["MCLAUDE_BEDROCK_RUNTIME_URL"] ?? "https://bedrock-runtime.\(region).amazonaws.com"
    }

    static func consoleUrl(region: String) -> String {
        "https://\(region).console.aws.amazon.com/bedrock/home?region=\(region)#/api-keys?tab=short-term"
    }

    // MARK: - Decode and state

    /// When a key was issued and when it expires: `bedrock-api-key-` + base64 (padding optional)
    /// of a presigned URL without its scheme, read from X-Amz-Date and X-Amz-Expires. Nil when
    /// it doesn't decode or lacks either.
    static func decode(_ key: String) -> (issuedAt: Date, expiresAt: Date)? {
        guard key.hasPrefix(prefix) else { return nil }
        var b64 = String(key.dropFirst(prefix.count))
        if b64.count % 4 != 0 { b64 += String(repeating: "=", count: 4 - b64.count % 4) }
        guard let data = Data(base64Encoded: b64), let url = String(data: data, encoding: .utf8),
              let q = url.firstIndex(of: "?") else { return nil }
        var params: [String: String] = [:]
        for pair in url[url.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            params[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
        }
        guard let date = params["X-Amz-Date"].flatMap(amzDate.date(from:)),
              let seconds = params["X-Amz-Expires"].flatMap({ Int($0) }), seconds > 0 else { return nil }
        return (date, date.addingTimeInterval(TimeInterval(seconds)))
    }

    private static let amzDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }()

    enum State: String { case ok, expired, missing, unrecognized }

    /// Which backend every Claude process uses: env.CLAUDE_CODE_USE_BEDROCK "1"/"true" is Bedrock,
    /// anything else (missing, "0") the subscription (docs/plan-bedrock-key.md → Backend).
    enum Backend: String, Sendable { case bedrock, subscription }

    static func backend(settings: [String: Any]?) -> Backend {
        let raw = ((settings?["env"] as? [String: Any])?[backendEnvName] as? String)?
            .trimmingCharacters(in: .whitespaces).lowercased()
        return raw == "1" || raw == "true" ? .bedrock : .subscription
    }

    /// The laptop is signed in to a Claude subscription: the login keychain has the Claude Code
    /// credentials item. Only looks the item up (no -w), so macOS never prompts.
    /// `MCLAUDE_SUBSCRIPTION_SIGNED_IN` ("0"/"1") overrides it for tests.
    static func subscriptionSignedIn() -> Bool {
        if let forced = ProcessInfo.processInfo.environment["MCLAUDE_SUBSCRIPTION_SIGNED_IN"] { return forced == "1" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// The `GET /bedrock/key` body, worked out from the settings.json contents.
    struct Status {
        let state: State
        let issuedAt: Date?
        let expiresAt: Date?
        let region: String
        let backend: Backend

        init(settings: [String: Any]?, now: Date = Date()) {
            backend = BedrockKey.backend(settings: settings)
            let env = settings?["env"] as? [String: Any]
            let r = (env?["AWS_REGION"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            region = r.isEmpty ? BedrockKey.defaultRegion : r
            let key = (env?[BedrockKey.envName] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let decoded = key.isEmpty ? nil : BedrockKey.decode(key)
            issuedAt = decoded?.issuedAt
            expiresAt = decoded?.expiresAt
            if key.isEmpty { state = .missing }
            else if let decoded { state = decoded.expiresAt > now ? .ok : .expired }
            else { state = .unrecognized }
        }

        var json: [String: Any] {
            var out: [String: Any] = ["state": state.rawValue, "region": region, "consoleUrl": BedrockKey.consoleUrl(region: region),
                                      "backend": backend.rawValue]
            if let issuedAt { out["issuedAt"] = Self.iso.string(from: issuedAt) }
            if let expiresAt { out["expiresAt"] = Self.iso.string(from: expiresAt) }
            return out
        }

        static let iso: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()
    }

    static func readSettings(path: String = settingsPath) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The current key's state, read from the file now.
    static func current(path: String = settingsPath, now: Date = Date()) -> Status {
        Status(settings: readSettings(path: path), now: now)
    }

    // MARK: - Check with Bedrock

    enum Check: Equatable { case accepted, rejected(String), unreachable(String) }

    /// One Converse call (`hi`, maxTokens 1) authorized with the key. Any 2xx passes.
    static func check(key: String, region: String) async -> Check {
        guard let url = URL(string: runtimeBase(region: region) + "/model/\(checkModel)/converse") else {
            return .unreachable("bad Bedrock URL")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = checkTimeout
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"messages":[{"role":"user","content":[{"text":"hi"}]}],"inferenceConfig":{"maxTokens":1}}"#.utf8)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = checkTimeout
        config.timeoutIntervalForResource = checkTimeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return .accepted }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (body?["message"] as? String) ?? (body?["Message"] as? String) ?? ""
            let reason = message.isEmpty ? "HTTP \(status)" : message
            return .rejected(reason.replacingOccurrences(of: key, with: "…"))   // never echo the key
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    // MARK: - Install

    struct InstallError: Error { let reason: String }

    /// The settings file for a key install: env.AWS_BEARER_TOKEN_BEDROCK set to `key` and
    /// CLAUDE_CODE_USE_BEDROCK to "1" (an install switches to Bedrock), plus AWS_REGION when env lacks it.
    static func updatedSettings(_ original: Data, key: String) throws -> Data {
        try updatedSettings(original, set: [envName: key, backendEnvName: "1"], defaults: ["AWS_REGION": defaultRegion])
    }

    /// The settings file with the env values in `set` changed, plus `defaults` for names env lacks.
    /// When every name in `set` exists as a string and nothing needs adding, only those values are
    /// replaced in the text, so every other byte stays as it was; otherwise the file is
    /// re-serialized (pretty-printed). The result is parsed back and must hold exactly the
    /// intended values.
    static func updatedSettings(_ original: Data, set values: [String: String], defaults: [String: String] = [:]) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: original) else {
            throw InstallError(reason: "it isn't valid JSON")
        }
        guard var settings = root as? [String: Any] else { throw InstallError(reason: "it isn't a JSON object") }
        let rawEnv = settings["env"] ?? [String: Any]()
        guard var env = rawEnv as? [String: Any] else { throw InstallError(reason: "env isn't an object") }
        let hadAll = values.keys.allSatisfy { env[$0] is String }
        var added = false
        for (name, value) in defaults where env[name] == nil && values[name] == nil { env[name] = value; added = true }
        for (name, value) in values { env[name] = value }
        settings["env"] = env
        let expected = NSDictionary(dictionary: settings)

        func parsesAsExpected(_ data: Data) -> Bool {
            guard let back = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return NSDictionary(dictionary: back).isEqual(expected)
        }
        func envValue(_ data: Data, _ name: String) -> String? {
            let back = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return (back?["env"] as? [String: Any])?[name] as? String
        }

        if hadAll, !added {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var data = Data(original)
            var replacedAll = true
            for (name, value) in values.sorted(by: { $0.key < $1.key }) {
                let literal = try encoder.encode(value)   // a JSON string, escaped
                var replaced = false
                for range in stringValueRanges(of: name, in: data) {
                    var candidate = data
                    candidate.replaceSubrange(candidate.startIndex + range.lowerBound..<candidate.startIndex + range.upperBound, with: literal)
                    if envValue(candidate, name) == value { data = candidate; replaced = true; break }
                }
                if !replaced { replacedAll = false; break }
            }
            if replacedAll, parsesAsExpected(data) { return data }
        }
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard parsesAsExpected(data) else { throw InstallError(reason: "the new file didn't read back") }
        return data
    }

    /// Byte ranges (quotes included) of every string value whose key is `name`, anywhere in the
    /// JSON text. Strings are scanned with their escapes, so text inside other values never matches.
    static func stringValueRanges(of name: String, in data: Data) -> [Range<Int>] {
        let b = [UInt8](data)
        let target = Array("\"\(name)\"".utf8)
        let (quote, backslash, colon) = (UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: ":"))
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        var ranges: [Range<Int>] = []
        var afterTargetKey = false
        var i = 0
        while i < b.count {
            if b[i] == quote {
                let start = i
                i += 1
                while i < b.count, b[i] != quote { i += b[i] == backslash ? 2 : 1 }
                i = min(i + 1, b.count)
                var j = i
                while j < b.count, isSpace(b[j]) { j += 1 }
                if j < b.count, b[j] == colon {
                    afterTargetKey = Array(b[start..<i]) == target
                    i = j + 1
                } else {
                    if afterTargetKey { ranges.append(start..<i) }
                    afterTargetKey = false
                }
                continue
            }
            if !isSpace(b[i]) { afterTargetKey = false }
            i += 1
        }
        return ranges
    }

    /// Back up the file to `<path>.bak-bedrock`, then write the new one through a temporary file
    /// in the same folder and rename it over the original (mode 600). Nothing is written when
    /// the file can't be read or parsed.
    static func install(key: String, path: String = settingsPath) throws {
        try rewrite(path: path) { try updatedSettings($0, key: key) }
    }

    /// Set env.CLAUDE_CODE_USE_BEDROCK to "1" or "0" ("0", never removed: a running process keeps
    /// a deleted variable), written like an install.
    static func setBackend(_ backend: Backend, path: String = settingsPath) throws {
        try rewrite(path: path) { try updatedSettings($0, set: [backendEnvName: backend == .bedrock ? "1" : "0"]) }
    }

    /// Back up, then replace the file with `update(original)` atomically (mode 600).
    private static func rewrite(path: String, _ update: (Data) throws -> Data) throws {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let original = fm.contents(atPath: target) else { throw InstallError(reason: "can't read \(path)") }
        let updated = try update(original)
        try writePrivate(original, to: target + ".bak-bedrock")
        let dir = (target as NSString).deletingLastPathComponent
        let temp = "\(dir)/.\((target as NSString).lastPathComponent).\(UUID().uuidString).tmp"
        do {
            try writePrivate(updated, to: temp)
            guard rename(temp, target) == 0 else { throw InstallError(reason: String(cString: strerror(errno))) }
        } catch {
            try? fm.removeItem(atPath: temp)
            throw (error as? InstallError) ?? InstallError(reason: error.localizedDescription)
        }
    }

    /// Write `data` to a file only the user can read (mode 600 from creation on).
    private static func writePrivate(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw InstallError(reason: "can't write \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        fchmod(fd, 0o600)   // an existing file keeps its mode through O_CREAT
        let ok = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard ok, fsync(fd) == 0 else { throw InstallError(reason: "can't write \(path): \(String(cString: strerror(errno)))") }
    }
}

extension BedrockKey {
    /// What `PUT /bedrock/key` did (docs/plan-bedrock-key.md → Endpoints).
    enum PutOutcome: Sendable, Equatable {
        case notAKey, alreadyExpired, rejected(String), unreachable(String), settingsError(String)
        case installed(continued: [String], switched: Bool)
    }

    /// Check a pasted key, install it, then continue the sessions that failed on the old one.
    static func put(_ pasted: String, path: String = settingsPath,
                    continueSessions: @Sendable () async -> [String]) async -> PutOutcome {
        let key = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        func rejected(_ reason: String, _ outcome: PutOutcome) -> PutOutcome {
            print("[bedrock] key rejected: \(reason)")
            Telemetry.shared.log("mclaude.bedrock.key_rejected", attributes: ["mclaude.bedrock.reason": reason], severity: 13)  // telemetry
            return outcome
        }
        guard let decoded = decode(key) else { return rejected("not a key", .notAKey) }
        guard decoded.expiresAt > Date() else { return rejected("already expired", .alreadyExpired) }
        let before = current(path: path)
        switch await check(key: key, region: before.region) {
        case .accepted: break
        case .rejected(let m): return rejected("Bedrock: \(m)", .rejected(m))
        case .unreachable(let m): return rejected("unreachable: \(m)", .unreachable(m))
        }
        do {
            try install(key: key, path: path)
        } catch {
            let reason = (error as? InstallError)?.reason ?? error.localizedDescription
            return rejected("settings.json: \(reason)", .settingsError(reason))
        }
        let continued = await continueSessions()
        let expires = Status.iso.string(from: decoded.expiresAt)
        print("[bedrock] key installed, expires \(expires); continuing \(continued.count) session(s)")
        Telemetry.shared.log("mclaude.bedrock.key_installed", attributes: ["mclaude.bedrock.expires_at": expires, "mclaude.bedrock.continued": continued.count])  // telemetry
        return .installed(continued: continued, switched: before.backend == .subscription)
    }

    /// What `PUT /claude/backend` did (docs/plan-bedrock-key.md → Endpoints).
    enum BackendOutcome: Sendable, Equatable {
        case noKey, keyExpired, notSignedIn, settingsError(String)
        case switched(continued: [String])
    }

    /// Switch the backend after the guards, then (to the subscription) continue the sessions that
    /// failed on Bedrock. Already on `backend`: nothing written, nothing continued.
    static func switchBackend(to backend: Backend, path: String = settingsPath,
                              signedIn: @Sendable () -> Bool = { subscriptionSignedIn() },
                              continueSessions: @Sendable () async -> [String]) async -> BackendOutcome {
        let status = current(path: path)
        switch backend {
        case .bedrock:
            if status.state == .missing { return .noKey }
            if status.state == .expired { return .keyExpired }
        case .subscription:
            if !signedIn() { return .notSignedIn }
        }
        if status.backend == backend { return .switched(continued: []) }
        do {
            try setBackend(backend, path: path)
        } catch {
            let reason = (error as? InstallError)?.reason ?? error.localizedDescription
            print("[bedrock] backend switch failed: \(reason)")
            return .settingsError(reason)
        }
        let continued = backend == .subscription ? await continueSessions() : []
        print("[bedrock] backend switched to \(backend.rawValue); continuing \(continued.count) session(s)")
        Telemetry.shared.log("mclaude.claude.backend_switched", attributes: ["mclaude.claude.backend": backend.rawValue, "mclaude.bedrock.continued": continued.count])  // telemetry
        return .switched(continued: continued)
    }
}

/// Runs installs one after another, check included (docs/plan-bedrock-key.md → Error handling:
/// two installs at once). An actor alone isn't enough: it's re-entered at every await.
actor BedrockKeyInstalls {
    private var last: Task<Void, Never>?

    func run<T: Sendable>(_ work: @escaping @Sendable () async -> T) async -> T {
        let previous = last
        let task = Task { () -> T in
            await previous?.value
            return await work()
        }
        last = Task { _ = await task.value }
        return await task.value
    }
}

/// Which expiry pushes are due (docs/plan-bedrock-key.md → Expiry pushes): at most one of each
/// per `expiresAt`. The first check after a start counts thresholds already past as sent,
/// except "expired", which goes out once then.
struct BedrockExpiryPushes {
    enum Push: Hashable {
        case soon, expired
        var title: String { self == .soon ? "Bedrock key expires in 30 min" : "Bedrock key expired" }
        var body: String {
            self == .soon ? "Tap to update it before sessions stop."
                          : "Sessions can't reach Claude until you update it. Tap to update."
        }
    }

    static let soonBefore: TimeInterval = 30 * 60
    private var expiresAt: Date?
    private var sent: Set<Push> = []
    private var started = false

    /// Pushes to send now. `expiresAt` is nil for a missing or unrecognized key. `silenced` (on the
    /// subscription backend): thresholds that pass count as sent, but nothing goes out.
    mutating func due(expiresAt: Date?, silenced: Bool = false, now: Date = Date()) -> [Push] {
        let first = !started
        started = true
        guard let expiresAt else { return [] }
        if expiresAt != self.expiresAt { self.expiresAt = expiresAt; sent = [] }
        let soonDue = now >= expiresAt.addingTimeInterval(-Self.soonBefore)
        let expiredDue = now >= expiresAt
        var out: [Push] = []
        if first, soonDue { sent.insert(.soon) }   // already past at startup: not again
        if expiredDue {
            sent.insert(.soon)                     // too late for "in 30 min"
            if sent.insert(.expired).inserted { out.append(.expired) }
        } else if soonDue, sent.insert(.soon).inserted {
            out.append(.soon)
        }
        return silenced ? [] : out
    }
}
