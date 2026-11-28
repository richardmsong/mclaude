import XCTest
@testable import mclaude_server

/// docs/design-claude-uplift.md → Skipping permissions
final class SkipPermissionsTests: XCTestCase {
    private func mode(_ p: ClaudeProcess) -> String? {
        let args = p.process.arguments ?? []
        guard let i = args.firstIndex(of: "--permission-mode"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func testLaunchModeFollowsSkipPermissions() {
        let auto = ClaudeProcess(claudePath: "/usr/bin/true", sessionId: "x", resume: false, cwd: "/tmp", oauthToken: nil)
        XCTAssertEqual(mode(auto), "auto")
        let skip = ClaudeProcess(claudePath: "/usr/bin/true", sessionId: "x", resume: false, cwd: "/tmp", oauthToken: nil,
                                 skipPermissions: true)
        XCTAssertEqual(mode(skip), "bypassPermissions")
        // AskUserQuestion / ExitPlanMode still reach the host, and the orphan reaper still matches
        XCTAssertTrue((skip.process.arguments ?? []).joined(separator: " ").contains("--permission-prompt-tool stdio"))
    }

    func testRecordWithoutFieldDecodesAsAutoMode() throws {
        let json = #"{"id":"s1","index":1,"claudeSessionId":"u","cwd":"/tmp","windowName":"tmp","createdAt":0,"hasConversation":false}"#
        let record = try JSONDecoder().decode(ManagedSessionRecord.self, from: Data(json.utf8))
        XCTAssertNil(record.skipPermissions)
    }

    func testCreateRequestDecodesFlag() throws {
        let req = try JSONDecoder().decode(CreateSessionRequest.self, from: Data(#"{"cwd":"/tmp","skipPermissions":true}"#.utf8))
        XCTAssertEqual(req.skipPermissions, true)
        let plain = try JSONDecoder().decode(CreateSessionRequest.self, from: Data(#"{"cwd":"/tmp"}"#.utf8))
        XCTAssertNil(plain.skipPermissions)
    }
}
