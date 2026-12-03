import XCTest
@testable import mclaude_server

/// docs/plan-bedrock-key.md → Backend, PUT /claude/backend
final class ClaudeBackendTests: XCTestCase {

    static let key = BedrockKeyTests.key()   // issued 2026-11-28 03:15Z, 12 h
    static let validKey: String = {           // expires far in the future
        let url = BedrockKeyTests.url.replacingOccurrences(of: "X-Amz-Date=20261128T031500Z", with: "X-Amz-Date=20991128T031500Z")
        return BedrockKeyTests.key(url)
    }()

    func testBackendFromSettings() {
        func b(_ v: Any?) -> BedrockKey.Backend {
            var env: [String: Any] = [:]
            if let v { env["CLAUDE_CODE_USE_BEDROCK"] = v }
            return BedrockKey.backend(settings: ["env": env])
        }
        XCTAssertEqual(b("1"), .bedrock)
        XCTAssertEqual(b("true"), .bedrock)
        XCTAssertEqual(b(" TRUE "), .bedrock)
        XCTAssertEqual(b("0"), .subscription)
        XCTAssertEqual(b(""), .subscription)
        XCTAssertEqual(b(nil), .subscription)
        XCTAssertEqual(BedrockKey.backend(settings: nil), .subscription)
        XCTAssertEqual(BedrockKey.Status(settings: ["env": ["CLAUDE_CODE_USE_BEDROCK": "0"]]).json["backend"] as? String, "subscription")
        XCTAssertEqual(BedrockKey.Status(settings: BedrockKeyTests.settings(key: Self.key)).json["backend"] as? String, "bedrock")
    }

