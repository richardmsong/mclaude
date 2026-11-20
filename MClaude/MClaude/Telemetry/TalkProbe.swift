import Foundation
import Network

/// Watch Talk records (docs/plan-observability.md → Voice input → Watch Talk).
///
/// The iPhone relays each talk's chunks to the server and keeps, per talk, what happened to each
/// one (its app state, the server's round trip and status, or the error). When the talk ends (sent,
/// cancelled, or 90 s after its last chunk with neither) it logs one `mclaude.voice.talk` record in
/// a `voice.talk` trace, with the watch's own timeline (sent along as `info`). Only observes.
/// Called from the relay's tasks, on any thread.
final class TalkProbe: @unchecked Sendable {
    static let shared = TalkProbe()

    private final class Talk {
        let sessionId: String
        let span: Telemetry.Span
        let start = Date()
        var relay: [[String: Any]] = []
        var relayed = 0
        var relayFailed = 0
        var background = 0
        var lastActivity = Date()
        var info: [String: Any] = [:]
        var sendAttempts: [[String: Any]] = []
        /// Network context at the first chunk, and the smallest `ttfb_ms` − `server_ms` (the RTT estimate).
        var net: [String: Any]?
        var rttMs: Int?
        var lastSendFailed = false
        init(sessionId: String, span: Telemetry.Span) { self.sessionId = sessionId; self.span = span }
        var ms: Int { Int(Date().timeIntervalSince(start) * 1000) }
    }

    private let lock = NSLock()
    private var talks: [String: Talk] = [:]
    private var sweep: Task<Void, Never>?
    private var lastLostReport = Date.distantPast
    static let abandonAfter: TimeInterval = 90

