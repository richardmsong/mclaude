import Foundation
import Observation
#if os(watchOS)
import WatchKit
#endif

/// One talk on the watch (docs/plan-watch-app.md → Talk): records, streams half-second chunks to
/// the Mac through the iPhone (Relay → Talk) as they're recorded, shows the transcript each reply
/// carries, and on Send makes sure every chunk arrived before asking the Mac to send it. Keeps the
/// timeline that goes to the iPhone's telemetry (docs/plan-observability.md → Voice input).
@MainActor @Observable
final class TalkModel {
    enum Phase: Equatable { case starting, recording, stopped, sending, failed, unsupported, denied, done }

    let sessionId: String
    let talkId = UUID().uuidString
    private(set) var phase: Phase = .starting
    /// The transcript so far, from the reply with the highest `through`.
    private(set) var transcript = ""
    private(set) var started: Date?
    private(set) var stoppedAt: Date?
    /// The iPhone can't be reached right now (recording goes on).
    private(set) var unreachable = false
    /// What the Mac sent: its text and `sent` / `queued` / `empty`.
    private(set) var result: (text: String, status: String)?

    static let maxChunks = 1200          // 10 minutes
    static let chunkTimeout: TimeInterval = 10
    static let triesWhileRecording = 3
    static let maxInFlight = 4          // messages
    static let chunksPerMessage = 4     // 2 s of audio, 32 KB

    private let store: WatchStore
    private let recorder = TalkRecorder()
    private var chunks: [Data] = []
    private var samples = 0
    private var delivered = Set<Int>()
    private var inFlight: [Int: Date] = [:]
    private var messagesInFlight = 0
    private var lastDelivery = Date.distantPast
    private var tries: [Int: Int] = [:]
    private var nextTry: [Int: Date] = [:]
    private var shownThrough = -2
    private var pump: Task<Void, Never>?

    private var timeline: [[String: Any]] = []
    private var retries = 0
    private var rtts: [Int] = []
    private var longestWords = 0
    private var sendWaitMs: Int?
    private let createdAt = Date()

    init(sessionId: String, store: WatchStore) {
        self.sessionId = sessionId
        self.store = store
    }

    // MARK: - Recording