    /// Switching keeps every other byte, and writes "0" rather than removing the variable.
    func testSetBackendIsByteForByte() throws {
        let original = """
        {
          "env": {"CLAUDE_CODE_USE_BEDROCK" : "1", "AWS_BEARER_TOKEN_BEDROCK": "k", "AWS_REGION": "us-east-1"},
          "note": "CLAUDE_CODE_USE_BEDROCK \\"1\\" here"
        }
        """
        let off = try BedrockKey.updatedSettings(Data(original.utf8), set: ["CLAUDE_CODE_USE_BEDROCK": "0"])
        XCTAssertEqual(String(decoding: off, as: UTF8.self),
                       original.replacingOccurrences(of: #""CLAUDE_CODE_USE_BEDROCK" : "1""#, with: #""CLAUDE_CODE_USE_BEDROCK" : "0""#))
        // An install on the subscription switches back, still byte for byte
        let on = try BedrockKey.updatedSettings(off, key: "new")
        XCTAssertEqual(String(decoding: on, as: UTF8.self),
                       original.replacingOccurrences(of: #""k""#, with: #""new""#))
    }

    func testSetBackendAddsMissingVariable() throws {
        let out = try BedrockKey.updatedSettings(Data(#"{"env": {"AWS_REGION": "us-east-1"}, "model": "opus"}"#.utf8),
                                                 set: ["CLAUDE_CODE_USE_BEDROCK": "0"])
        let parsed = try JSONSerialization.jsonObject(with: out) as! [String: Any]
        XCTAssertEqual(parsed["env"] as? [String: String], ["AWS_REGION": "us-east-1", "CLAUDE_CODE_USE_BEDROCK": "0"])
        XCTAssertEqual(parsed["model"] as? String, "opus")
    }

    func testSwitchBackendGuardsAndWrites() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("backend-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/settings.json"
        func write(_ env: [String: String]) throws {
            try JSONSerialization.data(withJSONObject: ["env": env]).write(to: URL(fileURLWithPath: path))
        }
        func env() -> [String: String] { (BedrockKey.readSettings(path: path)?["env"] as? [String: String]) ?? [:] }
        let continued = ["s3"]

        // To Bedrock with no key, or an expired one: refused, nothing written
        try write(["AWS_REGION": "us-east-1"])
        var out = await BedrockKey.switchBackend(to: .bedrock, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .noKey)
        try write(["AWS_REGION": "us-east-1", "AWS_BEARER_TOKEN_BEDROCK": Self.key])
        out = await BedrockKey.switchBackend(to: .bedrock, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .keyExpired)
        XCTAssertNil(env()["CLAUDE_CODE_USE_BEDROCK"])

        // A valid key: switched on; Bedrock never continues anything
        try write(["AWS_REGION": "us-east-1", "AWS_BEARER_TOKEN_BEDROCK": Self.validKey])
        out = await BedrockKey.switchBackend(to: .bedrock, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .switched(continued: []))
        XCTAssertEqual(env()["CLAUDE_CODE_USE_BEDROCK"], "1")

        // To the subscription when not signed in: refused
        out = await BedrockKey.switchBackend(to: .subscription, path: path, signedIn: { false }, continueSessions: { continued })
        XCTAssertEqual(out, .notSignedIn)
        XCTAssertEqual(env()["CLAUDE_CODE_USE_BEDROCK"], "1")

        // Signed in: "0", the key kept, failed sessions continued
        out = await BedrockKey.switchBackend(to: .subscription, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .switched(continued: continued))
        XCTAssertEqual(env(), ["AWS_REGION": "us-east-1", "AWS_BEARER_TOKEN_BEDROCK": Self.validKey, "CLAUDE_CODE_USE_BEDROCK": "0"])

        // Already there: nothing written, nothing continued
        try FileManager.default.removeItem(atPath: path + ".bak-bedrock")
        out = await BedrockKey.switchBackend(to: .subscription, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .switched(continued: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".bak-bedrock"))

        // An expired key doesn't block switching to the subscription
        try write(["CLAUDE_CODE_USE_BEDROCK": "1", "AWS_BEARER_TOKEN_BEDROCK": Self.key])
        out = await BedrockKey.switchBackend(to: .subscription, path: path, signedIn: { true }, continueSessions: { continued })
        XCTAssertEqual(out, .switched(continued: continued))
    }

    func testSubscriptionContinueMessageIsHidden() {
        XCTAssertEqual(SessionManager.visibleText(ofUserLine: SessionManager.subscriptionResumeText), "")
        let withNote = SessionManager.messageAfterLaunch(resume: SessionManager.subscriptionResumeText,
                                                         note: SessionManager.tasksNotePrefix + "command \"x\". Restart any you still need, then continue.")!
        XCTAssertEqual(SessionManager.visibleText(ofUserLine: withNote), "")
        let line: [String: Any] = ["message": ["role": "user", "content": SessionManager.subscriptionResumeText]]
        XCTAssertNil(JSONLParser.parseUserEvent(json: line, uuid: "u", timestamp: "t"))
    }

    /// On the subscription nothing goes out, and a threshold that passed then isn't sent late.
    func testExpiryPushesSilencedOnSubscription() {
        let expires = BedrockKeyTests.issued.addingTimeInterval(43200)
        var p = BedrockExpiryPushes()
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(-7200)), [])
        XCTAssertEqual(p.due(expiresAt: expires, silenced: true, now: expires.addingTimeInterval(-1200)), [])
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(-600)), [])   // back on Bedrock: "soon" not late
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(1)), [.expired])
        var q = BedrockExpiryPushes()
        _ = q.due(expiresAt: expires, now: expires.addingTimeInterval(-7200))
        XCTAssertEqual(q.due(expiresAt: expires, silenced: true, now: expires.addingTimeInterval(1)), [])
        XCTAssertEqual(q.due(expiresAt: expires, now: expires.addingTimeInterval(60)), [])
    }
}

/// docs/plan-bedrock-key.md → Overview: only a real Claude OAuth token reaches Claude.
final class ClaudeOAuthTokenTests: XCTestCase {
    func testOnlyClaudeOAuthTokensArePassed() {
        XCTAssertNil(ClaudeProcess.claudeOAuthToken(nil))
        XCTAssertNil(ClaudeProcess.claudeOAuthToken("mcs_ac0bd7479100000000000000000000000000000000000000000000000000000000"))
        XCTAssertNil(ClaudeProcess.claudeOAuthToken(""))
        XCTAssertNil(ClaudeProcess.claudeOAuthToken("sk-ant-api03-abc"))   // an API key isn't an OAuth token
        XCTAssertEqual(ClaudeProcess.claudeOAuthToken(" sk-ant-oat01-abc\n"), "sk-ant-oat01-abc")
    }
}
