import XCTest
@testable import mclaude_server

final class PlanLimitsTests: XCTestCase {
    static let creds = Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat-x","refreshToken":"r","expiresAt":4102444800000,"subscriptionType":"pro"}}"#.utf8)
    static let usage = Data(#"""
    {"five_hour":{"utilization":16.0,"utilization_precise":15.4,"resets_at":"2026-12-04T11:29:59.765994+00:00"},
     "seven_day":{"utilization":5.0,"resets_at":"2026-12-09T03:59:59.766039+00:00"},
     "seven_day_opus":null,"seven_day_sonnet":{"utilization":2.0,"resets_at":"2026-12-09T03:59:59+00:00"},
     "extra_usage":{"is_enabled":true,"monthly_limit":14000,"used_credits":1240.0,"currency":"CAD","decimal_places":2}}
    """#.utf8)

    final class Calls: @unchecked Sendable { var count = 0; var lastAuth: String?; var lastBeta: String? }

    func makeLimits(creds: Data? = PlanLimitsTests.creds, status: Int = 200, body: Data = PlanLimitsTests.usage,
                    calls: Calls = Calls()) -> PlanLimits {
        PlanLimits(readCredentials: { creds }, fetch: { req in
            calls.count += 1
            calls.lastAuth = req.value(forHTTPHeaderField: "Authorization")
            calls.lastBeta = req.value(forHTTPHeaderField: "anthropic-beta")
            return (status, body)
        })
    }

    func testSummarizesLimitsInOrderAndSkipsNulls() async throws {
        let calls = Calls()
        let body = await makeLimits(calls: calls).body(backend: "subscription")
        XCTAssertEqual(body["available"] as? Bool, true)
        XCTAssertEqual(body["plan"] as? String, "pro")
        XCTAssertEqual(body["backend"] as? String, "subscription")
        let limits = try XCTUnwrap(body["limits"] as? [[String: Any]])
        XCTAssertEqual(limits.map { $0["id"] as? String }, ["five_hour", "seven_day", "seven_day_sonnet"])
        XCTAssertEqual(limits[0]["percent"] as? Double, 15.4)   // utilization_precise wins
        XCTAssertEqual(limits[1]["percent"] as? Double, 5.0)
        XCTAssertEqual(limits[0]["resetsAt"] as? String, "2026-12-04T11:29:59Z")
        XCTAssertEqual(limits[2]["label"] as? String, "Weekly · Sonnet")
        let extra = try XCTUnwrap(body["extraUsage"] as? [String: Any])
        XCTAssertEqual(extra["enabled"] as? Bool, true)
        XCTAssertEqual(extra["used"] as? Double, 12.4)
        XCTAssertEqual(extra["limit"] as? Double, 140)
        XCTAssertEqual(extra["currency"] as? String, "CAD")
        XCTAssertEqual(calls.lastAuth, "Bearer sk-ant-oat-x")
        XCTAssertEqual(calls.lastBeta, "oauth-2025-04-20")
    }

    func testCachesForSixtySecondsButKeepsBackendCurrent() async {
        let calls = Calls()
        let limits = makeLimits(calls: calls)
        let t0 = Date()
        _ = await limits.body(backend: "subscription", now: t0)
        let again = await limits.body(backend: "bedrock", now: t0.addingTimeInterval(30))
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(again["backend"] as? String, "bedrock")
        _ = await limits.body(backend: "bedrock", now: t0.addingTimeInterval(61))
        XCTAssertEqual(calls.count, 2)
    }

    func testNoCredentialsIsNoSubscription() async {
        let body = await makeLimits(creds: nil).body(backend: "bedrock")
        XCTAssertEqual(body["available"] as? Bool, false)
        XCTAssertEqual(body["reason"] as? String, "no_subscription")
        let noToken = await makeLimits(creds: Data(#"{"claudeAiOauth":{"accessToken":""}}"#.utf8)).body(backend: "bedrock")
        XCTAssertEqual(noToken["reason"] as? String, "no_subscription")
    }

    func testExpiredTokenIsNotSentAndNeverRefreshed() async {
        let calls = Calls()
        let expired = Data(#"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":1000}}"#.utf8)
        let body = await makeLimits(creds: expired, calls: calls).body(backend: "subscription")
        XCTAssertEqual(body["reason"] as? String, "token_expired")
        XCTAssertEqual(calls.count, 0)
    }

    func testUnauthorizedIsTokenExpiredAndOtherErrorsAreErrors() async {
        let r401 = await makeLimits(status: 401, body: Data("{}".utf8)).body(backend: "subscription")
        XCTAssertEqual(r401["reason"] as? String, "token_expired")
        let r500 = await makeLimits(status: 500, body: Data("{}".utf8)).body(backend: "subscription")
        XCTAssertEqual(r500["reason"] as? String, "error")
        XCTAssertEqual(r500["message"] as? String, "Anthropic returned HTTP 500")
        let bad = await makeLimits(body: Data("nope".utf8)).body(backend: "subscription")
        XCTAssertEqual(bad["reason"] as? String, "error")
    }

    func testFailuresAreNotCached() async {
        let calls = Calls()
        let limits = makeLimits(status: 500, body: Data("{}".utf8), calls: calls)
        _ = await limits.body(backend: "subscription")
        _ = await limits.body(backend: "subscription")
        XCTAssertEqual(calls.count, 2)
    }

    func testParseDateHandlesMicroseconds() {
        XCTAssertNotNil(PlanLimits.parseDate("2026-12-04T11:29:59.765994+00:00"))
        XCTAssertNotNil(PlanLimits.parseDate("2026-12-04T11:29:59+00:00"))
        XCTAssertNotNil(PlanLimits.parseDate("2026-12-04T11:29:59.765Z"))
        XCTAssertNil(PlanLimits.parseDate("tomorrow"))
    }
}
