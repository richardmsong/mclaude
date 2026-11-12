import XCTest
@testable import mclaude_server

/// docs/plan-watch-app.md → Server → Talk (voice from the watch).
final class VoiceTalksTests: XCTestCase {

    /// Each fed chunk adds one word, "w<samples in it>", so the order of feeding shows in the text.
    final class FakeRecognizer: TalkRecognizer, @unchecked Sendable {
        private let lock = NSLock()
        private var words: [String] = []
        private(set) var finishCount = 0
        private(set) var cancelled = false
        var silent = false

        func feed(_ samples: [Int16]) { lock.withLock { words.append("w\(samples.count)") } }
        var transcript: String { lock.withLock { silent ? "" : words.joined(separator: " ") } }
        func finish() async throws -> String {
            lock.withLock { finishCount += 1 }
            return transcript
        }
        func cancel() { lock.withLock { cancelled = true } }
    }

    actor Inputs {
        var sent: [(String, String)] = []
        var outcome: SendOutcome = .sent
        func record(_ id: String, _ text: String) -> SendOutcome { sent.append((id, text)); return outcome }
        func set(_ o: SendOutcome) { outcome = o }
        var count: Int { sent.count }
    }

    private let inputs = Inputs()

    private func makeTalks(supported: Bool = true, silent: Bool = false, sendWait: TimeInterval = 0.3) -> VoiceTalks {
        let inputs = self.inputs
        let box = RecognizerBox()
        self.box = box
        return VoiceTalks(
            isSupported: { supported },
            makeRecognizer: { let r = FakeRecognizer(); r.silent = silent; box.add(r); return r },
            sendInput: { id, text in await inputs.record(id, text) },
            sendWait: sendWait, pollInterval: 0.02)
    }

