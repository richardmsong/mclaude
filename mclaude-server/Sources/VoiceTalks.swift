import Foundation
import AVFoundation
import Speech

/// Watch Talk: a recording from the watch's Talk screen, transcribed on the Mac while it's recorded
/// and sent to the session on Send (docs/plan-watch-app.md → Server → Talk (voice from the watch)).
/// Evidence: one `mclaude.voice.talk.server` record per talk (docs/plan-observability.md → Voice input).

// MARK: - Audio

/// G.711 μ-law → 16-bit linear PCM.
enum MuLaw {
    static let table: [Int16] = (0..<256).map { decode(UInt8($0)) }

    static func decode(_ byte: UInt8) -> Int16 {
        let u = ~byte
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        let magnitude = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return Int16(u & 0x80 != 0 ? -magnitude : magnitude)
    }

    static func decode(_ bytes: Data) -> [Int16] {
        bytes.map { table[Int($0)] }
    }
}

/// Talk audio: 16 kHz mono, one byte (μ-law) per sample.
let talkSampleRate = 16_000
/// Largest chunk body.
let talkMaxChunkBytes = 65_536
/// Most audio one talk may carry (10 minutes).
let talkMaxAudioBytes = 10 * 60 * talkSampleRate

// MARK: - Transcript

enum TalkTranscript {
    /// Joins transcript pieces in order: a space between two pieces unless the boundary already has
    /// whitespace or the next piece starts with (closing) punctuation, e.g. ". Also". Trimmed.
    static func join(_ parts: [String]) -> String {
        var out = ""
        for part in parts where !part.isEmpty {
            if let last = out.last, let first = part.first,
               !last.isWhitespace, !first.isWhitespace, !startsWithPunctuation(first) {
                out.append(" ")
            }
            out += part
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Punctuation that attaches to the word before it. Opening brackets and quotes don't.
    private static func startsWithPunctuation(_ c: Character) -> Bool {
        c.isPunctuation && !"([{“‘«¿¡".contains(c)
    }

    static func words(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }
}

// MARK: - Recognizer

/// One talk's transcription. `feed` and `transcript` are synchronous so the talk actor can feed
/// chunks strictly in order; `finish` ends the audio and returns the final transcript.
protocol TalkRecognizer: AnyObject, Sendable {
    func feed(_ samples: [Int16])
    var transcript: String { get }
    func finish() async throws -> String
    func cancel()
}

enum TalkError: Error, CustomStringConvertible {
    case noAudioFormat
    case notAvailable
    var description: String {
        switch self {
        case .noAudioFormat: return "no audio format for the speech model"
        case .notAvailable: return "transcription not available"
        }
    }
}

/// The speech model for the server's language: found and installed once (at server start), retried
/// 30 s after a failure. nil = this Mac can't transcribe (macOS before 26, unsupported language, or
/// the model couldn't be installed).
actor SpeechModel {
    static let shared = SpeechModel()
    private var current: Task<Locale?, Never>?
    private var failedAt: Date?

    func locale() async -> Locale? {
        if current == nil || (failedAt.map { Date().timeIntervalSince($0) > 30 } ?? false) {
            failedAt = nil
            current = Task { await SpeechModel.install() }
        }
        let task = current!
        let locale = await task.value
        if locale == nil, failedAt == nil, task == current { failedAt = Date() }
        return locale
    }

    private static func install() async -> Locale? {
        guard #available(macOS 26, *) else {
            print("[talk] transcription needs macOS 26")
            return nil
        }
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            print("[talk] no dictation model for \(Locale.current.identifier)")
            return nil
        }
        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                print("[talk] installing the speech model for \(locale.identifier)…")
                try await request.downloadAndInstall()
                print("[talk] speech model installed")
            } else {
                print("[talk] speech model ready (\(locale.identifier))")
            }
        } catch {
            print("[talk] speech model install failed: \(error)")
            return nil
        }
        return locale
    }
}