    func begin() async {
        note("start")
        guard await TalkRecorder.requestPermission() == .granted else {
            phase = .denied
            note("denied")
            return
        }
        recorder.onChunk = { [weak self] data, count in self?.recorded(data, samples: count) }
        recorder.onInterrupted = { [weak self] in
            self?.note("interrupted")
            self?.stopRecording()
        }
        do {
            try recorder.start()
        } catch {
            note("record_error", ["error": String(describing: error)])
            phase = .stopped
            return
        }
        phase = .recording
        started = Date()
        haptic(.start)
        pump = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.phase != .done, self.phase != .unsupported else { return }
                self.sendDue()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func recorded(_ data: Data, samples count: Int) {
        guard chunks.count < Self.maxChunks else { return }
        chunks.append(data)
        samples += count
        if chunks.count >= Self.maxChunks, phase == .recording {
            note("max_length")
            stopRecording()
            haptic(.stop)
        }
        sendDue()
    }

    private func stopRecording() {
        recorder.stop()   // hands over the last partial chunk first
        if stoppedAt == nil, started != nil { stoppedAt = Date() }
        if phase == .recording { phase = .stopped }
    }

    /// The watch app's state changed (active, inactive, background).
    func appState(_ state: String) { note("app", ["state": state]) }

    // MARK: - Chunks

    /// Sends every chunk that's due (not confirmed, not in flight, past its retry time and, while
    /// recording, under its try limit), oldest first, up to 4 per message and 4 messages at a time.
    /// Nothing goes while the iPhone can't be reached.
    private func sendDue() {
        unreachable = !store.phoneReachable
        guard !unreachable, phase != .unsupported, phase != .done else { return }
        let now = Date()
        let flushing = phase == .sending
        let due = chunks.indices.filter { seq in
            !delivered.contains(seq) && inFlight[seq] == nil && (nextTry[seq] ?? .distantPast) <= now
                && (flushing || (tries[seq] ?? 0) < Self.triesWhileRecording)
        }
        var start = 0
        while start < due.count, messagesInFlight < Self.maxInFlight {
            let batch = Array(due[start..<min(start + Self.chunksPerMessage, due.count)])
            send(batch)
            start += batch.count
        }
    }

    private func send(_ seqs: [Int]) {
        let sentAt = Date()
        for seq in seqs {
            let attempt = (tries[seq] ?? 0) + 1
            tries[seq] = attempt
            if attempt > 1 { retries += 1 }
            inFlight[seq] = sentAt
        }
        messagesInFlight += 1
        note("chunks", ["seqs": seqs, "tries": seqs.map { tries[$0] ?? 1 },
                        "bytes": seqs.reduce(0) { $0 + chunks[$1].count }])
        let message: [String: Any] = [WatchSnapshot.requestKey: WatchSnapshot.requestTalkChunk, "id": sessionId,
                                      "talk": talkId, "sentAt": Int(sentAt.timeIntervalSince1970 * 1000),
                                      "chunks": seqs.map { ["seq": $0, "audio": chunks[$0]] as [String: Any] }]
        Task {
            let reply = await store.talkRequest(message, timeout: Self.chunkTimeout)
            self.chunksReplied(seqs, reply: reply, sentAt: sentAt)
        }
    }

    private func chunksReplied(_ seqs: [Int], reply: [String: Any]?, sentAt: Date) {
        messagesInFlight -= 1
        for seq in seqs { inFlight[seq] = nil }
        let ms = Int(Date().timeIntervalSince(sentAt) * 1000)
        let took = Set(reply?["delivered"] as? [Int] ?? [])
        for seq in seqs where took.contains(seq) { delivered.insert(seq) }
        if !took.isEmpty { lastDelivery = Date() }
        for seq in seqs where !took.contains(seq) { nextTry[seq] = Date().addingTimeInterval(1) }
        guard let reply else {
            note("chunks_failed", ["seqs": seqs, "ms": ms, "error": "no reply"])
            return
        }
        if let error = reply["error"] as? String {
            note("chunks_failed", ["seqs": seqs, "ms": ms, "error": error, "delivered": Array(took)])
            if error == "unsupported" {
                stopRecording()
                phase = .unsupported
                pump?.cancel()
                haptic(.failure)
            }
            return
        }
        rtts.append(ms)
        let through = reply["through"] as? Int ?? -1
        let text = reply["text"] as? String ?? ""
        let words = text.split(whereSeparator: \.isWhitespace).count
        var entry: [String: Any] = ["seqs": seqs, "ms": ms, "through": through, "words": words]
        if let phoneMs = reply["phoneMs"] as? Int { entry["phone_ms"] = phoneMs; entry["hop_ms"] = ms - phoneMs }
        note("chunks_reply", entry)
        if through >= shownThrough {
            shownThrough = through
            transcript = text
            longestWords = max(longestWords, words)
        }
    }

    private var allDelivered: Bool { chunks.indices.allSatisfy { delivered.contains($0) } }

    /// Waits (pumping) until every chunk is confirmed, or none has been for 5 seconds.
    private func waitForDelivery() async {
        let started = Date()
        while !allDelivered {
            let progress = max(lastDelivery, started)
            if Date().timeIntervalSince(progress) > 5 { break }
            sendDue()
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    // MARK: - Send and cancel

    /// Stops recording, makes sure the Mac has every chunk, then asks it to send. True when sent
    /// (or queued, or nothing was heard).
    func send() async -> Bool {
        let tapped = Date()
        note("send_tapped")
        stopRecording()
        phase = .sending
        await waitForDelivery()
        sendWaitMs = Int(Date().timeIntervalSince(tapped) * 1000)
        for attempt in 1...3 {
            let message: [String: Any] = [WatchSnapshot.requestKey: WatchSnapshot.requestTalkSend, "id": sessionId,
                                          "talk": talkId, "chunks": chunks.count, "info": info()]
            let reply = await store.talkRequest(message, timeout: 20)
            guard let reply else { note("send_failed", ["error": "no reply"]); break }
            if reply["ok"] as? Bool == true {
                let text = reply["text"] as? String ?? ""
                let status = reply["status"] as? String ?? "sent"
                note("send_reply", ["status": status, "words": text.split(whereSeparator: \.isWhitespace).count])
                store.applyReplySnapshot(reply)
                result = (text, status)
                phase = .done
                pump?.cancel()
                haptic(.success)
                return true
            }
            if let missing = reply["missing"] as? [Int], attempt < 3 {
                note("send_missing", ["missing": missing.count])
                for seq in missing where chunks.indices.contains(seq) {
                    delivered.remove(seq); nextTry[seq] = nil
                }
                await waitForDelivery()
                continue
            }
            note("send_failed", ["error": reply["error"] as? String ?? "missing"])
            break
        }
        phase = .failed
        haptic(.failure)
        return false
    }

    func cancel() {
        note("cancelled")
        stopRecording()
        pump?.cancel()
        let started = phase != .denied && phase != .starting
        phase = .done
        guard started else { return }
        let message: [String: Any] = [WatchSnapshot.requestKey: WatchSnapshot.requestTalkCancel, "id": sessionId,
                                      "talk": talkId, "info": info()]
        Task { _ = await store.talkRequest(message, timeout: 10) }
    }

    // MARK: - Telemetry (docs/plan-observability.md → Voice input → Watch Talk)

    private func note(_ kind: String, _ extra: [String: Any] = [:]) {
        var entry = extra
        entry["t"] = Int(Date().timeIntervalSince(createdAt) * 1000)
        entry["kind"] = kind
        timeline.append(entry)
        if timeline.count > 400 { timeline.removeFirst(timeline.count - 400) }
    }

    private func info() -> [String: Any] {
        let sorted = rtts.sorted()
        let bundle = Bundle.main.infoDictionary ?? [:]
        #if os(watchOS)
        let watchOS = WKInterfaceDevice.current().systemVersion
        #else
        let watchOS = "?"
        #endif
        var out: [String: Any] = [
            "timeline": timeline, "chunks": chunks.count, "retries": retries,
            "audioMs": samples * 1000 / Int(TalkRecorder.sampleRate),
            "rttP50": sorted.isEmpty ? -1 : sorted[sorted.count / 2], "rttMax": sorted.last ?? -1,
            "longestWords": longestWords,
            "watchBuild": bundle["CFBundleVersion"] as? String ?? "?", "watchOS": watchOS,
        ]
        if let sendWaitMs { out["sendWaitMs"] = sendWaitMs }
        return out
    }

    private enum Haptic { case start, stop, success, failure }

    private func haptic(_ h: Haptic) {
        #if os(watchOS)
        let type: WKHapticType = switch h {
        case .start: .start
        case .stop: .stop
        case .success: .success
        case .failure: .failure
        }
        WKInterfaceDevice.current().play(type)
        #endif
    }
}