    final class RecognizerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [FakeRecognizer] = []
        func add(_ r: FakeRecognizer) { lock.withLock { all.append(r) } }
        var first: FakeRecognizer? { lock.withLock { all.first } }
    }
    private var box = RecognizerBox()

    /// A chunk of `n` μ-law bytes.
    private func chunk(_ n: Int) -> Data { Data(repeating: 0xFF, count: n) }

    // MARK: μ-law and transcript

    func testMuLawDecode() {
        XCTAssertEqual(MuLaw.decode(0xFF), 0)
        XCTAssertEqual(MuLaw.decode(0x7F), 0)
        XCTAssertEqual(MuLaw.decode(0x80), 32124)
        XCTAssertEqual(MuLaw.decode(0x00), -32124)
        XCTAssertEqual(MuLaw.decode(0x7E), -8)
        XCTAssertEqual(MuLaw.decode(0xFE), 8)
        XCTAssertEqual(MuLaw.decode(Data([0xFF, 0x80, 0x00])), [0, 32124, -32124])
    }

    func testTranscriptJoin() {
        XCTAssertEqual(TalkTranscript.join(["one", "two"]), "one two")
        XCTAssertEqual(TalkTranscript.join(["I looked at it", ". Also the queue"]), "I looked at it. Also the queue")
        XCTAssertEqual(TalkTranscript.join(["Done", ", then", "?"]), "Done, then?")
        XCTAssertEqual(TalkTranscript.join(["one ", "two"]), "one two")
        XCTAssertEqual(TalkTranscript.join(["one", " two"]), "one two")
        XCTAssertEqual(TalkTranscript.join(["see", "(the log)"]), "see (the log)")
        XCTAssertEqual(TalkTranscript.join([" first.", "", "Still talking "]), "first. Still talking")
        XCTAssertEqual(TalkTranscript.join(["", ""]), "")
    }

    // MARK: Chunks

    func testOutOfOrderAndDuplicateChunks() async {
        let talks = makeTalks()
        var reply = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(10))
        XCTAssertEqual(reply, .ok(text: "", through: -1))
        reply = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(20))
        XCTAssertEqual(reply, .ok(text: "w20 w10", through: 1))
        reply = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(10))  // duplicate
        XCTAssertEqual(reply, .ok(text: "w20 w10", through: 1))
        reply = await talks.audio(session: "s1", talk: "t", seq: 3, bytes: chunk(30))  // gap at 2
        XCTAssertEqual(reply, .ok(text: "w20 w10", through: 1))
        reply = await talks.audio(session: "s1", talk: "t", seq: 3, bytes: chunk(30))  // duplicate while held
        XCTAssertEqual(reply, .ok(text: "w20 w10", through: 1))
        reply = await talks.audio(session: "s1", talk: "t", seq: 2, bytes: chunk(40))
        XCTAssertEqual(reply, .ok(text: "w20 w10 w40 w30", through: 3))
        // Talks are per session.
        reply = await talks.audio(session: "s2", talk: "t", seq: 0, bytes: chunk(5))
        XCTAssertEqual(reply, .ok(text: "w5", through: 0))
    }

    func testUnsupported() async {
        let talks = makeTalks(supported: false)
        let reply = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(10))
        XCTAssertEqual(reply, .unsupported)
    }

    func testTooMuchAudio() async {
        let talks = makeTalks()
        var reply = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(talkMaxAudioBytes - 10))
        XCTAssertEqual(reply, .ok(text: "w\(talkMaxAudioBytes - 10)", through: 0))
        reply = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(11))
        XCTAssertEqual(reply, .tooLarge)
        reply = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(10))  // exactly 10 minutes
        XCTAssertEqual(reply, .ok(text: "w\(talkMaxAudioBytes - 10) w10", through: 1))
    }

    // MARK: Send

    func testSendWaitsThenReportsMissing() async {
        let talks = makeTalks(sendWait: 0.2)
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        _ = await talks.audio(session: "s1", talk: "t", seq: 2, bytes: chunk(3))
        let started = Date()
        let reply = await talks.send(session: "s1", talk: "t", chunks: 4)
        XCTAssertEqual(reply, .missing([1, 3]))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
        let sentCount = await inputs.count
        XCTAssertEqual(sentCount, 0)
        // The talk stays open: the missing chunks, then Send again.
        _ = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(2))
        _ = await talks.audio(session: "s1", talk: "t", seq: 3, bytes: chunk(4))
        let again = await talks.send(session: "s1", talk: "t", chunks: 4)
        XCTAssertEqual(again, .ok(TalkResult(text: "w1 w2 w3 w4", status: "sent", queueId: nil)))
    }

    func testChunksArriveWhileSendWaits() async {
        let talks = makeTalks(sendWait: 2)
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        let send = Task { await talks.send(session: "s1", talk: "t", chunks: 2) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let reply = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(2))
        XCTAssertEqual(reply, .ok(text: "w1 w2", through: 1))
        let result = await send.value
        XCTAssertEqual(result, .ok(TalkResult(text: "w1 w2", status: "sent", queueId: nil)))
        let sent = await inputs.sent
        XCTAssertEqual(sent.map(\.0), ["s1"])
        XCTAssertEqual(sent.map(\.1), ["w1 w2"])
    }

    func testSendIsIdempotent() async {
        let talks = makeTalks()
        await inputs.set(.queued("q7"))
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        async let first = talks.send(session: "s1", talk: "t", chunks: 1)
        async let second = talks.send(session: "s1", talk: "t", chunks: 1)
        let expected = TalkSendReply.ok(TalkResult(text: "w1", status: "queued", queueId: "q7"))
        let (a, b) = await (first, second)
        XCTAssertEqual(a, expected)
        XCTAssertEqual(b, expected)
        let third = await talks.send(session: "s1", talk: "t", chunks: 1)
        XCTAssertEqual(third, expected)
        let sentCount = await inputs.count
        XCTAssertEqual(sentCount, 1)
        XCTAssertEqual(box.first?.finishCount, 1)
        // Sent: later chunks get 409.
        let late = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(1))
        XCTAssertEqual(late, .closed)
    }

    func testEmptyTranscriptSendsNothing() async {
        let talks = makeTalks(silent: true)
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        let reply = await talks.send(session: "s1", talk: "t", chunks: 1)
        XCTAssertEqual(reply, .ok(TalkResult(text: "", status: "empty", queueId: nil)))
        let sentCount = await inputs.count
        XCTAssertEqual(sentCount, 0)
    }

    func testFailedSendCanBeRetried() async {
        let talks = makeTalks()
        await inputs.set(.failed)
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        let reply = await talks.send(session: "s1", talk: "t", chunks: 1)
        XCTAssertEqual(reply, .failed("failed"))
        await inputs.set(.sent)
        let retry = await talks.send(session: "s1", talk: "t", chunks: 1)
        XCTAssertEqual(retry, .ok(TalkResult(text: "w1", status: "sent", queueId: nil)))
        XCTAssertEqual(box.first?.finishCount, 1)                  // finished once, delivered on retry
        let sentCount = await inputs.count
        XCTAssertEqual(sentCount, 2)
    }

    func testSendUnknownTalk() async {
        let talks = makeTalks()
        let none = await talks.send(session: "s1", talk: "t", chunks: 0)
        XCTAssertEqual(none, .ok(TalkResult(text: "", status: "empty", queueId: nil)))
        let missing = await talks.send(session: "s1", talk: "t", chunks: 3)
        XCTAssertEqual(missing, .missing([0, 1, 2]))
    }

    // MARK: Cancel and expiry

    func testCancelClosesTheTalk() async {
        let talks = makeTalks()
        _ = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        await talks.cancel(session: "s1", talk: "t")
        XCTAssertEqual(box.first?.cancelled, true)
        let late = await talks.audio(session: "s1", talk: "t", seq: 1, bytes: chunk(1))
        XCTAssertEqual(late, .closed)
        let send = await talks.send(session: "s1", talk: "t", chunks: 2)
        XCTAssertEqual(send, .closed)
        let sentCount = await inputs.count
        XCTAssertEqual(sentCount, 0)
    }

    func testCancelBeforeAnyChunk() async {
        let talks = makeTalks()
        await talks.cancel(session: "s1", talk: "t")
        let late = await talks.audio(session: "s1", talk: "t", seq: 0, bytes: chunk(1))
        XCTAssertEqual(late, .closed)
    }

    func testIdleTalkIsDiscardedAndResultsForgotten() async {
        let talks = makeTalks()
        _ = await talks.audio(session: "s1", talk: "idle", seq: 0, bytes: chunk(1))
        _ = await talks.audio(session: "s1", talk: "sent", seq: 0, bytes: chunk(1))
        _ = await talks.send(session: "s1", talk: "sent", chunks: 1)
        await talks.sweep(now: Date().addingTimeInterval(30))
        var count = await talks.talkCount()
        XCTAssertEqual(count, 2)
        await talks.sweep(now: Date().addingTimeInterval(61))
        count = await talks.talkCount()
        XCTAssertEqual(count, 1)                                    // the idle one went
        XCTAssertEqual(box.first?.cancelled, true)
        await talks.sweep(now: Date().addingTimeInterval(121))
        count = await talks.talkCount()
        XCTAssertEqual(count, 0)                                    // the sent result went after 2 min
    }
}

