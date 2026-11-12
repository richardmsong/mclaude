import Foundation

/// Voice input records (docs/plan-observability.md → Voice input).
///
/// Phone hold-to-talk: each press that starts recording is a `voice.press` trace with every
/// recognizer result, the release and what was sent, plus a `voice_truncated` rule break when the
/// sent transcript is much shorter than the longest result seen. Watch replies: logs what watchOS's
/// text input returned (sent along by the watch), what the relay received and what it sent.
/// Only observes. All phone calls arrive on the main thread.
final class VoiceProbe: @unchecked Sendable {
    static let shared = VoiceProbe()

    private final class Press {
        let span: Telemetry.Span
        let start = Date()
        var timeline: [[String: Any]] = []
        var longest = ""
        var longestWords = 0
        var results = 0
        var finalize = "none"
        init(span: Telemetry.Span) { self.span = span }
        var ms: Int { Int(Date().timeIntervalSince(start) * 1000) }
    }

    private var press: Press?
    private var lastTruncatedReport = Date.distantPast

    static func words(_ s: String) -> Int {
        s.split(whereSeparator: { $0.isWhitespace }).count
    }

    // MARK: - Phone hold-to-talk

    /// Recording started for a press.
    func pressStarted() {
        if press != nil { finish(outcome: "cancelled", sent: "", transcript: "") }
        press = Press(span: Telemetry.shared.startSpan("voice.press"))
    }

    func result(text: String, isFinal: Bool, utteranceEnd: Bool, segments: Int, firstTimestamp: Double?) {
        guard let p = press else { return }
        let w = Self.words(text)
        p.results += 1
        var entry: [String: Any] = ["t": p.ms, "kind": "result", "final": isFinal, "text": text,
                                    "words": w, "utterance_end": utteranceEnd, "segments": segments]
        if let firstTimestamp { entry["first_ts"] = firstTimestamp }
        p.timeline.append(entry)
        if w >= p.longestWords { p.longest = text; p.longestWords = w }
    }

    func error(_ error: Error) {
        guard let p = press else { return }
        let e = error as NSError
        p.timeline.append(["t": p.ms, "kind": "error", "domain": e.domain, "code": e.code,
                           "message": e.localizedDescription])
    }

    /// Waiting for the closing result ended (`final`, `error`, `timeout` or `done`).
    func finalized(_ how: String, text: String) {
        guard let p = press else { return }
        p.finalize = how
        p.timeline.append(["t": p.ms, "kind": "release", "finalize": how, "text": text, "words": Self.words(text)])
    }

    /// The press sent `sent` (built from `transcript`), or nothing when `sent` is empty.
    func sent(_ sent: String, transcript: String) {
        finish(outcome: sent.isEmpty ? "empty" : "sent", sent: sent, transcript: transcript)
    }

    func cancelled() {
        finish(outcome: "cancelled", sent: "", transcript: "")
    }

    private func finish(outcome: String, sent: String, transcript: String) {
        guard let p = press else { return }
        press = nil
        let sentWords = Self.words(transcript)
        var outcome = outcome
        let truncated = outcome == "sent" && p.longestWords >= 5 && Double(sentWords) < 0.8 * Double(p.longestWords)
        if truncated { outcome = "truncated" }
        let body = Telemetry.json([
            "timeline": p.timeline, "sent": sent, "transcript": transcript,
            "longest": p.longest, "longest_words": p.longestWords,
        ] as [String: Any])
        let attrs: [String: Any] = [
            "mclaude.origin": "phone",
            "mclaude.voice.outcome": outcome,
            "mclaude.voice.sent_words": sentWords,
            "mclaude.voice.longest_words": p.longestWords,
            "mclaude.voice.results": p.results,
            "mclaude.voice.finalize": p.finalize,
        ]
        let ctx = p.span.context
        Telemetry.shared.log("mclaude.voice.press", body: body, attributes: attrs, in: ctx)
        if truncated, Date().timeIntervalSince(lastTruncatedReport) > 60 {
            lastTruncatedReport = Date()
            var ruleAttrs = attrs
            ruleAttrs["rule"] = "voice_truncated"
            Telemetry.shared.log("mclaude.rule.broken", body: body, attributes: ruleAttrs, in: ctx, severity: 13)
        }
        p.span.end(attributes: ["mclaude.voice.outcome": outcome])
        Telemetry.shared.count("mclaude.voice.presses", attributes: ["outcome": outcome])
    }

    // MARK: - Watch replies

    /// One watch `reply` handled by the relay. `message` is the watch's request; `sent` is the text
    /// sent to the server (nil when nothing was sent); `error` is the send's failure, if any.
    static func watchReply(sessionId: String, message: [String: Any], sent: String?, error: Error?) {
        let received = message["text"] as? String ?? ""
        let input = message["input"] as? [String: Any]
        let pieces = input?["pieces"] as? [[String: Any]]
        let outcome = sent == nil ? "empty" : error == nil ? "ok" : "failed"
        var body: [String: Any] = [
            "received": received, "sent": sent ?? "",
            "pieces": pieces ?? [],
            "open_ms": input?["openMs"] ?? NSNull(),
            "watch_build": input?["watchBuild"] ?? NSNull(),
            "watchos": input?["watchOS"] ?? NSNull(),
        ]
        if let error { body["error"] = String(describing: error) }
        Telemetry.shared.log("mclaude.watch.reply", body: Telemetry.json(body), attributes: [
            "mclaude.origin": "watch",
            "mclaude.session_id": sessionId,
            "mclaude.watch.pieces": pieces?.count ?? -1,
            "mclaude.watch.received_words": words(received),
            "mclaude.watch.sent_words": words(sent ?? ""),
            "mclaude.watch.outcome": outcome,
        ], severity: error == nil ? 9 : 13)
        Telemetry.shared.count("mclaude.watch.replies", attributes: ["outcome": outcome])
    }
}
