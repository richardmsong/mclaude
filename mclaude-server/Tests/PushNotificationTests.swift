import XCTest
@testable import mclaude_server

/// docs/spec-notifications.md
final class PushNotificationTests: XCTestCase {

    // MARK: - Bodies

    func testToolBodyShowsTheRealCommand() {
        XCTAssertEqual(PushContent.toolBody(toolName: "Bash", input: ["command": "git push --force\n  origin main"]),
                       "Allow Bash? git push --force origin main")
        XCTAssertEqual(PushContent.toolBody(toolName: "Edit", input: ["file_path": "/a/b.swift", "old_string": "x"]),
                       "Allow Edit? /a/b.swift")
        XCTAssertEqual(PushContent.toolBody(toolName: "Mystery", input: [:]), "Allow Mystery?")
        let long = PushContent.toolBody(toolName: "Bash", input: ["command": String(repeating: "word ", count: 100)])
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertLessThanOrEqual(long.count, "Allow Bash? ".count + PushContent.toolSummaryLimit)
    }

    func testShortPlanIsTheWholePlanAsPlainLines() {
        let plan = """
        # Plan

        1. **Fix** the `composer` desync
        - Ship build 162
        > note
        """
        XCTAssertEqual(PushContent.shortPlan(plan), "Plan\n1. Fix the composer desync\nShip build 162\nnote")
    }

    func testLongOrEmptyPlanIsNotShort() {
        XCTAssertNil(PushContent.shortPlan(nil))
        XCTAssertNil(PushContent.shortPlan("  \n # \n"))
        let at = String(repeating: "a", count: 150) + "\n" + String(repeating: "b", count: 150)
        XCTAssertNotNil(PushContent.shortPlan(at))                 // 300, newline not counted
        XCTAssertNil(PushContent.shortPlan(at + "c"))
    }

    func testQuestionBodyListsOptionsOnlyForASingleQuestion() {
        XCTAssertEqual(PushContent.questionBody(question: "Which DB?", options: ["Postgres", "SQLite"], onlyQuestion: true),
                       "Which DB?\nPostgres · SQLite")
        XCTAssertEqual(PushContent.questionBody(question: "Which DB?", options: ["Postgres"], onlyQuestion: false),
                       "Which DB?")
        XCTAssertEqual(PushContent.questionBody(question: "Anything else?", options: [], onlyQuestion: true),
                       "Anything else?")
    }

    func testShortRepliesNeedNoSummary() {
        XCTAssertEqual(PushContent.finishedBodyWithoutSummary(reply: "**Done.** Tests `pass`.", durationMs: 4_000),
                       "Done. Tests pass.")
        XCTAssertEqual(PushContent.finishedBodyWithoutSummary(reply: "", durationMs: 42_000), "Finished after 42 s")
        XCTAssertEqual(PushContent.finishedBodyWithoutSummary(reply: "  ", durationMs: 190_000), "Finished after 3 min")
        XCTAssertNil(PushContent.finishedBodyWithoutSummary(reply: String(repeating: "word ", count: 40), durationMs: 1_000))
    }

    func testModelBodyIsCleanedAndCut() {
        XCTAssertEqual(PushContent.cleanModelBody("\n  \"**Fixed** the `desync`; build 162 is up.\n  Next: test it on device.\"\n"),
                       "Fixed the desync; build 162 is up. Next: test it on device.")
        XCTAssertNil(PushContent.cleanModelBody("  \n\"\"\n"))
        let long = PushContent.cleanModelBody(String(repeating: "lorem ", count: 40))!
        XCTAssertLessThanOrEqual(long.count, PushContent.bodyLimit)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertFalse(long.contains("  "))
    }

    func testFallbackAndSummarizerInput() {
        XCTAssertEqual(PushContent.fallback("## Done\n\n**All** `tests` pass"), "Done All tests pass")
        XCTAssertLessThanOrEqual(PushContent.fallback(String(repeating: "x ", count: 300)).count, PushContent.fallbackLimit)
        let text = String(repeating: "a", count: 4_000) + String(repeating: "b", count: 4_000)
        let input = PushContent.summarizerInput(text)
        XCTAssertTrue(input.hasPrefix(String(repeating: "a", count: 3_000)))
        XCTAssertTrue(input.hasSuffix(String(repeating: "b", count: 3_000)))
        XCTAssertEqual(PushContent.summarizerInput("short"), "short")
    }

