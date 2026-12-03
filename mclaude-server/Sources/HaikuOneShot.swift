import Foundation

/// A one-shot `claude -p --model haiku` call outside any session, in a scratch directory with
/// no session persistence (session titles, recaps, push bodies). Returns raw stdout, or nil on
/// a launch failure, a non-zero exit or a timeout.
enum HaikuOneShot {
    static func run(prompt: String, claudePath: String, oauthToken: String?, scratch: String,
                    timeout: TimeInterval, label: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(prompt: prompt, claudePath: claudePath, oauthToken: oauthToken,
                                                           scratch: scratch, timeout: timeout, label: label))
            }
        }
    }

    private static func runBlocking(prompt: String, claudePath: String, oauthToken: String?, scratch: String,
                                    timeout: TimeInterval, label: String) -> String? {
        let dir = NSTemporaryDirectory() + scratch
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: claudePath)
        process.arguments = ["-p", prompt, "--model", "haiku", "--output-format", "text", "--no-session-persistence"]
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        if let token = ClaudeProcess.claudeOAuthToken(oauthToken) { env["CLAUDE_CODE_OAUTH_TOKEN"] = token }
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin", "/usr/bin", "/bin"]
        env["PATH"] = (extra + (env["PATH"]?.split(separator: ":").map(String.init) ?? [])).joined(separator: ":")
        process.environment = env
        let out = Pipe()
        process.standardOutput = out
        let err = Pipe()
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            print("[\(label)] can't launch \(claudePath): \(error.localizedDescription)")
            return nil
        }
        if done.wait(timeout: DispatchTime.now() + timeout) == .timedOut {
            process.terminate()
            print("[\(label)] timed out")
            return nil
        }
        guard process.terminationStatus == 0 else {
            let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            print("[\(label)] exited \(process.terminationStatus): \(stderr.prefix(200))")
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }
}