/// The real recognizer, end to end through VoiceTalks with speech from `say`. Opt-in (needs macOS 26
/// and the speech model): MCLAUDE_SPEECH_TEST=1 swift test --filter SpeechTalkTests
final class SpeechTalkTests: XCTestCase {
    private func mulaw(_ sample: Int16) -> UInt8 {
        let sign: Int = sample < 0 ? 0x80 : 0
        var s = min(abs(Int(sample)), 32635) + 0x84
        var exponent = 7, mask = 0x4000
        while exponent > 0 && s & mask == 0 { exponent -= 1; mask >>= 1 }
        let mantissa = (s >> (exponent + 3)) & 0x0F
        s = ~(sign | (exponent << 4) | mantissa) & 0xFF
        return UInt8(s)
    }

    func testRealTranscription() async throws {
        guard ProcessInfo.processInfo.environment["MCLAUDE_SPEECH_TEST"] == "1" else { throw XCTSkip("opt-in") }
        guard #available(macOS 26, *) else { throw XCTSkip("needs macOS 26") }
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("talk-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["--data-format=LEI16@16000", "-o", wav.path,
                         "Please check the server logs. Then restart the relay and tell me what changed."]
        try say.run(); say.waitUntilExit()
        let data = try Data(contentsOf: wav)
        // A WAVE file from `say`: find the "data" chunk.
        guard let range = data.range(of: Data("data".utf8)) else { return XCTFail("no data chunk") }
        let pcm = data[(range.upperBound + 4)...]
        let samples: [Int16] = stride(from: pcm.startIndex, to: pcm.endIndex - 1, by: 2).map {
            Int16(bitPattern: UInt16(pcm[$0]) | UInt16(pcm[$0 + 1]) << 8)
        }
        let audio = Data(samples.map(mulaw))

        let sentText = SentBox()
        let talks = VoiceTalks(
            isSupported: { await SpeechModel.shared.locale() != nil },
            makeRecognizer: {
                guard let locale = await SpeechModel.shared.locale() else { return nil }
                return SpeechTalkRecognizer(locale: locale)
            },
            sendInput: { _, text in sentText.set(text); return .sent })
        var seq = 0
        var offset = 0
        while offset < audio.count {
            let end = min(offset + 8000, audio.count)
            let reply = await talks.audio(session: "s1", talk: "t", seq: seq, bytes: audio.subdata(in: offset..<end))
            print("chunk", seq, reply)
            seq += 1; offset = end
            try await Task.sleep(nanoseconds: 500_000_000)        // real time, like the watch
        }
        let started = Date()
        let reply = await talks.send(session: "s1", talk: "t", chunks: seq)
        print("send", reply, String(format: "%.2fs", Date().timeIntervalSince(started)))
        guard case .ok(let result) = reply else { return XCTFail("send: \(reply)") }
        XCTAssertEqual(result.status, "sent")
        XCTAssertTrue(result.text.lowercased().contains("server logs"), result.text)
        XCTAssertTrue(result.text.lowercased().contains("relay"), result.text)
        XCTAssertEqual(sentText.value, result.text)
    }

    final class SentBox: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        func set(_ t: String) { lock.withLock { text = t } }
        var value: String? { lock.withLock { text } }
    }
}
