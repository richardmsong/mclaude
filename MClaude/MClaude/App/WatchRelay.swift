import Foundation
import UIKit
import WatchConnectivity
import os

private let liveLog = Logger(subsystem: "com.rsong.mclaude.app", category: "watch-live")

/// Answers the watch app's refresh requests: fetches sessions (and each one's last assistant
/// message) from the server and replies with a snapshot. docs/plan-watch-app.md → Data path.
/// The watch never talks to the network or holds the token; this runs even when the iPhone app
/// was woken in the background, so it reads the saved server settings itself.
final class WatchRelay: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchRelay()

    private let lock = NSLock()
    /// Last message per session, with the activity time and state it was read at.
    private var lastTextCache: [String: (since: Date, state: WatchSession.State, text: String?)] = [:]
    /// Last snapshot whose session list was fetched successfully (served on server errors).
    private var lastGood: [WatchSession] = []

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: - WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { WCSession.default.activate() }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        let type = message[WatchSnapshot.requestKey] as? String
        if type == WatchSnapshot.requestLive { handleLive(message, replyHandler: replyHandler); return }
        if type == WatchSnapshot.requestPrompts || type == WatchSnapshot.requestTurn || type == WatchSnapshot.requestTools {
            handleHistory(type!, message, replyHandler: replyHandler); return
        }
        if type == WatchSnapshot.requestProjects { handleProjects(replyHandler: replyHandler); return }
        if type == WatchSnapshot.requestImage { handleImage(message, replyHandler: replyHandler); return }
        if type == WatchSnapshot.requestTalkChunk || type == WatchSnapshot.requestTalkSend
            || type == WatchSnapshot.requestTalkCancel {
            handleTalk(type!, message, replyHandler: replyHandler); return
        }
        guard type == WatchSnapshot.requestRefresh || type == WatchSnapshot.requestAction
                || type == WatchSnapshot.requestMarkRead || type == WatchSnapshot.requestCreate else {
            replyHandler([:]); return
        }
        // Keep running if iOS woke us in the background just for this request.
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-relay")
        Task {
            var reply: [String: Any] = [:]
            if type == WatchSnapshot.requestAction {
                let outcome = await perform(message)
                reply["ok"] = outcome == .ok
                if outcome == .stale { reply["error"] = "stale" }   // docs/spec-notifications.md → Stale requests
            }
            if type == WatchSnapshot.requestMarkRead { reply["ok"] = await markRead(message["id"] as? String) }
            if type == WatchSnapshot.requestCreate {
                if let id = await create(message["cwd"] as? String) { reply["id"] = id } else { reply["error"] = "server" }
            }
            let snapshot = await buildSnapshot()
            let data = snapshot.encoded() ?? Data()
            reply[WatchSnapshot.messageKey] = data
            replyHandler(reply)
            // The watch shows this "last known state" the next time it opens.
            try? WCSession.default.updateApplicationContext([WatchSnapshot.messageKey: data])
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    /// A notification button tapped on the watch while the iPhone wasn't reachable from it, queued
    /// with `transferUserInfo` (docs/spec-notifications.md → What a button does). Failures post the
    /// local notification here, since the watch gets no reply.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        let type = userInfo[WatchSnapshot.requestKey] as? String
        guard type == WatchSnapshot.requestAction || type == WatchSnapshot.requestMarkRead,
              let id = userInfo["id"] as? String else { return }
        let title = userInfo["title"] as? String ?? ""
        let button = userInfo["button"] as? String ?? ""
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-push-action")
        Task {
            let outcome: ActionOutcome = type == WatchSnapshot.requestMarkRead
                ? (await markRead(id) ? .ok : .failed) : await perform(userInfo)
            if outcome != .ok {
                PushActions.postFailure(sessionId: id, title: title, button: button, stale: outcome == .stale)
            }
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
    }

    // MARK: - Live (docs/plan-watch-app.md → Relay → Live)

    /// Sessions the watch is watching, until when (renewed by each `live` request).
    private var liveSubscriptions: [String: Date] = [:]
    /// Our own WebSocket while anything is subscribed: it pushes `live` frames to the watch.
    private var liveSocket: WSClient?
    private var liveTask: UIBackgroundTaskIdentifier = .invalid
    private var liveSweep: Task<Void, Never>?
    static let liveSubscription: TimeInterval = 10

    private func handleLive(_ message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let config = serverConfig() else { replyHandler(["error": WatchSnapshot.Failure.signedOut.rawValue]); return }
        guard let id = message["id"] as? String else { replyHandler(["error": "server"]); return }
        let client = APIClient(config: config)
        subscribe(id, config: config)
        Task {
            if let data = try? await client.fetchLive(id: id) { replyHandler(["live": data]) }
            else { replyHandler(["error": "server"]) }
        }
    }

    /// Subscribe the watch to `id` for 10 s, opening the WebSocket and keeping the app running.
    private func subscribe(_ id: String, config: ServerConfig) {
        let needsSocket: Bool = lock.withLock {
            liveSubscriptions[id] = Date().addingTimeInterval(Self.liveSubscription)
            return liveSocket == nil
        }
        DispatchQueue.main.async { [self] in
            // One background task while watching; iOS may still suspend us (the watch then polls).
            if liveTask == .invalid {
                liveTask = UIApplication.shared.beginBackgroundTask(withName: "watch-live") { [weak self] in
                    self?.endLiveTask()
                }
            }
        }
        if needsSocket {
            let socket = WSClient(config: config, onSessions: { _, _ in }, onOutput: { _, _ in },
                                  onFullOutput: { _, _ in },
                                  onConnectionChange: { up, reason in
                                      liveLog.info("live socket \(up ? "connected" : "down", privacy: .public) \(reason ?? "", privacy: .public)")
                                  },
                                  onLive: { [weak self] data in self?.forwardLive(data) })
            lock.withLock { liveSocket = socket }
            socket.connect()
        }
        startSweep()
    }

    /// Push a frame to the watch the moment it arrives, if the watch is watching that session.
    private func forwardLive(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? String else { return }
        let watching = lock.withLock { (liveSubscriptions[id] ?? .distantPast) > Date() }
        guard watching, WCSession.default.isReachable else {
            liveLog.info("live frame for \(id, privacy: .public) not forwarded: watching=\(watching) reachable=\(WCSession.default.isReachable)")
            return
        }
        WCSession.default.sendMessage([WatchSnapshot.requestKey: WatchSnapshot.pushLiveFrame, "frame": data],
                                      replyHandler: nil, errorHandler: nil)
    }

    /// Every 2 s: drop lapsed subscriptions; with none left, close the socket and end the task.
    private func startSweep() {
        let running = lock.withLock { liveSweep != nil }
        guard !running else { return }
        let sweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                let socket: WSClient? = self.lock.withLock {
                    self.liveSubscriptions = self.liveSubscriptions.filter { $0.value > Date() }
                    guard self.liveSubscriptions.isEmpty else { return nil }
                    let s = self.liveSocket
                    self.liveSocket = nil
                    self.liveSweep = nil
                    return s
                }
                if let socket {
                    socket.disconnect()
                    DispatchQueue.main.async { self.endLiveTask() }
                    return
                }
            }
        }
        lock.withLock { liveSweep = sweep }
    }

    private func endLiveTask() {
        if liveTask != .invalid { UIApplication.shared.endBackgroundTask(liveTask) }
        liveTask = .invalid
    }

    // MARK: - New session (docs/plan-watch-app.md → Relay → Projects, Create)

    /// Recent projects, most recently used first (unknown last, then by name), at most 15.
    private func handleProjects(replyHandler: @escaping ([String: Any]) -> Void) {
        guard let client = client() else { replyHandler(["error": WatchSnapshot.Failure.signedOut.rawValue]); return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-projects")
        Task {
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            guard let projects = try? await client.fetchProjects() else { replyHandler(["error": "server"]); return }
            let sorted = projects.sorted { a, b in
                switch (a.lastUsed, b.lastUsed) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
                }
            }
            let rows: [[String: Any]] = sorted.prefix(15).map { p in
                var row: [String: Any] = ["name": p.name, "path": p.path]
                if let used = p.lastUsed { row["lastUsed"] = used.timeIntervalSince1970 }
                return row
            }
            replyHandler(["projects": rows])
        }
    }

    /// Creates a session in `cwd`; nil when it failed or the server returned no id.
    private func create(_ cwd: String?) async -> String? {
        guard let client = client(), let cwd, !cwd.isEmpty else { return nil }
        return (try? await client.createSession(cwd: cwd)) ?? nil
    }

    // MARK: - Talk (docs/plan-watch-app.md → Relay → Talk)

    /// A talk chunk, send or cancel from the watch, answered as soon as the server replies. Each
    /// runs in its own background task, so they keep going while the iPhone is in a pocket.
    private func handleTalk(_ type: String, _ message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let received = Date()   // telemetry
        guard let client = client() else { replyHandler(["error": WatchSnapshot.Failure.signedOut.rawValue]); return }
        guard let id = message["id"] as? String, let talk = message["talk"] as? String else {
            replyHandler(["error": "server"]); return
        }
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-talk")
        Task {
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            switch type {
            case WatchSnapshot.requestTalkChunk:
                await relayChunk(client, id: id, talk: talk, message: message, received: received,
                                 replyHandler: replyHandler)
            case WatchSnapshot.requestTalkSend:
                await relaySend(client, id: id, talk: talk, message: message, replyHandler: replyHandler)
            default:
                try? await client.talkCancel(sessionId: id, talkId: talk)
                TalkProbe.shared.ended(talkId: talk, sessionId: id, outcome: "cancelled",
                                       info: message["info"] as? [String: Any], finalText: "", server: "")
                replyHandler([:])
            }
        }
    }

    /// Posts each chunk in the message to the server, in order. Replies with the transcript and
    /// `through` from the last one the server took, and every seq it took.
    private func relayChunk(_ client: APIClient, id: String, talk: String, message: [String: Any], received: Date,
                            replyHandler watchReply: @escaping ([String: Any]) -> Void) async {
        // telemetry: every reply carries the iPhone's handling time, and the watch→iPhone time by the two clocks
        let replyHandler: ([String: Any]) -> Void = { reply in
            var reply = reply
            reply["phoneMs"] = Int(Date().timeIntervalSince(received) * 1000)
            watchReply(reply)
        }
        let wcsMs = (message["sentAt"] as? Int).map { Int(received.timeIntervalSince1970 * 1000) - $0 }
        let chunks = (message["chunks"] as? [[String: Any]] ?? []).compactMap { c -> (Int, Data)? in
            guard let seq = c["seq"] as? Int, let audio = c["audio"] as? Data else { return nil }
            return (seq, audio)
        }
        let background = await MainActor.run { UIApplication.shared.applicationState == .background }
        var delivered: [Int] = []
        var text = ""
        var through = -1
        var failure: String?
        for (seq, audio) in chunks {
            let started = Date()
            let waitMs = Int(started.timeIntervalSince(received) * 1000)   // telemetry
            do {
                let (status, data, timing) = try await client.talkAudio(sessionId: id, talkId: talk, seq: seq, audio: audio)
                TalkProbe.shared.chunk(talkId: talk, sessionId: id, seq: seq, bytes: audio.count, background: background,
                                       ms: Int(Date().timeIntervalSince(started) * 1000), status: status, error: nil,
                                       waitMs: waitMs, wcsMs: wcsMs, timing: timing)
                if status == 200 {
                    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                    delivered.append(seq)
                    text = json["text"] as? String ?? text
                    through = json["through"] as? Int ?? through
                } else if status == 501 {
                    replyHandler(["error": "unsupported"]); return
                } else {
                    failure = "server"
                }
            } catch {
                TalkProbe.shared.chunk(talkId: talk, sessionId: id, seq: seq, bytes: audio.count, background: background,
                                       ms: Int(Date().timeIntervalSince(started) * 1000), status: nil, error: error,
                                       waitMs: waitMs, wcsMs: wcsMs, timing: nil)
                failure = "server"
            }
        }
        if let failure { replyHandler(["error": failure, "delivered": delivered]); return }
        replyHandler(["text": text, "through": through, "delivered": delivered])
    }

    private func relaySend(_ client: APIClient, id: String, talk: String, message: [String: Any],
                           replyHandler: @escaping ([String: Any]) -> Void) async {
        let chunks = message["chunks"] as? Int ?? 0
        let info = message["info"] as? [String: Any]
        _ = await markRead(id)   // like an action
        let started = Date()
        do {
            let (status, data) = try await client.talkSend(sessionId: id, talkId: talk, chunks: chunks)
            let roundTrip = Int(Date().timeIntervalSince(started) * 1000)
            let body = String(data: data, encoding: .utf8) ?? ""
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if status == 200 {
                let text = json["text"] as? String ?? ""
                let outcome = json["status"] as? String ?? "sent"
                TalkProbe.shared.ended(talkId: talk, sessionId: id, outcome: outcome, info: info, finalText: text,
                                       server: body, sendRoundTripMs: roundTrip)
                var reply: [String: Any] = ["ok": true, "text": text, "status": outcome]
                reply[WatchSnapshot.messageKey] = (await buildSnapshot()).encoded() ?? Data()
                replyHandler(reply)
            } else if status == 409, let missing = json["missing"] as? [Int] {
                TalkProbe.shared.sendAttempt(talkId: talk, sessionId: id, info: info, status: status, body: body, failed: false)
                replyHandler(["ok": false, "missing": missing])
            } else {
                TalkProbe.shared.sendAttempt(talkId: talk, sessionId: id, info: info, status: status, body: body, failed: true)
                replyHandler(["ok": false, "error": "server"])
            }
        } catch {
            TalkProbe.shared.sendAttempt(talkId: talk, sessionId: id, info: info, status: nil,
                                         body: String(describing: error), failed: true)
            replyHandler(["ok": false, "error": "server"])
        }
    }

    // MARK: - Turns from history (docs/plan-watch-app.md → Relay → Turns from history)

    private func handleHistory(_ type: String, _ message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let client = client() else { replyHandler(["error": WatchSnapshot.Failure.signedOut.rawValue]); return }
        guard let id = message["id"] as? String else { replyHandler(["error": "server"]); return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-history")
        Task {
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            guard let page = try? await client.fetchHistory(id: id, before: nil, limit: 1000) else {
                replyHandler(["error": "server"]); return
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            switch type {
            case WatchSnapshot.requestPrompts:
                let rows = HistoryTurn.prompts(HistoryTurn.group(page.events))
                replyHandler(["prompts": (try? encoder.encode(rows)) ?? Data("[]".utf8)])
            case WatchSnapshot.requestTurn:
                let turns = HistoryTurn.group(page.events)
                let wanted = message["turn"] as? String ?? "latest"
                let turn = wanted == "latest" ? turns.last : turns.first { $0.id == wanted }
                if let turn, let data = try? encoder.encode(turn) { replyHandler(["turn": data]) }
                else { replyHandler(["turn": NSNull()]) }
            default:
                let ids = message["ids"] as? [String] ?? []
                let tools = HistoryTurn.tools(ids, in: page.events)
                replyHandler(["tools": (try? encoder.encode(tools)) ?? Data("[]".utf8)])
            }
        }
    }

    // MARK: - Image (docs/plan-watch-app.md → Relay → Image)

    private func handleImage(_ message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let client = client() else { replyHandler(["error": WatchSnapshot.Failure.signedOut.rawValue]); return }
        guard let path = message["path"] as? String, path.hasPrefix("/tmp/mclaude-screenshots/"),
              !path.contains("..") else { replyHandler(["error": "server"]); return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "watch-image")
        Task {
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            guard let data = try? await client.fetchImage(path: path), let jpeg = Self.watchJPEG(data) else {
                replyHandler(["error": "server"]); return
            }
            replyHandler(["image": jpeg])
        }
    }

    /// The image as a JPEG for the watch: longer side ≤ 640 px at quality 0.7, then 0.5, then
    /// 480 px at 0.5; nil if it's not an image or still over 60,000 bytes.
    static func watchJPEG(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        func render(_ edge: CGFloat, _ quality: CGFloat) -> Data? {
            let factor = min(1, edge / max(pixels.width, pixels.height))
            let target = CGSize(width: max(1, (pixels.width * factor).rounded()), height: max(1, (pixels.height * factor).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let scaled = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            return scaled.jpegData(compressionQuality: quality)
        }
        for (edge, quality) in [(640.0, 0.7), (640.0, 0.5), (480.0, 0.5)] as [(CGFloat, CGFloat)] {
            if let jpeg = render(edge, quality), jpeg.count <= 60_000 { return jpeg }
        }
        return nil
    }

    enum ActionOutcome { case ok, failed, stale }

    /// Run a watch action against the server (docs/plan-watch-app.md → Relay → Action). An optional
    /// `requestId` (from a notification button) goes to approve, deny and answer; a 409 then means
    /// the request is no longer pending (docs/spec-notifications.md → Stale requests).
    private func perform(_ message: [String: Any]) async -> ActionOutcome {
        guard let client = client(), let id = message["id"] as? String,
              let action = message["action"] as? String else { return .failed }
        let requestId = message["requestId"] as? String
        _ = await markRead(id)   // an action also marks it read
        do {
            switch action {
            case "answer":
                guard let answers = message["answers"] as? [String: String], !answers.isEmpty else { return .failed }
                try await client.answerQuestion(id: id, answers: answers, requestId: requestId)
            case "approve":
                try await client.approve(id: id, requestId: requestId)
            case "deny":
                try await client.cancel(id: id, requestId: requestId)
            case "continue":
                _ = try await client.sendInput(id: id, text: "Continue.")
            case "stop":
                try await client.cancel(id: id)
            case "sendNow":
                try await client.flushQueue(sessionId: id)
            case "reply":
                let text = (message["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    VoiceProbe.watchReply(sessionId: id, message: message, sent: nil, error: nil)   // telemetry
                    return .failed
                }
                do {
                    _ = try await client.sendInput(id: id, text: text)
                    VoiceProbe.watchReply(sessionId: id, message: message, sent: text, error: nil)   // telemetry
                } catch {
                    VoiceProbe.watchReply(sessionId: id, message: message, sent: text, error: error)   // telemetry
                    throw error
                }
            default:
                return .failed
            }
            return .ok
        } catch {
            return (error as? APIError)?.isConflict == true ? .stale : .failed
        }
    }

    /// Server-side read state (docs/plan-watch-app.md → Read state).
    private func markRead(_ id: String?) async -> Bool {
        guard let client = client(), let id else { return false }
        do { try await client.markRead(id: id); return true } catch { return false }
    }

    // MARK: - Snapshot

    /// A client for the saved server settings (nil when not signed in). Also used by notification
    /// buttons, which can run before the app's own state exists.
    func client() -> APIClient? { serverConfig().map { APIClient(config: $0) } }

    /// The saved server settings (nil when not signed in).
    private func serverConfig() -> ServerConfig? {
        let d = UserDefaults.standard
        let token = d.string(forKey: "authToken") ?? ""
        guard !token.isEmpty else { return nil }
        let host = d.string(forKey: "serverHost") ?? "100.90.85.91"
        let port = d.integer(forKey: "serverPort")
        return ServerConfig(host: host, port: port > 0 ? port : 8377, token: token)
    }

    func buildSnapshot() async -> WatchSnapshot {
        guard let client = client() else {
            return WatchSnapshot(fetchedAt: Date(), error: .signedOut, sessions: [])
        }
        guard let sessions = try? await client.fetchSessions() else {
            return WatchSnapshot(fetchedAt: Date(), error: .server, sessions: lock.withLock { lastGood })
        }
        AppDelegate.clearRead(sessions: sessions)   // docs/spec-notifications.md → Clearing notifications
        // The drawer's order: newest last input first, the Ops session last
        let ordered = sessions.filter { !$0.isOps }.sorted(by: sessionOrder) + sessions.filter(\.isOps)
        let base = ordered.map { WatchSession($0, lastText: nil) }
        let cached = lock.withLock { lastTextCache }

        // Reuse a session's last message unless it's working or its activity time changed.
        let texts = await withTaskGroup(of: (String, String??).self) { group in
            for s in base {
                if s.state != .working, let c = cached[s.id], c.since == s.since, c.state == s.state {
                    group.addTask { (s.id, .some(c.text)) }
                    continue
                }
                group.addTask {
                    guard let page = try? await client.fetchHistory(id: s.id, before: nil, limit: 40) else {
                        return (s.id, nil)   // failed: keep the previous value
                    }
                    let last = page.events.last { $0.type == .text && !($0.text ?? "").allSatisfy(\.isWhitespace) }
                    return (s.id, .some(last?.text.map { WatchText.markdownExcerpt($0) }))
                }
            }
            var out: [String: String??] = [:]
            for await (id, text) in group { out[id] = text }
            return out
        }

        let result: [WatchSession] = lock.withLock {
            var next: [String: (since: Date, state: WatchSession.State, text: String?)] = [:]
            let merged = base.map { s -> WatchSession in
                var s = s
                if let fetched = texts[s.id], let text = fetched {
                    s.lastText = text
                    next[s.id] = (s.since, s.state, text)
                } else {
                    s.lastText = lastTextCache[s.id]?.text
                    if let old = lastTextCache[s.id] { next[s.id] = old }
                }
                return s
            }
            lastTextCache = next
            lastGood = merged
            return lastGood
        }
        return WatchSnapshot(fetchedAt: Date(), error: nil, sessions: result)
    }
}
