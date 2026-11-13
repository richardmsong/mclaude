import Foundation
import Observation
import UIKit
import UserNotifications
import WatchConnectivity
import os

private let liveLog = Logger(subsystem: "com.rsong.mclaude.watch", category: "live")

/// The watch's view of MClaude: the latest snapshot relayed by the iPhone app, refreshed every
/// 15 seconds while the app is on screen, plus read state and actions that go back through the
/// iPhone. docs/plan-watch-app.md → Relay, Watch app.
@MainActor @Observable
final class WatchStore: NSObject {
    enum LinkProblem { case phoneUnreachable }

    private(set) var snapshot: WatchSnapshot?
    /// Set when the latest refresh didn't get a reply from the iPhone app.
    private(set) var linkProblem: LinkProblem?
    /// Sessions marked read on the watch, so they read as read before a newer snapshot confirms.
    private(set) var localSeen: [String: Date] = [:]
    /// A tapped notification asks the list to open this session.
    var openRequest: String?
    /// The session whose screen is open: its notifications show no banner (docs/spec-notifications.md → Clearing notifications).
    var visibleSessionId: String?
    /// The live turn per session while its live view is open (docs/plan-watch-app.md → Live view).
    private(set) var live: [String: LiveTurn] = [:]
    /// When a pushed frame (or a live reply) last arrived, per session.
    private var liveHeard: [String: Date] = [:]
    /// Goes up on every change to a session's live turn (what the live view follows).
    private(set) var liveRevision: [String: Int] = [:]

