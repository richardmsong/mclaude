import Foundation

/// Tokens and estimated list-price cost (GET /usage/summary). Addable, so days roll up into windows.
public struct UsageTotals: Codable, Sendable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    public var costUSD: Double

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0,
                cacheWriteTokens: Int = 0, costUSD: Double = 0) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens; self.cacheWriteTokens = cacheWriteTokens; self.costUSD = costUSD
    }

    public var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }

    public static func + (a: UsageTotals, b: UsageTotals) -> UsageTotals {
        UsageTotals(inputTokens: a.inputTokens + b.inputTokens, outputTokens: a.outputTokens + b.outputTokens,
                    cacheReadTokens: a.cacheReadTokens + b.cacheReadTokens,
                    cacheWriteTokens: a.cacheWriteTokens + b.cacheWriteTokens, costUSD: a.costUSD + b.costUSD)
    }
}

public struct UsageDay: Codable, Sendable {
    /// "yyyy-MM-dd" in the requested time zone.
    public let date: String
    public let byModel: [String: UsageTotals]
    public let byProject: [String: UsageTotals]

    public var total: UsageTotals { byModel.values.reduce(UsageTotals(), +) }
}

public struct UsageSummary: Codable, Sendable {
    /// Oldest first; days without usage are omitted.
    public let days: [UsageDay]
    public let unpricedModels: [String]
    public let byProvider: [String: UsageTotals]?
}

/// `GET /usage/limits`: the Claude subscription's plan limits (docs/design-claude-uplift.md → Usage page → Plan limits).
public struct PlanLimits: Codable, Sendable {
    public struct Limit: Codable, Sendable, Identifiable {
        public let id: String          // "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"
        public let label: String       // "5-hour", "Weekly", …
        public let percent: Double
        public let resetsAt: Date?
    }

    public struct ExtraUsage: Codable, Sendable {
        public let enabled: Bool
        public let used: Double
        public let limit: Double?
        public let currency: String?
    }

    public let available: Bool
    /// When unavailable: "no_subscription", "token_expired", "not_owner" or "error".
    public let reason: String?
    public let plan: String?
    /// "subscription" or "bedrock".
    public let backend: String?
    public let fetchedAt: Date?
    public let limits: [Limit]?
    public let extraUsage: ExtraUsage?
}
