import XCTest
@testable import mclaude_server

final class TranscriptCompressorTests: XCTestCase {
    private var dir: String!
    private var projects: String { "\(dir!)/projects" }
    private let fourDaysAgo = Date().addingTimeInterval(-4 * 86_400)

    override func setUp() {
        dir = NSTemporaryDirectory() + "transcript-compressor-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// A compressible transcript (~200 KB of repeated JSON lines), last modified at `mtime`.
    @discardableResult
    private func transcript(_ relPath: String, mtime: Date) throws -> String {
        let path = "\(projects)/\(relPath)"
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let line = #"{"type":"assistant","message":{"id":"msg_1","content":[{"type":"text","text":"hello hello hello"}]}}"#
        FileManager.default.createFile(atPath: path, contents: Data(String(repeating: line + "\n", count: 2_000).utf8))
        try setMtime(path, mtime)
        return path
    }

    private func setMtime(_ path: String, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    private func stat(_ path: String) throws -> TranscriptCompressor.FileStat {
        try XCTUnwrap(TranscriptCompressor.FileStat.of(path))
    }

    /// Skips the test when this filesystem can't hold APFS-compressed files.
    private func requireCompressionSupport() async throws {
        let probe = try transcript("-probe/probe.jsonl", mtime: Date())
        let out = "\(dir!)/probe-out"
        let ok = await TranscriptCompressor.ditto(probe, out)
        let compressed = TranscriptCompressor.FileStat.of(out)?.compressed ?? false
        try? FileManager.default.removeItem(atPath: "\(projects)/-probe")
        try? FileManager.default.removeItem(atPath: out)
        if !ok || !compressed { throw XCTSkip("filesystem doesn't support transparent compression") }
    }

    private func temps() -> [String] {
        let fm = FileManager.default
        return (fm.enumerator(atPath: dir)?.allObjects as? [String] ?? [])
            .filter { TranscriptCompressor.isTempName(($0 as NSString).lastPathComponent) }
    }

    // MARK: - Runs

    func testCompressesIdleTranscriptsOnlyAndKeepsBytesSizeAndMtime() async throws {
        try await requireCompressionSupport()
        let old = try transcript("-proj/old.jsonl", mtime: fourDaysAgo)
        let sub = try transcript("-proj/old/subagents/agent-a.jsonl", mtime: fourDaysAgo)
        let fresh = try transcript("-proj/fresh.jsonl", mtime: Date().addingTimeInterval(-3600))
        let open = try transcript("-proj/open.jsonl", mtime: fourDaysAgo)
        let other = "\(projects)/-proj/notes.txt"
        FileManager.default.createFile(atPath: other, contents: Data(String(repeating: "x", count: 50_000).utf8))
        try setMtime(other, fourDaysAgo)
        let original = try Data(contentsOf: URL(fileURLWithPath: old))
        let before = try stat(old)

        let compressor = TranscriptCompressor(projectsDir: projects, openFiles: { [open] })
        let result = await compressor.runOnce()
        XCTAssertEqual(result.candidates, 2)
        XCTAssertEqual(result.compressed, 2)
        XCTAssertLessThan(result.bytesAfter, result.bytesBefore)

        let after = try stat(old)
        XCTAssertTrue(after.compressed)
        XCTAssertTrue(try stat(sub).compressed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: old)), original)
        XCTAssertEqual(after.size, before.size)
        XCTAssertEqual(after.mtime.tv_sec, before.mtime.tv_sec)
        XCTAssertEqual(after.mtime.tv_nsec, before.mtime.tv_nsec)
        XCTAssertFalse(try stat(fresh).compressed)   // modified under 3 days ago
        XCTAssertFalse(try stat(open).compressed)    // open in some process
        XCTAssertFalse(try stat(other).compressed)   // not a transcript
        XCTAssertEqual(temps(), [])

        // Already compressed: nothing left to do
        let again = await compressor.runOnce()
        XCTAssertEqual(again.candidates, 0)

        // Appending (a resumed session) decompresses it; once idle again, the next run recompresses it
        let fh = try XCTUnwrap(FileHandle(forWritingAtPath: old))
        fh.seekToEndOfFile()
        fh.write(Data("{\"type\":\"user\"}\n".utf8))
        try fh.close()
        XCTAssertFalse(try stat(old).compressed)
        try setMtime(old, fourDaysAgo)
        let third = await compressor.runOnce()
        XCTAssertEqual(third.compressed, 1)
        XCTAssertTrue(try stat(old).compressed)
    }

    func testLeavesFileModifiedDuringCopyAlone() async throws {
        try await requireCompressionSupport()
        let path = try transcript("-proj/s.jsonl", mtime: fourDaysAgo)
        let touched = fourDaysAgo.addingTimeInterval(60)
        let compressor = TranscriptCompressor(projectsDir: projects, openFiles: { [] }, copy: { source, destination in
            let ok = await TranscriptCompressor.ditto(source, destination)
            try? FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: source)  // a write meanwhile
            return ok
        })
        let result = await compressor.runOnce()
        XCTAssertEqual(result.changed, 1)
        XCTAssertEqual(result.compressed, 0)
        XCTAssertFalse(try stat(path).compressed)
        XCTAssertEqual(try stat(path).mtimeDate.timeIntervalSince1970, touched.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(temps(), [])
    }

