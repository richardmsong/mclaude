import XCTest
@testable import mclaude_server

/// docs/plan-bedrock-key.md
final class BedrockKeyTests: XCTestCase {

    static let url = "bedrock.amazonaws.com/?Action=CallWithBearerToken&X-Amz-Algorithm=AWS4-HMAC-SHA256"
        + "&X-Amz-Credential=ASIAEXAMPLE%2F20261128%2Fus-east-1%2Fbedrock%2Faws4_request"
        + "&X-Amz-Date=20261128T031500Z&X-Amz-Expires=43200&X-Amz-SignedHeaders=host&X-Amz-Signature=abc123&Version=1"
    static let issued = ISO8601DateFormatter().date(from: "2026-11-28T03:15:00Z")!

    static func key(_ url: String = url, padded: Bool = true) -> String {
        let b64 = Data(url.utf8).base64EncodedString()
        return "bedrock-api-key-" + (padded ? b64 : b64.replacingOccurrences(of: "=", with: ""))
    }

    static func settings(key: String?) -> [String: Any] {
        var env: [String: Any] = ["CLAUDE_CODE_USE_BEDROCK": "1"]
        if let key { env["AWS_BEARER_TOKEN_BEDROCK"] = key }
        return ["env": env]
    }

    // MARK: - Decode and state

    func testDecode() {
        let d = BedrockKey.decode(Self.key())
        XCTAssertEqual(d?.issuedAt, Self.issued)
        XCTAssertEqual(d?.expiresAt, Self.issued.addingTimeInterval(43200))
    }

    func testDecodeWithoutPadding() {
        XCTAssertTrue(Self.key().hasSuffix("="), "the test URL should need padding")
        let d = BedrockKey.decode(Self.key(padded: false))
        XCTAssertEqual(d?.issuedAt, Self.issued)
        XCTAssertEqual(d?.expiresAt, Self.issued.addingTimeInterval(43200))
    }

    func testStateOk() {
        let s = BedrockKey.Status(settings: Self.settings(key: Self.key()), now: Self.issued.addingTimeInterval(60))
        XCTAssertEqual(s.state, .ok)
        let json = s.json
        XCTAssertEqual(json["state"] as? String, "ok")
        XCTAssertEqual(json["issuedAt"] as? String, "2026-11-28T03:15:00Z")
        XCTAssertEqual(json["expiresAt"] as? String, "2026-11-28T15:15:00Z")
        XCTAssertEqual(json["region"] as? String, "us-east-1")
        XCTAssertEqual(json["consoleUrl"] as? String,
                       "https://us-east-1.console.aws.amazon.com/bedrock/home?region=us-east-1#/api-keys?tab=short-term")
        XCTAssertNil(json["key"])
        XCTAssertFalse("\(json)".contains("bedrock-api-key-"))
    }

    func testStateExpired() {
        let s = BedrockKey.Status(settings: Self.settings(key: Self.key()), now: Self.issued.addingTimeInterval(43200))
        XCTAssertEqual(s.state, .expired)
        XCTAssertEqual(s.json["expiresAt"] as? String, "2026-11-28T15:15:00Z")
    }

    func testStateMissing() {
        XCTAssertEqual(BedrockKey.Status(settings: Self.settings(key: nil)).state, .missing)
        XCTAssertEqual(BedrockKey.Status(settings: Self.settings(key: "  ")).state, .missing)
        XCTAssertEqual(BedrockKey.Status(settings: [:]).state, .missing)
        XCTAssertEqual(BedrockKey.Status(settings: nil).state, .missing)
        XCTAssertNil(BedrockKey.Status(settings: nil).json["expiresAt"])
    }

    func testStateUnrecognized() {
        let noExpiry = Self.url.replacingOccurrences(of: "&X-Amz-Expires=43200", with: "")
        let noDate = Self.url.replacingOccurrences(of: "&X-Amz-Date=20261128T031500Z", with: "")
        for key in ["sk-something", "bedrock-api-key-!!!not base64!!!", Self.key(noExpiry), Self.key(noDate),
                    String(Self.key().dropFirst("bedrock-api-key-".count))] {
            XCTAssertNil(BedrockKey.decode(key), key)
            let s = BedrockKey.Status(settings: Self.settings(key: key))
            XCTAssertEqual(s.state, .unrecognized, key)
            XCTAssertNil(s.json["issuedAt"])
        }
    }