/// The real recognizer: Apple's on-device long-form dictation (SpeechAnalyzer + DictationTranscriber,
/// punctuation on, volatile and final results). Setup runs in the background; audio fed before it's
/// ready is held and fed once it is.
@available(macOS 26, *)
final class SpeechTalkRecognizer: TalkRecognizer, @unchecked Sendable {
    static let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(talkSampleRate),
                                           channels: 1, interleaved: false)!

    private let lock = NSLock()
    private var finals: [String] = []
    private var volatile = ""
    private var held: [[Int16]] = []
    private var ready = false
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?
    private let input: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var setup: Task<(SpeechAnalyzer, Task<Void, Error>), Error>?

    init(locale: Locale) {
        (input, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let task = Task { try await self.start(locale: locale) }
        lock.withLock { setup = task }
    }

    private func start(locale: Locale) async throws -> (SpeechAnalyzer, Task<Void, Error>) {
        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw TalkError.noAudioFormat
        }
        try await analyzer.prepareToAnalyze(in: format)
        let results = Task {
            for try await result in transcriber.results {
                self.note(String(result.text.characters), final: result.isFinal)
            }
        }
        try await analyzer.start(inputSequence: input)
        lock.withLock {
            analyzerFormat = format
            if !format.isEqual(Self.inputFormat) {
                converter = AVAudioConverter(from: Self.inputFormat, to: format)
            }
            ready = true
            for samples in held { yieldLocked(samples) }
            held = []
        }
        return (analyzer, results)
    }

    private func note(_ text: String, final: Bool) {
        lock.withLock {
            if final { finals.append(text); volatile = "" } else { volatile = text }
        }
    }

    func feed(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        lock.withLock {
            if ready { yieldLocked(samples) } else { held.append(samples) }
        }
    }

    private func yieldLocked(_ samples: [Int16]) {
        let count = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.inputFormat, frameCapacity: count),
              let channel = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = count
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        guard let converter, let format = analyzerFormat else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let capacity = AVAudioFrameCount(Double(count) * format.sampleRate / Self.inputFormat.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { continuation.yield(AnalyzerInput(buffer: out)) }
    }

    var transcript: String {
        lock.withLock { TalkTranscript.join(finals + [volatile]) }
    }

    func finish() async throws -> String {
        guard let setup = lock.withLock({ setup }) else { throw TalkError.notAvailable }
        let started: (SpeechAnalyzer, Task<Void, Error>)
        do { started = try await setup.value } catch { continuation.finish(); throw error }
        let (analyzer, results) = started
        continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        try await results.value
        return lock.withLock { TalkTranscript.join(finals + [volatile]) }
    }

    func cancel() {
        continuation.finish()
        guard let setup = lock.withLock({ setup }) else { return }
        Task {
            guard let started = try? await setup.value else { return }
            await started.0.cancelAndFinishNow()
            started.1.cancel()
        }
    }
}

/// Stands in for a talk cancelled before any audio arrived.
private final class NoRecognizer: TalkRecognizer, @unchecked Sendable {
    func feed(_ samples: [Int16]) {}
    var transcript: String { "" }
    func finish() async throws -> String { "" }
    func cancel() {}
}

// MARK: - Talks

struct TalkResult: Equatable, Sendable {
    let text: String
    let status: String          // sent | queued | empty
    let queueId: String?

    var json: [String: Any] {
        var out: [String: Any] = ["text": text, "status": status]
        if let queueId { out["queueId"] = queueId }
        return out
    }
}

enum TalkAudioReply: Equatable, Sendable {
    case ok(text: String, through: Int)
    case closed           // 409: sent or cancelled
    case tooLarge         // 413: audio past 10 minutes
    case unsupported      // 501
}

enum TalkSendReply: Equatable, Sendable {
    case ok(TalkResult)
    case missing([Int])   // 409, talk stays open
    case closed           // 409: cancelled
    case failed(String)   // 500
    case unsupported      // 501
}

