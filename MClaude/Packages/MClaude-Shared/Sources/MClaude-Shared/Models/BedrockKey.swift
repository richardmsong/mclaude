import Foundation

/// The laptop's Claude backend and Bedrock API key, as `GET /bedrock/key`, `PUT /bedrock/key` and
/// `PUT /claude/backend` describe them (docs/plan-bedrock-key.md → Server → Endpoints). The key
/// itself never reaches the app.
public struct BedrockKeyStatus: Decodable, Sendable, Equatable {
    public enum State: String, Sendable {
        case ok, expired, missing, unrecognized
    }

    /// Laptop-wide: `env.CLAUDE_CODE_USE_BEDROCK` in `~/.claude/settings.json`.
    public enum Backend: String, Sendable, Hashable {
        case subscription, bedrock
    }

    /// Bedrock when an older server doesn't send it (it only knew Bedrock).
    public let backend: Backend
    /// The Mac is signed in to a Claude subscription. True when an older server doesn't send it.
    public let subscriptionSignedIn: Bool
    public let state: State
    /// When the key was issued and when it expires (`ok` and `expired` only).
    public let issuedAt: Date?
    public let expiresAt: Date?
    public let region: String
    /// The console page that generates short-term keys.
    public let consoleUrl: String
    /// `PUT` only: the sessions continued after the install or switch.
    public let continued: [String]?
    /// `PUT /bedrock/key` only: the install switched the backend from the subscription to Bedrock.
    public let switched: Bool?

    public init(backend: Backend = .bedrock, subscriptionSignedIn: Bool = true, state: State,
                issuedAt: Date?, expiresAt: Date?, region: String, consoleUrl: String,
                continued: [String]? = nil, switched: Bool? = nil) {
        self.backend = backend; self.subscriptionSignedIn = subscriptionSignedIn
        self.state = state; self.issuedAt = issuedAt; self.expiresAt = expiresAt
        self.region = region; self.consoleUrl = consoleUrl; self.continued = continued
        self.switched = switched
    }

    private enum CodingKeys: String, CodingKey {
        case backend, subscriptionSignedIn, state, issuedAt, expiresAt, region, consoleUrl, continued, switched
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Missing (an older server, Bedrock only) or unknown reads as Bedrock.
        backend = (try c.decodeIfPresent(String.self, forKey: .backend)).flatMap(Backend.init(rawValue:)) ?? .bedrock
        subscriptionSignedIn = try c.decodeIfPresent(Bool.self, forKey: .subscriptionSignedIn) ?? true
        // An unknown state from a newer server reads as "expiry unknown".
        state = State(rawValue: try c.decode(String.self, forKey: .state)) ?? .unrecognized
        issuedAt = Self.date(try c.decodeIfPresent(String.self, forKey: .issuedAt))
        expiresAt = Self.date(try c.decodeIfPresent(String.self, forKey: .expiresAt))
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? "us-east-1"
        consoleUrl = try c.decode(String.self, forKey: .consoleUrl)
        continued = try c.decodeIfPresent([String].self, forKey: .continued)
        switched = try c.decodeIfPresent(Bool.self, forKey: .switched)
    }

    /// ISO 8601, with or without fractional seconds.
    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ISO8601DateFormatter().date(from: text) ?? fractional.date(from: text)
    }

    /// The state now: an `ok` key whose expiry has passed is `expired`, without waiting for a fetch.
    public func state(at now: Date) -> State {
        if state == .ok, let expiresAt, expiresAt <= now { return .expired }
        return state
    }

    /// Seconds left on an `ok` key (nil otherwise).
    public func timeLeft(at now: Date) -> TimeInterval? {
        guard state(at: now) == .ok, let expiresAt else { return nil }
        return expiresAt.timeIntervalSince(now)
    }
}