    /// The real Haiku call; run with MCLAUDE_LIVE_HAIKU=1 (and MCLAUDE_CLAUDE_PATH, default `claude` on PATH).
    func testLiveSummarizer() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["MCLAUDE_LIVE_HAIKU"] == "1")
        let claudePath = env["MCLAUDE_CLAUDE_PATH"] ?? "\(NSHomeDirectory())/.local/bin/claude"
        let reply = """
        ## Done

        I traced the composer desync to the keyboard's marked text: SwiftUI won't push the cleared \
        text while iOS still holds uncommitted input, so after a send the field kept the old words. \
        The fix sends through the text view directly and waits for in-flight keystrokes. I added a \
        regression test (ComposerSendTests.testMarkedTextClears), ran the suite (212 passing), bumped \
        the build to 162 and uploaded it to TestFlight; App Store Connect shows it as VALID.
        """
        let started = Date()
        let body = await PushSummarizer.body(for: reply, kind: .finished, claudePath: claudePath,
                                             oauthToken: nil)
        print("[live] finished body (\(body.count) chars, \(Int(Date().timeIntervalSince(started)))s): \(body)")
        XCTAssertLessThanOrEqual(body.count, PushContent.bodyLimit)
        let q = "Before I migrate the session store, do you want me to keep the old JSON files around as a backup in ~/.mclaude/backup, or delete them once the SQLite import has been verified?"
        let qBody = await PushSummarizer.body(for: q, kind: .question, claudePath: claudePath, oauthToken: nil)
        print("[live] question body (\(qBody.count) chars): \(qBody)")
        XCTAssertLessThanOrEqual(qBody.count, PushContent.bodyLimit)
    }

    // MARK: - Notified and stale requests (no Claude process is started)

    private var dir: String!

    override func setUp() {
        dir = NSTemporaryDirectory() + "push-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func manager(notified: Bool) async throws -> SessionManager {
        let stateDir = "\(dir!)/state", cwd = "\(dir!)/work"
        try FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let flag = notified ? #","notified":true"# : ""
        let state = """
        {"nextIndex":2,"sessions":[{"id":"s1","index":1,"claudeSessionId":"\(UUID().uuidString.lowercased())","cwd":"\(cwd)","windowName":"w","createdAt":"2026-11-01T10:00:00Z","hasConversation":false,"startOnFirstMessage":true\(flag)}]}
        """
        FileManager.default.createFile(atPath: "\(stateDir)/managed-sessions.json", contents: Data(state.utf8))
        let m = SessionManager(stateDir: stateDir, registryDir: "\(dir!)/registry")
        await m.start()
        return m
    }

    func testMarkReadClearsNotifiedEvenWhenNotUnread() async throws {
        let m = try await manager(notified: true)
        let before = await m.getSession(id: "s1")
        XCTAssertEqual(before?.notified, true)
        XCTAssertNil(before?.unread)
        let ok = await m.markRead(id: "s1")
        XCTAssertTrue(ok)
        let after = await m.getSession(id: "s1")
        XCTAssertNil(after?.notified)
        let saved = try String(contentsOfFile: "\(dir!)/state/managed-sessions.json", encoding: .utf8)
        XCTAssertFalse(saved.contains("\"notified\""))
    }

    func testNotifiedOmittedFromSessionJSONWhenUnset() async throws {
        let m = try await manager(notified: false)
        let s = await m.getSession(id: "s1")!
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
        XCTAssertNil(obj["notified"])
    }

    func testActionsWithAStaleRequestIdDoNothing() async throws {
        let m = try await manager(notified: true)
        let approve = await m.approve(id: "s1", requestId: "req-gone")
        XCTAssertEqual(approve, .stale)
        let cancel = await m.cancel(id: "s1", requestId: "req-gone")
        XCTAssertEqual(cancel, .stale)
        let answer = await m.answerQuestion(id: "s1", answers: ["Q": "A"], requestId: "req-gone")
        XCTAssertEqual(answer, .stale)
        let unknown = await m.approve(id: "s99", requestId: "r")
        XCTAssertEqual(unknown, .failed)
        // A stale action isn't input: the notification stays
        let s = await m.getSession(id: "s1")
        XCTAssertEqual(s?.notified, true)
        // Without a request id, approve with nothing pending still succeeds as before
        let legacy = await m.approve(id: "s1")
        XCTAssertTrue(legacy)
    }
}