/// All open talks, keyed by session and talk id. Chunks are put in order and fed to the talk's
/// recognizer; Send waits (polling, so chunks keep arriving meanwhile) for missing chunks, finishes
/// the transcription and sends it like typed input. Idle talks are discarded after 60 s; results
/// and cancellations are remembered for 2 min (idempotent Send, 409 on late chunks).
actor VoiceTalks {
    typealias SendInput = @Sendable (_ sessionId: String, _ text: String) async -> SendOutcome

    struct Key: Hashable { let session: String; let talk: String }

    private enum State {
        case open
        case sending(Task<TalkSendReply, Never>)
        case sent(TalkResult, at: Date)
        case failed(String, at: Date)     // the transcription failed; Send replies 500 again
        case cancelled(at: Date)
    }

    private final class Talk {
        let recognizer: any TalkRecognizer
        let startedAt: Date
        var lastActivity: Date
        var nextSeq = 0
        var outOfOrder: [Int: Data] = [:]
        var received = 0
        var duplicates = 0
        var audioBytes = 0
        var fedSamples = 0
        var missingAtSend = 0
        var finalText: String?
        var state: State = .open

        init(recognizer: any TalkRecognizer, now: Date) {
            self.recognizer = recognizer
            startedAt = now
            lastActivity = now
        }

        var through: Int { nextSeq - 1 }

        func has(_ seq: Int) -> Bool { seq < nextSeq || outOfOrder[seq] != nil }
    }

    private var talks: [Key: Talk] = [:]
    private let isSupported: @Sendable () async -> Bool
    private let makeRecognizer: @Sendable () async -> (any TalkRecognizer)?
    private let sendInput: SendInput
    private let idleTimeout: TimeInterval
    private let resultLifetime: TimeInterval
    private let sendWait: TimeInterval
    private let pollInterval: TimeInterval
    private var sweeper: Task<Void, Never>?

    init(isSupported: @escaping @Sendable () async -> Bool,
         makeRecognizer: @escaping @Sendable () async -> (any TalkRecognizer)?,
         sendInput: @escaping SendInput,
         idleTimeout: TimeInterval = 60, resultLifetime: TimeInterval = 120,
         sendWait: TimeInterval = 3, pollInterval: TimeInterval = 0.1) {
        self.isSupported = isSupported
        self.makeRecognizer = makeRecognizer
        self.sendInput = sendInput
        self.idleTimeout = idleTimeout
        self.resultLifetime = resultLifetime
        self.sendWait = sendWait
        self.pollInterval = pollInterval
    }

    /// The server's talks: the real recognizer (macOS 26), input sent through the session manager.
    static func live(monitor: SessionManager) -> VoiceTalks {
        let talks = VoiceTalks(
            isSupported: { await SpeechModel.shared.locale() != nil },
            makeRecognizer: {
                guard #available(macOS 26, *), let locale = await SpeechModel.shared.locale() else { return nil }
                return SpeechTalkRecognizer(locale: locale)
            },
            sendInput: { id, text in await monitor.sendInputOutcome(id: id, text: text, sendEnter: true) })
        Task { await talks.startSweeping() }
        return talks
    }

    func startSweeping(every interval: TimeInterval = 5) {
        guard sweeper == nil else { return }
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                await self?.sweep()
            }
        }
    }

    // MARK: Audio

    func audio(session: String, talk talkId: String, seq: Int, bytes: Data) async -> TalkAudioReply {
        let key = Key(session: session, talk: talkId)
        var talk = talks[key]
        if talk == nil {
            guard await isSupported(), let recognizer = await makeRecognizer() else { return .unsupported }
            // Another chunk may have started the talk while this one waited.
            if let existing = talks[key] {
                recognizer.cancel()
                talk = existing
            } else {
                let new = Talk(recognizer: recognizer, now: Date())
                talks[key] = new
                talk = new
            }
        }
        guard let talk else { return .unsupported }
        // Closed once sent or cancelled, and once its transcription has finished (a send that failed).
        guard case .open = talk.state, talk.finalText == nil else { return .closed }
        talk.lastActivity = Date()
        if talk.has(seq) {
            talk.duplicates += 1
            return .ok(text: talk.recognizer.transcript, through: talk.through)
        }
        guard talk.audioBytes + bytes.count <= talkMaxAudioBytes else { return .tooLarge }
        talk.audioBytes += bytes.count
        talk.received += 1
        talk.outOfOrder[seq] = bytes
        while let next = talk.outOfOrder.removeValue(forKey: talk.nextSeq) {
            let samples = MuLaw.decode(next)
            talk.recognizer.feed(samples)
            talk.fedSamples += samples.count
            talk.nextSeq += 1
        }
        return .ok(text: talk.recognizer.transcript, through: talk.through)
    }

    // MARK: Send

    func send(session: String, talk talkId: String, chunks: Int) async -> TalkSendReply {
        let key = Key(session: session, talk: talkId)
        guard let talk = talks[key] else {
            // Nothing arrived (or the talk was discarded): empty when nothing was recorded,
            // otherwise every chunk is missing, so the watch sends them again.
            if chunks <= 0 { return .ok(TalkResult(text: "", status: "empty", queueId: nil)) }
            guard await isSupported() else { return .unsupported }
            return .missing(Array(0..<chunks))
        }
        talk.lastActivity = Date()
        if let settled = await settled(talk) { return settled }
        talk.missingAtSend = missing(talk, chunks).count
        let deadline = Date().addingTimeInterval(sendWait)
        // Poll so chunks keep arriving (the actor is free while this sleeps).
        while !missing(talk, chunks).isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            guard talks[key] === talk else { return .closed }       // discarded meanwhile
        }
        // State may have changed while waiting (another send, a cancel).
        if let settled = await settled(talk) { return settled }
        let stillMissing = missing(talk, chunks)
        if !stillMissing.isEmpty {
            talk.lastActivity = Date()
            return .missing(stillMissing)
        }
        let task = Task { await self.finishAndSend(key: key, talk: talk) }
        talk.state = .sending(task)
        return await task.value
    }

    /// The reply for a talk that's already sent, sending, failed or cancelled; nil while open.
    private func settled(_ talk: Talk) async -> TalkSendReply? {
        switch talk.state {
        case .open: return nil
        case .sent(let result, _): return .ok(result)
        case .failed(let error, _): return .failed(error)
        case .cancelled: return .closed
        case .sending(let task): return await task.value
        }
    }

    private func missing(_ talk: Talk, _ chunks: Int) -> [Int] {
        guard chunks > talk.nextSeq else { return [] }
        return (talk.nextSeq..<chunks).filter { talk.outOfOrder[$0] == nil }
    }

    private func finishAndSend(key: Key, talk: Talk) async -> TalkSendReply {
        let finishStart = Date()
        var finalizeMs: Int?
        let text: String
        if let done = talk.finalText {
            text = done                                           // a retry after a failed send
        } else {
            do {
                text = try await talk.recognizer.finish()
                talk.finalText = text
                finalizeMs = Int(Date().timeIntervalSince(finishStart) * 1000)
            } catch {
                finalizeMs = Int(Date().timeIntervalSince(finishStart) * 1000)
                let message = "\(error)"
                talk.state = .failed(message, at: Date())          // the recognizer is gone; nothing to retry
                log(key, talk, outcome: "failed", text: talk.recognizer.transcript, finalizeMs: finalizeMs, error: message)
                return .failed(message)
            }
        }
        talk.lastActivity = Date()
        if text.isEmpty {
            let result = TalkResult(text: "", status: "empty", queueId: nil)
            talk.state = .sent(result, at: Date())
            log(key, talk, outcome: "empty", text: text, finalizeMs: finalizeMs, result: result)
            return .ok(result)
        }
        let outcome = await sendInput(key.session, text)
        let result: TalkResult
        switch outcome {
        case .queued(let queueId): result = TalkResult(text: text, status: "queued", queueId: queueId)
        case .sent, .answered: result = TalkResult(text: text, status: "sent", queueId: nil)
        case .failed:
            // The transcript is kept; Send again retries delivering it.
            talk.state = .open
            talk.lastActivity = Date()
            log(key, talk, outcome: "failed", text: text, finalizeMs: finalizeMs, error: "send input failed")
            return .failed("failed")
        }
        talk.state = .sent(result, at: Date())
        log(key, talk, outcome: result.status, text: text, finalizeMs: finalizeMs, result: result)
        return .ok(result)
    }

    // MARK: Cancel / discard

    func cancel(session: String, talk talkId: String) {
        let key = Key(session: session, talk: talkId)
        guard let talk = talks[key] else {
            // No chunk arrived yet: remember the cancel so a late chunk gets 409 instead of starting it.
            let gone = Talk(recognizer: NoRecognizer(), now: Date())
            gone.state = .cancelled(at: Date())
            talks[key] = gone
            log(key, gone, outcome: "cancelled", text: "")
            return
        }
        switch talk.state {
        case .open:
            talk.state = .cancelled(at: Date())
            talk.recognizer.cancel()
            log(key, talk, outcome: "cancelled", text: talk.finalText ?? talk.recognizer.transcript)
        case .sending, .sent, .failed, .cancelled:
            break                                                  // already settled; DELETE is a no-op
        }
    }

    /// Discards talks idle for `idleTimeout` and forgets results and cancellations after `resultLifetime`.
    func sweep(now: Date = Date()) {
        for (key, talk) in talks {
            switch talk.state {
            case .open where now.timeIntervalSince(talk.lastActivity) >= idleTimeout:
                talk.recognizer.cancel()
                log(key, talk, outcome: "expired", text: talk.finalText ?? talk.recognizer.transcript)
                talks[key] = nil
            case .sent(_, let at) where now.timeIntervalSince(at) >= resultLifetime,
                 .failed(_, let at) where now.timeIntervalSince(at) >= resultLifetime,
                 .cancelled(let at) where now.timeIntervalSince(at) >= resultLifetime:
                talks[key] = nil
            default:
                break
            }
        }
    }

    // MARK: Telemetry

    private func log(_ key: Key, _ talk: Talk, outcome: String, text: String, finalizeMs: Int? = nil,
                     result: TalkResult? = nil, error: String? = nil) {
        var attrs: [String: Any] = [
            "mclaude.session_id": key.session,
            "mclaude.voice.talk_id": key.talk,
            "mclaude.voice.outcome": outcome,
            "mclaude.voice.chunks_received": talk.received,
            "mclaude.voice.duplicates": talk.duplicates,
            "mclaude.voice.missing_at_send": talk.missingAtSend,
            "mclaude.voice.through": talk.through,
            "mclaude.voice.audio_ms": talk.fedSamples * 1000 / talkSampleRate,
            "mclaude.voice.final_words": TalkTranscript.words(text),
            "mclaude.voice.duration_ms": Int(Date().timeIntervalSince(talk.startedAt) * 1000),
        ]
        if let finalizeMs { attrs["mclaude.voice.finalize_ms"] = finalizeMs }
        if let error { attrs["mclaude.voice.error"] = error }
        var body: [String: Any] = ["text": text]
        if let result { body["reply"] = result.json }
        if let error { body["error"] = error }
        let json = (try? JSONSerialization.data(withJSONObject: body)).flatMap { String(data: $0, encoding: .utf8) }
        Telemetry.shared.log("mclaude.voice.talk.server", body: json, attributes: attrs,
                             in: Telemetry.currentRequest,
                             severity: outcome == "failed" ? 17 : 9)  // telemetry
    }

    // MARK: Test hooks

    func talkCount() -> Int { talks.count }
}