    func testRegionFromSettings() {
        let s = BedrockKey.Status(settings: ["env": ["AWS_REGION": "us-west-2"]])
        XCTAssertEqual(s.region, "us-west-2")
        XCTAssertEqual(s.json["consoleUrl"] as? String,
                       "https://us-west-2.console.aws.amazon.com/bedrock/home?region=us-west-2#/api-keys?tab=short-term")
    }

    // MARK: - Install

    static let newKey = key(url.replacingOccurrences(of: "X-Amz-Date=20261128T031500Z", with: "X-Amz-Date=20261128T150000Z"))

    func testInstallReplacesOnlyTheValueByteForByte() throws {
        // Odd spacing, key order, unicode, and the same name inside another string value
        let original = """
        {
          "model" :"opus",   "note": "set \\"AWS_BEARER_TOKEN_BEDROCK\\": \\"x\\" here — ✓",
          "env": {
            "CLAUDE_CODE_USE_BEDROCK": "1",
            "AWS_BEARER_TOKEN_BEDROCK" :   "bedrock-api-key-OLD",
            "AWS_REGION": "us-east-1"
          },
          "permissions": {"allow": ["Bash(ls:*)"], "n": 1.50}
        }

        """
        let out = try BedrockKey.updatedSettings(Data(original.utf8), key: Self.newKey)
        let expected = original.replacingOccurrences(of: "\"bedrock-api-key-OLD\"", with: "\"\(Self.newKey)\"")
        XCTAssertEqual(String(data: out, encoding: .utf8), expected)
    }

    func testInstallAddsMissingEnvVars() throws {
        let original = #"{"model": "opus", "env": {"AWS_BEARER_TOKEN_BEDROCK": "old", "FOO": "bar"}}"#
        let out = try BedrockKey.updatedSettings(Data(original.utf8), key: Self.newKey)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
        let env = try XCTUnwrap(parsed["env"] as? [String: Any])
        XCTAssertEqual(env["AWS_BEARER_TOKEN_BEDROCK"] as? String, Self.newKey)
        XCTAssertEqual(env["CLAUDE_CODE_USE_BEDROCK"] as? String, "1")
        XCTAssertEqual(env["AWS_REGION"] as? String, "us-east-1")
        XCTAssertEqual(env["FOO"] as? String, "bar")
        XCTAssertEqual(parsed["model"] as? String, "opus")
    }

