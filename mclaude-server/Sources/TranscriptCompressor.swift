import Foundation

/// Applies macOS transparent (APFS) compression to idle Claude Code transcripts to save disk
/// (docs/design-claude-uplift.md → Usage page → Transcript compression). First run
/// `initialDelay` after `start()`, then every `interval`. A transcript qualifies when it was last
/// modified `idleAge` or more ago, isn't compressed yet, isn't open in any process and wasn't
/// declined before at the same size and mtime. Each one is copied with `ditto --hfsCompression`
/// to a hidden temp beside it and renamed over the original only if the original's size and
/// mtime didn't change meanwhile, so readers see the same bytes, size and mtime. One file at a
/// time, on a background task, so request handling never waits on it.
actor TranscriptCompressor {
    /// `UF_COMPRESSED` in `st_flags` (sys/stat.h).
    static let compressedFlag: UInt32 = 0x20
    /// A `.<name>.compressing` temp untouched this long is a leftover (a crash mid-copy), not
    /// another server instance's copy in flight.
    static let staleTempAge: TimeInterval = 3600

    struct FileStat: Equatable, Sendable {
        var size: Int64
        var mtime: timespec
        var ctime: Date
        var flags: UInt32
        var blocks: Int64
        var isRegular: Bool

        var compressed: Bool { flags & TranscriptCompressor.compressedFlag != 0 }
        /// Bytes allocated on disk.
        var diskBytes: Int64 { blocks * 512 }
        var mtimeDate: Date { Date(timeIntervalSince1970: Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9) }

        /// lstat(2): a symlink is reported as such, never followed (renaming over it would replace the link).
        static func of(_ path: String) -> FileStat? {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            return FileStat(size: Int64(st.st_size), mtime: st.st_mtimespec,
                            ctime: Date(timeIntervalSince1970: Double(st.st_ctimespec.tv_sec)),
                            flags: st.st_flags, blocks: Int64(st.st_blocks),
                            isRegular: (st.st_mode & S_IFMT) == S_IFREG)
        }

        static func == (a: FileStat, b: FileStat) -> Bool {
            a.size == b.size && a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec
                && a.ctime == b.ctime && a.flags == b.flags && a.blocks == b.blocks && a.isRegular == b.isRegular
        }
    }

    /// A file macOS declined to compress, retried only once its size or mtime changes.
    struct Key: Hashable, Sendable {
        let path: String
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int

        init(path: String, stat s: FileStat) {
            self.path = path
            size = s.size
            mtimeSec = Int(s.mtime.tv_sec)
            mtimeNsec = Int(s.mtime.tv_nsec)
        }
    }

    struct RunResult: Equatable, Sendable {
        var skipped = false         // lsof failed: nothing was touched
        var candidates = 0
        var compressed = 0
        var declined = 0            // macOS wouldn't compress it
        var changed = 0             // modified while being copied: left alone
        var failed = 0              // ditto or rename failed
        var bytesBefore: Int64 = 0  // on disk, of the files compressed
        var bytesAfter: Int64 = 0
    }

    typealias OpenFiles = @Sendable () async -> Set<String>?
    typealias Copy = @Sendable (_ source: String, _ destination: String) async -> Bool

    private let projectsDir: String
    private let initialDelay: TimeInterval
    private let interval: TimeInterval
    private let idleAge: TimeInterval
    private let openFiles: OpenFiles
    private let copy: Copy
    private var declined = Set<Key>()
    private var loop: Task<Void, Never>?

    init(projectsDir: String = ClaudePaths.projectsDir, initialDelay: TimeInterval = 600,
         interval: TimeInterval = 86_400, idleAge: TimeInterval = 3 * 86_400,
         openFiles: OpenFiles? = nil, copy: @escaping Copy = TranscriptCompressor.ditto) {
        self.projectsDir = projectsDir
        self.initialDelay = initialDelay
        self.interval = interval
        self.idleAge = idleAge
        self.openFiles = openFiles ?? { await TranscriptCompressor.lsofOpenFiles(under: projectsDir) }
        self.copy = copy
    }

    func start() {
        guard loop == nil else { return }
        let (delay, every) = (initialDelay, interval)
        loop = Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            while !Task.isCancelled {
                guard let self else { return }
                await self.runOnce()
                try? await Task.sleep(nanoseconds: UInt64(every * 1e9))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: - One run

    @discardableResult
    func runOnce(now: Date = Date()) async -> RunResult {
        var result = RunResult()
        let paths = UsageIndex.transcriptPaths(projectsDir: projectsDir)
        Self.removeStaleTemps(in: Set(paths.map { ($0 as NSString).deletingLastPathComponent }), now: now)
        guard let open = await openFiles() else {
            print("[compress] lsof failed; skipping this run")
            result.skipped = true
            return result
        }
        let candidates = paths.filter { path in
            guard let s = FileStat.of(path) else { return false }
            return Self.isCandidate(path: path, stat: s, now: now, idleAge: idleAge, open: open, declined: declined)
        }
        result.candidates = candidates.count
        for path in candidates {
            guard !Task.isCancelled else { break }
            await compress(path, into: &result)
        }
        if result.candidates > 0 {
            let f = ByteCountFormatter()
            f.countStyle = .file
            print("[compress] \(result.compressed) of \(result.candidates) idle transcripts compressed, "
                  + "\(f.string(fromByteCount: result.bytesBefore)) -> \(f.string(fromByteCount: result.bytesAfter)) on disk"
                  + " (\(result.declined) declined, \(result.changed) changed meanwhile, \(result.failed) failed)")
        } else {
            print("[compress] no idle uncompressed transcripts")
        }
        return result
    }

    private func compress(_ path: String, into result: inout RunResult) async {
        guard let before = FileStat.of(path) else { return }
        let temp = Self.tempPath(for: path)
        // Another instance's copy in flight (or a leftover not yet stale): leave it for later.
        guard FileStat.of(temp) == nil else { return }
        guard await copy(path, temp), let copied = FileStat.of(temp) else {
            try? FileManager.default.removeItem(atPath: temp)
            result.failed += 1
            return
        }
        guard copied.compressed else {
            try? FileManager.default.removeItem(atPath: temp)
            declined.insert(Key(path: path, stat: before))
            result.declined += 1
            return
        }
        guard let after = FileStat.of(path), Self.unchanged(before, after) else {
            try? FileManager.default.removeItem(atPath: temp)
            result.changed += 1
            return
        }
        guard rename(temp, path) == 0 else {
            let err = String(cString: strerror(errno))
            try? FileManager.default.removeItem(atPath: temp)
            print("[compress] can't replace \(path): \(err)")
            result.failed += 1
            return
        }
        result.compressed += 1
        result.bytesBefore += before.diskBytes
        result.bytesAfter += (FileStat.of(path) ?? copied).diskBytes
    }

    // MARK: - Decisions (static for tests)

    static func isCandidate(path: String, stat s: FileStat, now: Date, idleAge: TimeInterval,
                            open: Set<String>, declined: Set<Key>) -> Bool {
        guard s.isRegular, s.size > 0, !s.compressed else { return false }
        guard now.timeIntervalSince(s.mtimeDate) >= idleAge else { return false }
        guard !declined.contains(Key(path: path, stat: s)) else { return false }
        return !open.contains(path) && !open.contains(realPath(path))
    }

    /// The original may be swapped for its compressed copy only if nothing wrote to it meanwhile.
    static func unchanged(_ before: FileStat, _ after: FileStat) -> Bool {
        after.isRegular && before.size == after.size
            && before.mtime.tv_sec == after.mtime.tv_sec && before.mtime.tv_nsec == after.mtime.tv_nsec
    }

    static func tempPath(for path: String) -> String {
        let ns = path as NSString
        return ns.deletingLastPathComponent + "/." + ns.lastPathComponent + ".compressing"
    }

    static func isTempName(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix(".compressing") && name.count > ".compressing".count + 1
    }

    static func removeStaleTemps(in dirs: Set<String>, now: Date) {
        let fm = FileManager.default
        for dir in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where isTempName(name) {
                let path = "\(dir)/\(name)"
                guard let s = FileStat.of(path), now.timeIntervalSince(s.ctime) >= staleTempAge else { continue }
                try? fm.removeItem(atPath: path)
            }
        }
    }

    static func realPath(_ path: String) -> String {
        realpath(path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? path
    }

    // MARK: - Subprocesses

    /// `ditto --hfsCompression source destination`; true when it exits 0.
    static let ditto: Copy = { source, destination in
        await run("/usr/bin/ditto", ["--hfsCompression", source, destination])?.status == 0
    }

    /// Paths under `dir` open in any process (`lsof -n -Fn` "n" lines), or nil when lsof fails.
    static func lsofOpenFiles(under dir: String) async -> Set<String>? {
        guard let out = await run("/usr/sbin/lsof", ["-n", "-Fn"]), out.status == 0 else { return nil }
        let prefixes = Set([dir, realPath(dir)].map { $0.hasSuffix("/") ? $0 : $0 + "/" })
        var open = Set<String>()
        for line in out.stdout.split(separator: 0x0A) where line.first == UInt8(ascii: "n") {
            guard let path = String(data: Data(line.dropFirst()), encoding: .utf8),
                  prefixes.contains(where: { path.hasPrefix($0) }) else { continue }
            open.insert(path)
        }
        return open
    }

    /// Runs a tool off the cooperative pool; stdout captured, stderr discarded.
    static func run(_ tool: String, _ args: [String]) async -> (status: Int32, stdout: Data)? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .background).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: tool)
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: nil); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: (p.terminationStatus, data))
            }
        }
    }
}