    private static let savedKey = "lastSnapshot"
    private static let seenKey = "localSeen"
    private var activated = false
    private var inFlight = false
    private var currentAttempt: UUID?

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: Self.savedKey) {
            snapshot = WatchSnapshot.decode(data)
        }
        if let saved = UserDefaults.standard.dictionary(forKey: Self.seenKey) as? [String: Double] {
            localSeen = saved.mapValues { Date(timeIntervalSince1970: $0) }
        }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(PushActions.categories)
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    // MARK: - List (docs/plan-watch-app.md → Session list)

    /// In the snapshot's order: newest last input first, Ops last (the iPhone sorts it).
    var sessions: [WatchSession] { snapshot?.sessions ?? [] }

    /// The session's dot, counting a read made on the watch after the snapshot was fetched.
    func dot(_ s: WatchSession) -> SessionDot? {
        let readLocally = localSeen[s.id].map { $0 > (snapshot?.fetchedAt ?? .distantPast) } ?? false
        return s.dot(readLocally: readLocally)
    }

    /// Sessions with a dot (needs you, working, background, unread); status never reorders them.
    var listed: [WatchSession] { sessions.filter { dot($0) != nil } }
    var read: [WatchSession] { sessions.filter { dot($0) == nil } }


    func session(_ id: String) -> WatchSession? { sessions.first { $0.id == id } }

    // MARK: - Refresh

    /// Ask the iPhone app for a fresh snapshot (no-op while one is in flight).
    func refresh() {
        guard activated, !inFlight else { return }
        let session = WCSession.default
        guard session.isReachable else { linkProblem = .phoneUnreachable; return }
        inFlight = true
        let attempt = UUID()
        currentAttempt = attempt
        session.sendMessage([WatchSnapshot.requestKey: WatchSnapshot.requestRefresh], replyHandler: { reply in
            let data = reply[WatchSnapshot.messageKey] as? Data
            Task { @MainActor in self.finish(attempt, data: data) }
        }, errorHandler: { _ in
            Task { @MainActor in self.finish(attempt, data: nil) }
        })
        // No reply within 10 seconds: show "iPhone not reachable" (a late reply still applies).
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if self.currentAttempt == attempt, self.inFlight {
                self.inFlight = false
                self.linkProblem = .phoneUnreachable
            }
        }
    }

    private func finish(_ attempt: UUID, data: Data?) {
        if currentAttempt == attempt { inFlight = false }
        guard let data, let snap = WatchSnapshot.decode(data) else {
            if currentAttempt == attempt { linkProblem = .phoneUnreachable }
            return
        }
        apply(snap, data: data)
        linkProblem = nil
    }

    private func apply(_ snap: WatchSnapshot, data: Data) {
        // Never let an older snapshot (e.g. a late application context) replace a newer one.
        if let current = snapshot, current.fetchedAt > snap.fetchedAt { return }
        snapshot = snap
        UserDefaults.standard.set(data, forKey: Self.savedKey)
    }

    // MARK: - Read state and actions

    /// Opening a session on the watch marks it read: here at once, and on the server via the iPhone.
    func markRead(_ id: String) {
        let now = Date()
        localSeen[id] = now
        let ids = Set(sessions.map(\.id))
        if !ids.isEmpty { localSeen = localSeen.filter { ids.contains($0.key) } }
        UserDefaults.standard.set(localSeen.mapValues(\.timeIntervalSince1970), forKey: Self.seenKey)
        guard activated, WCSession.default.isReachable else { return }
        WCSession.default.sendMessage([WatchSnapshot.requestKey: WatchSnapshot.requestMarkRead, "id": id],
                                      replyHandler: { reply in
            guard let data = reply[WatchSnapshot.messageKey] as? Data, let snap = WatchSnapshot.decode(data) else { return }
            Task { @MainActor in self.apply(snap, data: data) }
        }, errorHandler: nil)
    }

    /// Send an action (answer, approve, deny, continue, reply) through the iPhone app. True on success.
    func perform(_ action: String, on id: String, extra: [String: Any] = [:]) async -> Bool {
        guard activated, WCSession.default.isReachable else { linkProblem = .phoneUnreachable; return false }
        var message = extra
        message[WatchSnapshot.requestKey] = WatchSnapshot.requestAction
        message["id"] = id
        message["action"] = action
        // Give up after 20 seconds (the iPhone may be slow to wake and call the server).
        guard let reply = await request(message, timeout: 20) else { return false }
        if let data = reply[WatchSnapshot.messageKey] as? Data, let snap = WatchSnapshot.decode(data) {
            apply(snap, data: data)
            linkProblem = nil
        }
        localSeen[id] = Date()
        return reply["ok"] as? Bool == true
    }

    /// A notification button tapped on the watch: the matching relay request to the iPhone app,
    /// which makes the server call (docs/spec-notifications.md → What a button does). When the
    /// iPhone isn't reachable from here (e.g. the watch app runs in the background), the request
    /// is queued with `transferUserInfo` and the iPhone app reports any failure itself.
    func notificationAction(_ button: String, session id: String, title: String, requestId: String?,
                            question: String?, text: String?) async {
        let reply = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var message: [String: Any] = ["id": id, WatchSnapshot.requestKey: WatchSnapshot.requestAction]
        switch button {
        case PushActions.allow, PushActions.approve: message["action"] = "approve"
        case PushActions.deny, PushActions.reject: message["action"] = "deny"
        case PushActions.reply:
            guard !reply.isEmpty else { return }   // empty Reply does nothing
            if let question, !question.isEmpty {
                message["action"] = "answer"
                message["answers"] = [question: reply]
            } else {
                message["action"] = "reply"
                message["text"] = reply
            }
        case PushActions.markRead: message[WatchSnapshot.requestKey] = WatchSnapshot.requestMarkRead
        default: return
        }
        if let requestId, !requestId.isEmpty { message["requestId"] = requestId }
        localSeen[id] = Date()
        // Launched in the background for this button: give the relay a moment to activate.
        for _ in 0..<20 where !activated { try? await Task.sleep(for: .milliseconds(250)) }
        guard activated else { return PushActions.postFailure(sessionId: id, title: title, button: button, stale: false) }
        guard WCSession.default.isReachable else {
            message["title"] = title
            message["button"] = button
            WCSession.default.transferUserInfo(message)
            return
        }
        guard let answer = await request(message, timeout: 20) else {
            return PushActions.postFailure(sessionId: id, title: title, button: button, stale: false)
        }
        applyReplySnapshot(answer)
        if answer["ok"] as? Bool != true {
            PushActions.postFailure(sessionId: id, title: title, button: button, stale: answer["error"] as? String == "stale")
        }
    }

    /// Send one request to the iPhone app and wait for its reply (nil: unreachable, error or timeout).
    private func request(_ message: [String: Any], timeout: TimeInterval) async -> [String: Any]? {
        guard activated, WCSession.default.isReachable else { return nil }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            WCSession.default.sendMessage(message, replyHandler: { once.resume($0) },
                                          errorHandler: { _ in once.resume(nil) })
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
        }
    }

    // MARK: - Talk (docs/plan-watch-app.md → Talk)

    var phoneReachable: Bool { activated && WCSession.default.isReachable }

    /// A talk request (chunk, send, cancel) to the iPhone app; nil when unreachable or no reply in time.
    func talkRequest(_ message: [String: Any], timeout: TimeInterval) async -> [String: Any]? {
        await request(message, timeout: timeout)
    }

    /// Applies the fresh snapshot a talk send replies with.
    func applyReplySnapshot(_ reply: [String: Any]) {
        guard let data = reply[WatchSnapshot.messageKey] as? Data, let snap = WatchSnapshot.decode(data) else { return }
        apply(snap, data: data)
        linkProblem = nil
    }

    // MARK: - New session (docs/plan-watch-app.md → New session)

    struct Project: Identifiable, Equatable {
        let name: String
        let path: String
        let lastUsed: Date?
        var id: String { path }
    }

    /// Recent projects, most recently used first; nil when the request failed.
    func projects() async -> [Project]? {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestProjects], timeout: 20),
              let rows = reply["projects"] as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let name = row["name"] as? String, let path = row["path"] as? String else { return nil }
            return Project(name: name, path: path,
                           lastUsed: (row["lastUsed"] as? Double).map(Date.init(timeIntervalSince1970:)))
        }
    }

    /// Creates a session in `cwd` and applies the fresh snapshot; the new session's id, or nil.
    func createSession(cwd: String) async -> String? {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestCreate, "cwd": cwd],
                                        timeout: 20) else { return nil }
        if let data = reply[WatchSnapshot.messageKey] as? Data, let snap = WatchSnapshot.decode(data) {
            apply(snap, data: data)
            linkProblem = nil
        }
        guard let id = reply["id"] as? String, session(id) != nil else { return nil }
        return id
    }

    // MARK: - Turns from history (docs/plan-watch-app.md → Relay → Turns from history)

    /// Your past prompts, newest first; nil when the request failed.
    func prompts(_ id: String) async -> [HistoryTurn.PromptRow]? {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestPrompts, "id": id], timeout: 20),
              let data = reply["prompts"] as? Data else { return nil }
        return LiveTurn.decodePrompts(data)
    }

    enum TurnLoad: Equatable { case turn(HistoryTurn), none, failed }

    /// One whole turn (`latest` = the newest).
    func historyTurn(_ id: String, turn: String = "latest") async -> TurnLoad {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestTurn, "id": id, "turn": turn],
                                        timeout: 20) else { return .failed }
        if let data = reply["turn"] as? Data { return LiveTurn.decodeTurn(data).map(TurnLoad.turn) ?? .failed }
        return reply["error"] == nil ? .none : .failed
    }

    /// What each tool call ran and its output; nil when the request failed.
    func tools(_ id: String, ids: [String]) async -> [HistoryTurn.ToolDetail]? {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestTools, "id": id, "ids": ids],
                                        timeout: 20),
              let data = reply["tools"] as? Data else { return nil }
        return LiveTurn.decodeTools(data)
    }

    // MARK: - Images (docs/plan-watch-app.md → Images)

    /// The last 30 images loaded, by server path (not observed: views hold what they show).
    @ObservationIgnored private var imageCache: [String: UIImage] = [:]
    @ObservationIgnored private var imageOrder: [String] = []

    func cachedImage(_ path: String) -> UIImage? { imageCache[path] }

    /// The image scaled for the watch by the iPhone; nil when the request failed.
    func image(_ path: String) async -> UIImage? {
        if let cached = imageCache[path] { return cached }
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestImage, "path": path], timeout: 20),
              let data = reply["image"] as? Data, let image = UIImage(data: data) else { return nil }
        imageCache[path] = image
        imageOrder.removeAll { $0 == path }
        imageOrder.append(path)
        while imageOrder.count > 30 { imageCache[imageOrder.removeFirst()] = nil }
        return image
    }

    // MARK: - Live view

    /// Ask the iPhone for the live turn (and renew the push subscription).
    func requestLive(_ id: String) async {
        guard let reply = await request([WatchSnapshot.requestKey: WatchSnapshot.requestLive, "id": id], timeout: 8),
              let data = reply["live"] as? Data, let turn = LiveTurn.decode(data) else { return }
        let ended = live[id]?.active == true && !turn.active
        if live[id] != turn { live[id] = turn; liveRevision[id, default: 0] += 1 }
        liveHeard[id] = Date()
        if ended { refresh() }
    }

    /// While a session's screen is open: ask on open and every 3 s; apply pushed frames as they
    /// come; if pushes stop for 1.5 s while the turn is active, ask every second instead.
    func followLive(_ id: String) async {
        await requestLive(id)
        var lastAsked = Date()
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            let now = Date()
            let quiet = now.timeIntervalSince(liveHeard[id] ?? .distantPast)
            let sinceAsk = now.timeIntervalSince(lastAsked)
            let active = live[id]?.active ?? false
            if sinceAsk >= 3 || (active && quiet >= 1.5 && sinceAsk >= 1) {
                lastAsked = now
                await requestLive(id)
            }
        }
    }

    fileprivate func received(frame data: Data) {
        guard let frame = LiveTurn.decodeFrame(data) else { return }
        guard var turn = live[frame.id] else { return }       // not watching this session
        let wasActive = turn.active
        if turn.apply(frame) {
            live[frame.id] = turn
            liveRevision[frame.id, default: 0] += 1
            liveHeard[frame.id] = Date()
            if wasActive && !turn.active { refresh() }            // turn ended: get the new state
        } else {
            liveLog.info("frame gap: turn \(frame.turn) vs \(turn.turn); re-syncing")
            Task { await requestLive(frame.id) }                 // gap: re-sync
        }
    }

    fileprivate func activationDone() {
        activated = true
        if let data = WCSession.default.receivedApplicationContext[WatchSnapshot.messageKey] as? Data,
           let snap = WatchSnapshot.decode(data) {
            apply(snap, data: data)
        }
        refresh()
    }

    fileprivate func received(context data: Data) {
        if let snap = WatchSnapshot.decode(data) { apply(snap, data: data) }
    }
}