    /// The current network path (public API), read at each talk's first chunk.
    private let pathMonitor = NWPathMonitor()
    private var path: NWPath?

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] p in self?.lock.withLock { self?.path = p } }
        pathMonitor.start(queue: DispatchQueue(label: "talk-probe-path", qos: .utility))
    }

    /// `{"interface", "vpn", "ifaces", "expensive", "constrained"}` for a path (nil before the first update).
    static func describe(_ path: NWPath?) -> [String: Any]? {
        guard let path else { return nil }
        let interface: String = path.status != .satisfied ? "none"
            : path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular"
            : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
        let names = path.availableInterfaces.map(\.name)
        return ["interface": interface, "vpn": path.usesInterfaceType(.other) || proxyTunnelActive(),
                "ifaces": names, "expensive": path.isExpensive, "constrained": path.isConstrained]
    }

    /// The system proxy settings list scoped tunnel interfaces while a VPN is up (public CFNetwork API).
    private static func proxyTunnelActive() -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let scoped = settings["__SCOPED__"] as? [String: Any] else { return false }
        return scoped.keys.contains { key in ["utun", "ipsec", "ppp", "tun", "tap"].contains { key.hasPrefix($0) } }
    }

    private func talk(_ talkId: String, sessionId: String) -> Talk {
        if let t = talks[talkId] { return t }
        let t = Talk(sessionId: sessionId, span: Telemetry.shared.startSpan("voice.talk"))
        talks[talkId] = t
        startSweepLocked()
        return t
    }

    /// One chunk relayed: the iPhone app's state, and the server's status and round trip (or the error).
    /// Also the hop split: `waitMs` on the iPhone before the upload, `wcsMs` watch→iPhone by the two
    /// clocks, and the request's timing (URLSession metrics and the server's `Server-Timing`).
    func chunk(talkId: String, sessionId: String, seq: Int, bytes: Int, background: Bool,
               ms: Int, status: Int?, error: Error?, waitMs: Int? = nil, wcsMs: Int? = nil, timing: RequestTiming? = nil) {
        lock.withLock {
            let t = talk(talkId, sessionId: sessionId)
            if t.net == nil { t.net = Self.describe(path) }
            var entry: [String: Any] = ["t": t.ms, "seq": seq, "bytes": bytes,
                                        "app": background ? "background" : "foreground", "ms": ms]
            if let status { entry["status"] = status }
            if let error { entry["error"] = String(describing: error) }
            if let waitMs { entry["wait_ms"] = waitMs }
            if let wcsMs { entry["wcs_ms"] = wcsMs }
            if let timing {
                if let v = timing.reused { entry["reused"] = v }
                if let v = timing.proto { entry["proto"] = v }
                if let v = timing.dnsMs { entry["dns_ms"] = v }
                if let v = timing.connectMs { entry["connect_ms"] = v }
                if let v = timing.tlsMs { entry["tls_ms"] = v }
                if let v = timing.ttfbMs { entry["ttfb_ms"] = v }
                let handle = timing.server["handle"].map { Int($0.rounded()) }
                if let handle { entry["server_ms"] = handle }
                if let v = timing.server["body"] { entry["body_ms"] = Int(v.rounded()) }
                if let ttfb = timing.ttfbMs, let handle { t.rttMs = min(t.rttMs ?? .max, max(0, ttfb - handle)) }
            }
            if t.relay.count < 1200 { t.relay.append(entry) }
            if error == nil, status == 200 { t.relayed += 1 } else { t.relayFailed += 1 }
            if background { t.background += 1 }
            t.lastActivity = Date()
        }
    }

    /// A `talkSend` that didn't finish the talk (missing chunks or an error); the watch may retry.
    func sendAttempt(talkId: String, sessionId: String, info: [String: Any]?, status: Int?, body: String, failed: Bool) {
        lock.withLock {
            let t = talk(talkId, sessionId: sessionId)
            if let info { t.info = info }
            var entry: [String: Any] = ["t": t.ms, "body": body]
            if let status { entry["status"] = status }
            t.sendAttempts.append(entry)
            t.lastSendFailed = failed
            t.lastActivity = Date()
        }
    }

    /// The talk ended: `sent`, `queued`, `empty` (with the final text and server reply) or `cancelled`.
    func ended(talkId: String, sessionId: String, outcome: String, info: [String: Any]?,
               finalText: String, server: String, sendRoundTripMs: Int? = nil) {
        let t: Talk? = lock.withLock {
            let t = talk(talkId, sessionId: sessionId)
            if let info { t.info = info }
            talks[talkId] = nil
            return t
        }
        if let t {
            log(t, talkId: talkId, outcome: outcome, finalText: finalText, server: server, sendRoundTripMs: sendRoundTripMs)
        }
    }

    private func log(_ t: Talk, talkId: String, outcome: String, finalText: String, server: String,
                     sendRoundTripMs: Int? = nil) {
        let info = t.info
        let net = t.net ?? lock.withLock { Self.describe(path) } ?? [:]
        let finalWords = VoiceProbe.words(finalText)
        let longest = info["longestWords"] as? Int ?? 0
        let short = longest >= 5 && Double(finalWords) < 0.8 * Double(longest)
        let lost = outcome == "failed" || outcome == "abandoned" || (short && outcome != "cancelled")
        let body = Telemetry.json([
            "watch": info["timeline"] ?? [], "relay": t.relay, "send_attempts": t.sendAttempts,
            "final": finalText, "server": server,
            "watch_build": info["watchBuild"] ?? NSNull(), "watchos": info["watchOS"] ?? NSNull(), "net": net,
        ] as [String: Any])
        let attrs: [String: Any] = [
            "mclaude.origin": "watch",
            "mclaude.session_id": t.sessionId,
            "mclaude.voice.talk_id": talkId,
            "mclaude.voice.outcome": outcome,
            "mclaude.voice.chunks": info["chunks"] as? Int ?? -1,
            "mclaude.voice.relayed": t.relayed,
            "mclaude.voice.relay_failed": t.relayFailed,
            "mclaude.voice.background_chunks": t.background,
            "mclaude.voice.retries": info["retries"] as? Int ?? -1,
            "mclaude.voice.audio_ms": info["audioMs"] as? Int ?? -1,
            "mclaude.voice.final_words": finalWords,
            "mclaude.voice.longest_words": longest,
            "mclaude.voice.rtt_p50_ms": info["rttP50"] as? Int ?? -1,
            "mclaude.voice.rtt_max_ms": info["rttMax"] as? Int ?? -1,
            "mclaude.voice.send_ms": sendRoundTripMs.map { $0 + (info["sendWaitMs"] as? Int ?? 0) } ?? -1,
            "mclaude.net.interface": net["interface"] as? String ?? "unknown",
            "mclaude.net.vpn": net["vpn"] as? Bool ?? false,
            "mclaude.net.rtt_ms": t.rttMs ?? -1,
        ]
        let ctx = t.span.context
        Telemetry.shared.log("mclaude.voice.talk", body: body, attributes: attrs, in: ctx, severity: lost ? 13 : 9)
        if lost {
            let report: Bool = lock.withLock {
                guard Date().timeIntervalSince(lastLostReport) > 60 else { return false }
                lastLostReport = Date()
                return true
            }
            if report {
                var ruleAttrs = attrs
                ruleAttrs["rule"] = "voice_talk_lost"
                Telemetry.shared.log("mclaude.rule.broken", body: body, attributes: ruleAttrs, in: ctx, severity: 13)
            }
        }
        t.span.end(attributes: ["mclaude.voice.outcome": outcome])
        Telemetry.shared.count("mclaude.voice.talks", attributes: ["outcome": outcome])
    }

    /// Every 15 s: a talk with no activity for 90 s ends as `failed` (its last send failed) or `abandoned`.
    private func startSweepLocked() {
        guard sweep == nil else { return }
        sweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self else { return }
                let stale: [(String, Talk)] = self.lock.withLock {
                    let now = Date()
                    let out = self.talks.filter { now.timeIntervalSince($0.value.lastActivity) > Self.abandonAfter }
                    for (id, _) in out { self.talks[id] = nil }
                    if self.talks.isEmpty { self.sweep = nil }
                    return out.map { ($0.key, $0.value) }
                }
                for (id, t) in stale {
                    self.log(t, talkId: id, outcome: t.lastSendFailed ? "failed" : "abandoned", finalText: "", server: "")
                }
                if self.lock.withLock({ self.sweep == nil }) { return }
            }
        }
    }
}