    func testInstallWithoutEnv() throws {
        let out = try BedrockKey.updatedSettings(Data(#"{"model": "opus"}"#.utf8), key: Self.newKey)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
        XCTAssertEqual(parsed["model"] as? String, "opus")
        XCTAssertEqual((parsed["env"] as? [String: String])?["AWS_BEARER_TOKEN_BEDROCK"], Self.newKey)
        XCTAssertEqual(BedrockKey.Status(settings: parsed, now: Self.issued).state, .ok)
    }

    func testInstallRejectsInvalidJSON() {
        for bad in ["{\"env\": {", "", "[1, 2]", #"{"env": "nope"}"#] {
            XCTAssertThrowsError(try BedrockKey.updatedSettings(Data(bad.utf8), key: Self.newKey), bad)
        }
    }

    func testInstallWritesFileAndBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bedrock-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/settings.json"
        let original = "{\n  \"env\": {\"CLAUDE_CODE_USE_BEDROCK\": \"1\", \"AWS_BEARER_TOKEN_BEDROCK\": \"old\", \"AWS_REGION\": \"us-east-1\"}\n}\n"
        try original.write(toFile: path, atomically: true, encoding: .utf8)

        try BedrockKey.install(key: Self.newKey, path: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8),
                       original.replacingOccurrences(of: "\"old\"", with: "\"\(Self.newKey)\""))
        XCTAssertEqual(try String(contentsOfFile: path + ".bak-bedrock", encoding: .utf8), original)
        for p in [path, path + ".bak-bedrock"] {
            let mode = try FileManager.default.attributesOfItem(atPath: p)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, p)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).sorted(), ["settings.json", "settings.json.bak-bedrock"])

        // Not JSON: nothing written
        try "{oops".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try BedrockKey.install(key: Self.newKey, path: path))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "{oops")
        XCTAssertEqual(try String(contentsOfFile: path + ".bak-bedrock", encoding: .utf8), original)
    }

    // MARK: - Continuing failed sessions

    static func ev(_ type: SessionEventType, _ text: String? = nil, model: String? = nil, durationMs: Int? = nil) -> SessionEvent {
        SessionEvent(uuid: UUID().uuidString, timestamp: "2026-11-28T15:20:00.000Z", type: type, text: text,
                     thinking: nil, toolUse: nil, toolResults: nil, model: model, durationMs: durationMs)
    }
    static let failure = ev(.text, "  AWS authentication failed · refresh your AWS credentials", model: "<synthetic>")

    func testQualifyingSession() {
        let turnRow = Self.ev(.system, durationMs: 240_000)
        XCTAssertTrue(SessionManager.continuesAfterBedrockKey(events: [Self.ev(.user, "go"), Self.failure, turnRow],
                                                              turnActive: false, pendingRequest: false))
        // User messages after it are skipped too (e.g. one sent while it failed)
        XCTAssertTrue(SessionManager.continuesAfterBedrockKey(events: [Self.failure, turnRow, Self.ev(.user, "still there?")],
                                                              turnActive: false, pendingRequest: false))
        // Running a turn (still in Claude's retries) or waiting on a request: not yet
        XCTAssertFalse(SessionManager.continuesAfterBedrockKey(events: [Self.failure, turnRow], turnActive: true, pendingRequest: false))
        XCTAssertFalse(SessionManager.continuesAfterBedrockKey(events: [Self.failure, turnRow], turnActive: false, pendingRequest: true))
        // Newer output, a different synthetic message, or a real model's text: no
        XCTAssertFalse(SessionManager.endsOnBedrockAuthFailure([Self.failure, turnRow, Self.ev(.text, "Done.", model: "claude-opus-5-5")]))
        XCTAssertFalse(SessionManager.endsOnBedrockAuthFailure([Self.ev(.text, "Prompt is too long", model: "<synthetic>")]))
        XCTAssertFalse(SessionManager.endsOnBedrockAuthFailure([Self.ev(.text, "AWS authentication failed", model: "claude-opus-5-5")]))
        XCTAssertFalse(SessionManager.endsOnBedrockAuthFailure([Self.failure, Self.ev(.system)]))
        XCTAssertFalse(SessionManager.endsOnBedrockAuthFailure([]))
    }

    func testContinueMessageIsHidden() {
        XCTAssertEqual(SessionManager.bedrockKeyResumeText,
                       "The previous turn failed because the Bedrock API key had expired. A new key is installed, so continue where you left off.")
        XCTAssertEqual(SessionManager.visibleText(ofUserLine: SessionManager.bedrockKeyResumeText), "")
        let withNote = SessionManager.messageAfterLaunch(resume: SessionManager.bedrockKeyResumeText,
                                                         note: SessionManager.tasksNotePrefix + "command \"x\". Restart any you still need, then continue.")!
        XCTAssertEqual(SessionManager.visibleText(ofUserLine: withNote), "")
        let line: [String: Any] = ["message": ["role": "user", "content": SessionManager.bedrockKeyResumeText]]
        XCTAssertNil(JSONLParser.parseUserEvent(json: line, uuid: "u", timestamp: "t"))
    }

    // MARK: - Expiry pushes

    func testExpiryPushes() {
        let expires = Self.issued.addingTimeInterval(43200)
        var p = BedrockExpiryPushes()
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(-3600)), [])
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(-1799)), [.soon])
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(-1700)), [])
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(5)), [.expired])
        XCTAssertEqual(p.due(expiresAt: expires, now: expires.addingTimeInterval(65)), [])
        XCTAssertEqual(p.due(expiresAt: nil, now: expires.addingTimeInterval(125)), [])
        // A new key re-arms both
        let next = expires.addingTimeInterval(43200)
        XCTAssertEqual(p.due(expiresAt: next, now: next.addingTimeInterval(-1000)), [.soon])
        XCTAssertEqual(p.due(expiresAt: next, now: next), [.expired])
    }

    func testExpiryPushesAfterRestart() {
        let expires = Self.issued.addingTimeInterval(43200)
        var inWindow = BedrockExpiryPushes()   // started 10 min before expiry: "soon" already past
        XCTAssertEqual(inWindow.due(expiresAt: expires, now: expires.addingTimeInterval(-600)), [])
        XCTAssertEqual(inWindow.due(expiresAt: expires, now: expires), [.expired])
        var expired = BedrockExpiryPushes()    // expired while down: sent once at startup
        XCTAssertEqual(expired.due(expiresAt: expires, now: expires.addingTimeInterval(3600)), [.expired])
        XCTAssertEqual(expired.due(expiresAt: expires, now: expires.addingTimeInterval(3660)), [])
        var missing = BedrockExpiryPushes()
        XCTAssertEqual(missing.due(expiresAt: nil, now: expires), [])
    }
}