/// Resumes a continuation at most once (reply, error and timeout race).
private final class Once: @unchecked Sendable {
    private var continuation: CheckedContinuation<[String: Any]?, Never>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<[String: Any]?, Never>) { continuation = c }
    func resume(_ value: [String: Any]?) {
        let c: CheckedContinuation<[String: Any]?, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: value)
    }
}

extension WatchStore: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in self.activationDone() }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        guard let data = context[WatchSnapshot.messageKey] as? Data else { return }
        Task { @MainActor in self.received(context: data) }
    }

    // Pushed live frames from the iPhone (no reply expected).
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message[WatchSnapshot.requestKey] as? String == WatchSnapshot.pushLiveFrame,
              let data = message["frame"] as? Data else { return }
        Task { @MainActor in self.received(frame: data) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in if session.isReachable { self.refresh() } }
    }

    #if os(iOS)
    // Only reached when /deploy-ios's simulator build compiles this target with the iPhone SDK.
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) {}
    #endif
}

extension WatchStore: UNUserNotificationCenterDelegate {
    // Tapping a MClaude notification opens that session (docs/plan-watch-app.md → Notifications);
    // a button goes to the iPhone app (docs/spec-notifications.md → What a button does).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let id = content.userInfo["sessionId"] as? String
        let button = response.actionIdentifier
        guard button != UNNotificationDefaultActionIdentifier, button != UNNotificationDismissActionIdentifier else {
            Task { @MainActor in
                if let id, !id.isEmpty { self.openRequest = id }
                self.refresh()
            }
            completionHandler()
            return
        }
        guard let id, !id.isEmpty else { completionHandler(); return }
        let title = content.title
        let requestId = content.userInfo["requestId"] as? String
        let question = content.userInfo["question"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            await self.notificationAction(button, session: id, title: title, requestId: requestId,
                                          question: question, text: text)
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.content.userInfo["sessionId"] as? String
        Task { @MainActor in
            self.refresh()
            if let id, !id.isEmpty, id == self.visibleSessionId {
                self.markRead(id)          // you're looking at it: no banner, and it's read
                completionHandler([])
            } else {
                completionHandler([.banner, .sound, .list])
            }
        }
    }
}