    func testDeclinedFileIsRetriedOnlyAfterItChanges() async throws {
        let path = try transcript("-proj/s.jsonl", mtime: fourDaysAgo)
        // A copy that comes out uncompressed, as when macOS declines to compress
        let compressor = TranscriptCompressor(projectsDir: projects, openFiles: { [] }, copy: { source, destination in
            await TranscriptCompressor.run("/bin/cp", ["-p", source, destination])?.status == 0
        })
        var result = await compressor.runOnce()
        XCTAssertEqual(result.declined, 1)
        XCTAssertEqual(temps(), [])
        result = await compressor.runOnce()
        XCTAssertEqual(result.candidates, 0)
        try setMtime(path, fourDaysAgo.addingTimeInterval(-60))
        result = await compressor.runOnce()
        XCTAssertEqual(result.candidates, 1)
    }

    func testSkipsRunWhenLsofFails() async throws {
        let path = try transcript("-proj/s.jsonl", mtime: fourDaysAgo)
        let compressor = TranscriptCompressor(projectsDir: projects, openFiles: { nil }, copy: { _, _ in
            XCTFail("nothing may be copied without the open-file list")
            return false
        })
        let result = await compressor.runOnce()
        XCTAssertTrue(result.skipped)
        XCTAssertEqual(result.candidates, 0)
        XCTAssertFalse(try stat(path).compressed)
    }

    func testRemovesOnlyStaleTemps() throws {
        let dirPath = "\(projects)/-proj"
        try FileManager.default.createDirectory(atPath: dirPath, withIntermediateDirectories: true)
        let temp = TranscriptCompressor.tempPath(for: "\(dirPath)/s.jsonl")
        XCTAssertEqual((temp as NSString).lastPathComponent, ".s.jsonl.compressing")
        FileManager.default.createFile(atPath: temp, contents: Data("x".utf8))
        TranscriptCompressor.removeStaleTemps(in: [dirPath], now: Date())
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp))    // possibly another instance's copy in flight
        TranscriptCompressor.removeStaleTemps(in: [dirPath], now: Date().addingTimeInterval(2 * 3600))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp))
    }

    func testLsofFindsOpenTranscript() async throws {
        let path = try transcript("-proj/s.jsonl", mtime: fourDaysAgo)
        let fh = try XCTUnwrap(FileHandle(forReadingAtPath: path))
        defer { try? fh.close() }
        let found = await TranscriptCompressor.lsofOpenFiles(under: projects)
        let open = try XCTUnwrap(found)
        XCTAssertTrue(open.contains(path) || open.contains(TranscriptCompressor.realPath(path)), "\(open)")
        XCTAssertTrue(open.allSatisfy { $0.contains("/projects/") })   // only paths under the projects dir
    }

    // MARK: - Decisions

    private func fileStat(size: Int64 = 100, mtime: Date, flags: UInt32 = 0, regular: Bool = true) -> TranscriptCompressor.FileStat {
        let t = mtime.timeIntervalSince1970
        return .init(size: size, mtime: timespec(tv_sec: Int(t), tv_nsec: 0), ctime: mtime, flags: flags,
                     blocks: 1, isRegular: regular)
    }

    func testCandidateDecision() {
        let now = Date()
        let idle: TimeInterval = 3 * 86_400
        let old = fileStat(mtime: now.addingTimeInterval(-idle - 1))
        func candidate(_ s: TranscriptCompressor.FileStat, path: String = "/p/a.jsonl", open: Set<String> = [],
                       declined: Set<TranscriptCompressor.Key> = []) -> Bool {
            TranscriptCompressor.isCandidate(path: path, stat: s, now: now, idleAge: idle, open: open, declined: declined)
        }
        XCTAssertTrue(candidate(old))
        XCTAssertFalse(candidate(fileStat(mtime: now.addingTimeInterval(-idle + 60))))       // not idle long enough
        XCTAssertFalse(candidate(fileStat(mtime: old.mtimeDate, flags: 0x20)))               // already compressed
        XCTAssertFalse(candidate(fileStat(size: 0, mtime: old.mtimeDate)))                   // empty
        XCTAssertFalse(candidate(fileStat(mtime: old.mtimeDate, regular: false)))            // symlink etc.
        XCTAssertFalse(candidate(old, open: ["/p/a.jsonl"]))
        XCTAssertFalse(candidate(old, declined: [.init(path: "/p/a.jsonl", stat: old)]))
        XCTAssertTrue(candidate(fileStat(size: 101, mtime: old.mtimeDate),                   // grew since declined
                                declined: [.init(path: "/p/a.jsonl", stat: old)]))
    }

    func testSwapOnlyWhenSizeAndMtimeUnchanged() {
        let t = Date().addingTimeInterval(-5 * 86_400)
        let before = fileStat(size: 100, mtime: t)
        XCTAssertTrue(TranscriptCompressor.unchanged(before, fileStat(size: 100, mtime: t)))
        XCTAssertFalse(TranscriptCompressor.unchanged(before, fileStat(size: 120, mtime: t)))
        XCTAssertFalse(TranscriptCompressor.unchanged(before, fileStat(size: 100, mtime: t.addingTimeInterval(1))))
    }
}
