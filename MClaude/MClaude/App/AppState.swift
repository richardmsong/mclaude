import SwiftUI
import BackgroundTasks
import AuthenticationServices

@Observable
final class AppState {
    static let backgroundTaskId = "com.rsong.mclaude.app.refresh"
    var serverHost: String {
        didSet { UserDefaults.standard.set(serverHost, forKey: "serverHost"); rebuildClient() }
    }
    var serverPort: Int {
        didSet { UserDefaults.standard.set(serverPort, forKey: "serverPort"); rebuildClient() }
    }
    var authToken: String {
        didSet { UserDefaults.standard.set(authToken, forKey: "authToken"); rebuildClient() }
    }

    // Push notifications: a tapped notification asks the shell to open this session;
    // visibleSessionId suppresses banners for the session already on screen.
    var openSessionRequest: String?
    /// A System map event was tapped: open the Ops session and scroll to the card that delivered
    /// this finding (docs/plan-observability.md → Map screen → Events strip). Cleared once handled.
    var findingFocus: FindingFocus?
    /// Open Settings on the Claude backend screen (drawer row, transcript card, push tap). The shell
    /// closes the drawer and any open sheet first, then clears it.
    var openBedrockKeyRequest = false

    // Claude backend and Bedrock key (docs/plan-bedrock-key.md → iOS app): the last known state,
    // shared by the drawer row, Settings and the Claude backend screen. Kept when a fetch fails.
    private(set) var bedrockKey: BedrockKeyStatus?
    /// `GET /bedrock/key` answered 403: not the laptop owner, so the row and warning are hidden.
    private(set) var bedrockKeyForbidden = false
    /// Why the last fetch failed (nil once one succeeds).
    private(set) var bedrockKeyError: String?
    var visibleSessionId: String? {
        // Server-side read state (docs/design-claude-uplift.md → Session order, read state and
        // background work): a session shown with the app in front is read.
        didSet {
            if let visibleSessionId, UIApplication.shared.applicationState == .active { markReadIfUnread(visibleSessionId) }
        }
    }
    /// Highest sessions-frame `seq` on the current connection; older frames are dropped.
    @ObservationIgnored private var highestSessionsSeq: Int?
    /// Last `mclaude.queue.frame` logged: open session + its queue/delivered ids.  // telemetry
    @ObservationIgnored private var lastQueueFrameKey = ""  // telemetry
    /// Read requests in flight, so a burst of session updates sends one.
    private var markingRead: Set<String> = []

    // Google SSO state
    var userName: String {
        didSet { UserDefaults.standard.set(userName, forKey: "userName") }
    }
    var userEmail: String {
        didSet { UserDefaults.standard.set(userEmail, forKey: "userEmail") }
    }
    var isSignedIn: Bool { !authToken.isEmpty }

    private(set) var client: APIClient
    private(set) var isConnected: Bool = false
    var lastDisconnectReason: String?
    private(set) var telemetry: TelemetryClient

    // WebSocket
    private(set) var wsClient: WSClient?
    var sessions: [ClaudeSession] = []
    var outputCache: [String: String] = [:]  // displayId -> output
    var loadedLines: [String: Int] = [:]  // displayId -> lines loaded so far
    var eventsCache: [String: [SessionEvent]] = [:]  // displayId -> structured events
    private var sessionIdMap: [String: String] = [:]  // displayId -> sessionId (tracks /clear)
    /// Saved transcripts (docs/design-claude-uplift.md → Saved transcripts).
    private(set) var transcriptStore: TranscriptStore
    /// Sessions already looked up on disk in this process (restore at most once).
    private var restoreTried: Set<String> = []
    /// Sessions showing a restored copy that no fresh load has joined yet.
    private var restoredFromDisk: Set<String> = []
    /// Sessions whose events changed since they were last saved.
    private var unsavedTranscripts: Set<String> = []

    // Skills autocomplete
    var skills: [SkillSuggestion] = []
    private var lastSkillsCwds: Set<String> = []
    private var lastSkillsFetch: Date = .distantPast

    init() {
        let host = UserDefaults.standard.string(forKey: "serverHost") ?? "100.90.85.91"
        var port = UserDefaults.standard.integer(forKey: "serverPort")
        if port == 8080 { port = 8377; UserDefaults.standard.set(port, forKey: "serverPort") }
        let resolvedPort = port > 0 ? port : 8377
        let token = UserDefaults.standard.string(forKey: "authToken") ?? ""

        self.serverHost = host
        self.serverPort = resolvedPort
        self.authToken = token
        self.userName = UserDefaults.standard.string(forKey: "userName") ?? ""
        self.userEmail = UserDefaults.standard.string(forKey: "userEmail") ?? ""
        let config = ServerConfig(host: host, port: resolvedPort, token: token.isEmpty ? nil : token)
        self.client = APIClient(config: config)
        self.telemetry = TelemetryClient(config: ServerConfig(host: host, port: resolvedPort))
        self.transcriptStore = TranscriptStore(host: host, port: resolvedPort)
        configureObservability()
    }

    /// OTLP telemetry to the collector on the Mac (docs/plan-observability.md).
    private func configureObservability() {
        let api = client
        Telemetry.shared.uploadScreenshot = { data in try? await api.uploadScreenshot(imageData: data) }
        Telemetry.shared.configure(serverHost: serverHost)
        let probeURL = ServerConfig(host: serverHost, port: serverPort).baseURL
        Task { @MainActor [weak self] in
            AppVitals.shared.start(connected: { [weak self] in self?.isConnected ?? false })
            ServerProbe.shared.configure(baseURL: probeURL)
        }
    }

    // MARK: - Google SSO

    func signInWithGoogle() async throws {
        // Get Google auth URL from server
        let config = ServerConfig(host: serverHost, port: serverPort)
        let url = URL(string: "\(config.baseURL)/auth/google/login")!
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let authURLString = json["url"],
              let authURL = URL(string: authURLString) else {
            throw URLError(.badServerResponse)
        }

        // Open Google sign-in in browser sheet
        let callbackURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(
                url: authURL,
                callbackURLScheme: "mclaude"
            ) { url, error in
                if let error { continuation.resume(throwing: error); return }
                guard let url else { continuation.resume(throwing: URLError(.badURL)); return }
                continuation.resume(returning: url)
            }
            session.prefersEphemeralWebBrowserSession = false
            session.presentationContextProvider = GoogleSignInPresenter.shared
            session.start()
        }

        // Parse the callback URL: mclaude://auth?token=XXX&name=YYY&email=ZZZ
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        let items = components.queryItems ?? []
        let token = items.first { $0.name == "token" }?.value ?? ""
        let name = items.first { $0.name == "name" }?.value ?? ""
        let email = items.first { $0.name == "email" }?.value ?? ""

        guard !token.isEmpty else { throw URLError(.userAuthenticationRequired) }

        await MainActor.run {
            self.authToken = token
            self.userName = name
            self.userEmail = email
        }
    }

    func signOut() {
        TranscriptStore.removeAll()
        authToken = ""
        userName = ""
        userEmail = ""
        bedrockKey = nil
        bedrockKeyForbidden = false
    }

    // MARK: - Bedrock key (docs/plan-bedrock-key.md → iOS app)

    /// Fetch the backend and key state: when the app becomes active, the drawer opens, Settings or
    /// the Claude backend screen appears. A failure keeps the last known state.
    @MainActor func refreshBedrockKey() async {
        guard isSignedIn else { return }
        do {
            bedrockKey = try await client.fetchBedrockKey()
            bedrockKeyForbidden = false
            bedrockKeyError = nil
        } catch {
            if McpText.isCancellation(error) { return }
            if McpText.status(of: error) == 403 {
                bedrockKeyForbidden = true
                bedrockKey = nil
            }
            bedrockKeyError = McpText.message(for: error)
        }
    }

    /// A key was installed or the backend switched: the `PUT`'s state is the new current one.
    @MainActor func bedrockKeyInstalled(_ status: BedrockKeyStatus) {
        bedrockKey = status
        bedrockKeyForbidden = false
        bedrockKeyError = nil
    }

    /// `mclaude.queue.frame` for the open session, only when its queue or delivered ids change.  // telemetry
    @MainActor private func logQueueFrame(_ sessions: [ClaudeSession], seq: Int?, previous: Int?, stale: Bool) {  // telemetry
        guard let open = visibleSessionId, let session = sessions.first(where: { $0.id == open }) else { return }  // telemetry
        let queueIds = (session.queue ?? []).map(\.id).joined(separator: ",")  // telemetry
        let deliveredIds = (session.delivered ?? []).map(\.id).joined(separator: ",")  // telemetry
        let key = "\(open)|\(queueIds)|\(deliveredIds)"  // telemetry
        guard key != lastQueueFrameKey else { return }  // telemetry
        if !stale { lastQueueFrameKey = key }  // telemetry: a dropped frame changes nothing on screen
        var attrs: [String: Any] = ["mclaude.session_id": open, "queue_ids": queueIds, "delivered_ids": deliveredIds]  // telemetry
        if let seq { attrs["seq"] = seq }  // telemetry
        if let previous { attrs["previous_seq"] = previous }  // telemetry
        if stale { attrs["stale"] = true }  // telemetry
        Telemetry.shared.log("mclaude.queue.frame", attributes: attrs)  // telemetry
    }  // telemetry

    func connectWebSocket() {
        wsClient?.disconnect()
        let token = authToken.isEmpty ? nil : authToken
        let config = ServerConfig(host: serverHost, port: serverPort, token: token)

        let capturedClient = client
        let setSessions: @Sendable ([ClaudeSession], Int?) -> Void = { [weak self] sessions, seq in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Frames can arrive out of order: never apply a snapshot older than one already
                // applied on this connection (docs/plan-observability.md → Queue delivery).
                let previous = self.highestSessionsSeq
                let staleFrame = seq.map { $0 < (previous ?? 0) } ?? false
                if let seq, !staleFrame { self.highestSessionsSeq = seq }
                self.logQueueFrame(sessions, seq: seq, previous: previous, stale: staleFrame)   // telemetry
                if staleFrame { return }
                // Clear caches for sessions whose sessionId changed (e.g. /clear)
                for session in sessions {
                    if let oldSessionId = self.sessionIdMap[session.id], oldSessionId != session.sessionId {
                        self.eventsCache.removeValue(forKey: session.id)
                        self.transcriptStore.remove(session.id)
                        self.restoredFromDisk.remove(session.id)
                        self.outputCache.removeValue(forKey: session.id)
                        self.loadedLines.removeValue(forKey: session.id)
                    }
                    self.sessionIdMap[session.id] = session.sessionId
                }

                // Keep cached sessions during brief reconnects (don't replace with empty)
                if !sessions.isEmpty || self.sessions.isEmpty {
                    self.sessions = Self.sortedSessions(sessions)
                }
                AppDelegate.clearRead(sessions: sessions)   // docs/spec-notifications.md → Clearing notifications
                // The session on screen (app in front) turning unread or notified is read as it arrives.
                if let visible = self.visibleSessionId, UIApplication.shared.applicationState == .active {
                    self.markReadIfUnread(visible)
                }
                self.isConnected = true

                // Refresh skills when session cwds change or every 30s
                let cwds = Set(sessions.map(\.cwd))
                let stale = Date().timeIntervalSince(self.lastSkillsFetch) > 30
                if cwds != self.lastSkillsCwds || stale {
                    self.lastSkillsCwds = cwds
                    self.lastSkillsFetch = Date()
                    Task {
                        if let skills = try? await capturedClient.fetchSkills() {
                            await MainActor.run { self.skills = skills }
                        }
                    }
                }
            }
        }

        let setOutput: @Sendable (String, String) -> Void = { [weak self] id, content in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.outputCache[id] = content
                self?.loadedLines[id] = 80
            }
        }

        let setMoreOutput: @Sendable (String, String) -> Void = { [weak self] id, content in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.outputCache[id] = content
            }
        }

        let setEvent: @Sendable (String, SessionEvent) -> Void = { [weak self] id, event in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                var events = self.eventsCache[id] ?? []
                // Deduplicate by uuid
                if !events.contains(where: { $0.uuid == event.uuid }) {
                    // Insert in timestamp-sorted position. No cap: older pages loaded with
                    // loadOlderEvents must not be trimmed away by live events.
                    let insertIdx = events.lastIndex { $0.timestamp <= event.timestamp }.map { $0 + 1 } ?? 0
                    events.insert(event, at: insertIdx)
                    self.eventsCache[id] = events
                    self.unsavedTranscripts.insert(id)
                }
            }
        }

        let capturedTelemetry = telemetry
        let setConnection: @Sendable (Bool, String?) -> Void = { [weak self] connected, reason in
            guard let self else { return }
            Task { @MainActor [weak self] in
                let wasConnected = self?.isConnected ?? false
                self?.isConnected = connected
                if wasConnected != connected {   // telemetry: blank-screen evidence
                    TranscriptProbe.shared.note(.connection, ["connected": connected, "reason": reason ?? ""])
                }
                if connected {
                    self?.highestSessionsSeq = nil   // a new connection (maybe a restarted server) numbers afresh
                    self?.lastDisconnectReason = nil
                } else {
                    self?.lastDisconnectReason = reason
                    if wasConnected {
                        Task { await capturedTelemetry.report(error: "WebSocket disconnected", context: reason ?? "unknown") }
                    }
                }
            }
        }

        wsClient = WSClient(
            config: config,
            onSessions: setSessions,
            onOutput: setOutput,
            onFullOutput: setMoreOutput,
            onConnectionChange: setConnection,
            onEvent: setEvent
        )
        wsClient?.connect()
    }

    func loadEvents(sessionId: String) async {
        await restoreSavedTranscript(sessionId: sessionId)
        let loadStart = Date()   // telemetry: blank-screen evidence (docs/plan-observability.md)
        Task { @MainActor in
            TranscriptProbe.shared.note(.loads, ["event": "load_start", "session_id": sessionId, "at": loadStart])
        }
        let fetched = try? await client.fetchEvents(id: sessionId)
        let loadEnd = Date()
        let loadMs = Int(loadEnd.timeIntervalSince(loadStart) * 1000)
        Task { @MainActor in
            TranscriptProbe.shared.note(.loads, ["event": "load_end", "session_id": sessionId, "ms": loadMs, "at": loadEnd,
                                                 "ok": fetched != nil, "events": fetched?.count ?? -1])
        }
        // Always fetch latest events from server (merges with any WS events already cached)
        if let freshEvents = fetched {
            var merged = eventsCache[sessionId] ?? []
            if restoredFromDisk.remove(sessionId) != nil {
                // First fresh page over a restored copy (docs/design-claude-uplift.md → Saved transcripts)
                merged = TranscriptStore.merge(restored: merged, fresh: freshEvents)
            }
            var known = Set(merged.map(\.uuid))
            for event in freshEvents where known.insert(event.uuid).inserted {
                merged.append(event)
            }
            // Sort by timestamp (stable, so older pages keep their order). No cap; see setEvent.
            merged = merged.enumerated()
                .sorted { ($0.element.timestamp, $0.offset) < ($1.element.timestamp, $1.offset) }
                .map(\.element)
            eventsCache[sessionId] = merged
            // Loaded with nothing at all (a new chat): there's no older history to page, so the
            // top row shows nothing instead of a spinner (docs/design-claude-uplift.md → History).
            if merged.isEmpty { historyComplete.insert(sessionId) }
            saveTranscript(sessionId: sessionId)
        }
    }

    // MARK: - Saved transcripts (docs/design-claude-uplift.md → Saved transcripts)

    /// A session opening with nothing in memory shows its saved copy right away, before the
    /// events request goes out.
    private func restoreSavedTranscript(sessionId: String) async {
        let shouldTry = await MainActor.run { () -> Bool in
            guard (eventsCache[sessionId] ?? []).isEmpty else { return false }
            return restoreTried.insert(sessionId).inserted
        }
        guard shouldTry else { return }
        let store = transcriptStore
        let started = Date()
        let saved = await Task.detached(priority: .userInitiated) { store.load(sessionId) }.value
        await MainActor.run {
            guard let saved, !saved.events.isEmpty, (eventsCache[sessionId] ?? []).isEmpty else { return }
            if let current = sessions.first(where: { $0.id == sessionId })?.sessionId,
               let savedId = saved.claudeSessionId, savedId != current {
                store.remove(sessionId)   // /clear'ed while the app wasn't running
                return
            }
            eventsCache[sessionId] = saved.events
            restoredFromDisk.insert(sessionId)
            TranscriptProbe.shared.note(.loads, ["event": "disk_restore", "session_id": sessionId,
                                                 "events": saved.events.count,
                                                 "ms": Int(Date().timeIntervalSince(started) * 1000)])
        }
    }

    private func saveTranscript(sessionId: String) {
        unsavedTranscripts.remove(sessionId)
        guard let events = eventsCache[sessionId], !events.isEmpty else { return }
        let store = transcriptStore
        let claudeId = sessions.first { $0.id == sessionId }?.sessionId ?? sessionIdMap[sessionId]
        let newest = Array(events.suffix(TranscriptStore.keep))
        Task.detached(priority: .utility) { store.save(sessionId, claudeSessionId: claudeId, events: newest) }
    }

    /// App going to the background: save every session whose events changed, and prune old files.
    func saveTranscripts() {
        for id in unsavedTranscripts { saveTranscript(sessionId: id) }
        Task.detached(priority: .utility) { TranscriptStore.pruneOld() }
    }

    /// Rename a session (Info screen), then refresh it right away instead of waiting for the
    /// next WebSocket sessions update.
    func renameSession(id: String, name: String) async throws {
        try await client.renameSession(id: id, name: name)
        if let fresh = try? await client.fetchSession(id: id),
           let i = sessions.firstIndex(where: { $0.id == id }) {
            sessions[i] = fresh
        }
    }

    /// Switch auto mode / skipped permissions (Info screen), then refresh the session right away.
    func setSkipPermissions(id: String, skip: Bool) async throws {
        try await client.setSkipPermissions(id: id, skip: skip)
        if let fresh = try? await client.fetchSession(id: id),
           let i = sessions.firstIndex(where: { $0.id == id }) {
            sessions[i] = fresh
        }
    }

    // MARK: - End and resume (docs/design-claude-uplift.md → Drawer, Resume sheet)

    /// End a session. It leaves the list right away; the WebSocket update confirms it.
    /// Restored to the list if the server refuses.
    func endSession(id: String) async throws {
        let removed = sessions.first { $0.id == id }
        sessions.removeAll { $0.id == id }
        do {
            try await client.endSession(id: id)
            transcriptStore.remove(id)
        } catch {
            if let removed, !sessions.contains(where: { $0.id == id }) {
                sessions = Self.sortedSessions(sessions + [removed])
            }
            throw error
        }
    }

    /// Resume a transcript (by Claude session id) as a session and return its id. The session is
    /// fetched into the list right away so it can be selected before the next WebSocket update.
    func resumeTranscript(claudeSessionId: String) async throws -> String {
        let id = try await client.resumeTranscript(id: claudeSessionId)
        if !sessions.contains(where: { $0.id == id }), let fresh = try? await client.fetchSession(id: id),
           !sessions.contains(where: { $0.id == id }) {
            sessions = Self.sortedSessions(sessions + [fresh])
        }
        return id
    }

    // MARK: - Older history (docs/design-claude-uplift.md → History)

    /// Sessions whose history is fully loaded back to the first event.
    var historyComplete: Set<String> = []
    /// Sessions with an older-history request in flight.
    var historyLoading: Set<String> = []

    /// Prepend the next page of older events. Returns false if nothing was added (complete, error,
    /// or already loading).
    @discardableResult
    func loadOlderEvents(sessionId: String, limit: Int = 100) async -> Bool {
        guard !historyComplete.contains(sessionId), !historyLoading.contains(sessionId) else { return false }
        historyLoading.insert(sessionId)
        defer { historyLoading.remove(sessionId) }
        let pageStart = Date()   // telemetry: stall and blank evidence (docs/plan-observability.md)
        Task { @MainActor in
            TranscriptProbe.shared.note(.loads, ["event": "history_start", "session_id": sessionId, "limit": limit, "at": pageStart])
        }
        var added = 0
        defer {
            let end = Date(), n = added
            Task { @MainActor in
                TranscriptProbe.shared.note(.loads, ["event": "history_end", "session_id": sessionId, "added": n,
                                                     "ms": Int(end.timeIntervalSince(pageStart) * 1000), "at": end])
            }
        }

        let cached = eventsCache[sessionId] ?? []
        var cursor = cached.first
        var novel: [SessionEvent] = []
        // Pages can overlap the loaded window (live events have different uuids/times than the
        // transcript), so step past pages that were all duplicates.
        for _ in 0..<5 {
            guard let page = try? await client.fetchHistory(id: sessionId, before: cursor, limit: limit) else {
                return false
            }
            novel = Self.dropDuplicates(page.events, of: eventsCache[sessionId] ?? [])
            if !page.hasMore { historyComplete.insert(sessionId) }
            if !novel.isEmpty || !page.hasMore { break }
            guard let first = page.events.first, first.uuid != cursor?.uuid else { break }
            cursor = first
        }
        guard !novel.isEmpty else { return false }
        added = novel.count
        eventsCache[sessionId] = novel + (eventsCache[sessionId] ?? [])
        unsavedTranscripts.insert(sessionId)
        return true
    }

    // MARK: - Finding focus (docs/plan-observability.md → Map screen → Events strip)

    /// The Ops session: named "Ops", preferring one working in ~/work/mclaude-v1, then the
    /// oldest (the dispatcher's pick).
    var opsSessionId: String? {
        sessions.filter { $0.name == "Ops" }
            .min { a, b in
                let ah = a.cwd.hasSuffix("/work/mclaude-v1"), bh = b.cwd.hasSuffix("/work/mclaude-v1")
                return ah != bh ? ah : a.startedAt < b.startedAt
            }?.id
    }

    /// The uuid of the event holding finding `findingId`'s card in `sessionId`, loading older
    /// history page by page until it's found or the start is reached. Nil if it isn't there.
    func locateFinding(_ findingId: String, sessionId: String) async -> String? {
        // The first load: a fresh page (not just the saved copy), or give up waiting after ~6 s
        for _ in 0..<60 {
            if !(eventsCache[sessionId] ?? []).isEmpty, !restoredFromDisk.contains(sessionId) { break }
            if historyComplete.contains(sessionId) { break }
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return nil }
        }
        for _ in 0..<50 {
            if let uuid = Self.findingEventId(findingId, in: eventsCache[sessionId] ?? []) { return uuid }
            if historyComplete.contains(sessionId) || Task.isCancelled { return nil }
            if !(await loadOlderEvents(sessionId: sessionId, limit: 200)) {
                if historyComplete.contains(sessionId) { continue }   // one last look at the final page
                // In flight elsewhere or failed: wait briefly, then try once more
                try? await Task.sleep(for: .milliseconds(300))
                if !(await loadOlderEvents(sessionId: sessionId, limit: 200)), !historyComplete.contains(sessionId) {
                    return Self.findingEventId(findingId, in: eventsCache[sessionId] ?? [])
                }
            }
        }
        return Self.findingEventId(findingId, in: eventsCache[sessionId] ?? [])
    }

    /// The last top-level user event whose text carries a well-formed card for `findingId`.
    static func findingEventId(_ findingId: String, in events: [SessionEvent]) -> String? {
        events.last { e in
            guard e.type == .user, e.subagentInfo == nil, let text = e.text, FindingParser.containsFinding(text) else { return false }
            return FindingParser.parse(text).findings.contains { $0.id == findingId }
        }?.uuid
    }

    /// The whole conversation back to the start, for exports and Full Page (docs/design-claude-
    /// uplift.md → History). Older pages go into a copy of their own: the open transcript isn't
    /// changed. Loading hundreds of older events into it at once rebuilt the transcript on screen
    /// and froze the app for a second or more (Ops F-23).
    func fullHistory(sessionId: String) async -> [SessionEvent] {
        var all = eventsCache[sessionId] ?? []
        guard !historyComplete.contains(sessionId) else { return all }
        var cursor = all.first
        for _ in 0..<200 {
            var page = try? await client.fetchHistory(id: sessionId, before: cursor, limit: 500)
            if page == nil {   // failed: wait briefly, then try once more
                try? await Task.sleep(for: .milliseconds(300))
                page = try? await client.fetchHistory(id: sessionId, before: cursor, limit: 500)
            }
            guard let page else { break }
            all = Self.dropDuplicates(page.events, of: all) + all
            guard page.hasMore, let first = page.events.first, first.uuid != cursor?.uuid else { break }
            cursor = first
        }
        return all
    }

    /// History events not already loaded: same uuid, or the same user/assistant text within a
    /// minute (the live copy of an event can carry a different uuid and the server's receive time).
    static func dropDuplicates(_ page: [SessionEvent], of loaded: [SessionEvent]) -> [SessionEvent] {
        let uuids = Set(loaded.map(\.uuid))
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func date(_ s: String) -> Date? { iso.date(from: s) ?? ISO8601DateFormatter().date(from: s) }
        // Only the oldest loaded events can overlap a page of older history
        let edge = loaded.prefix(60).compactMap { e -> (SessionEventType, String, Date)? in
            guard e.type == .user || e.type == .text, let t = e.text, let d = date(e.timestamp) else { return nil }
            return (e.type, t.trimmingCharacters(in: .whitespacesAndNewlines), d)
        }
        return page.filter { e in
            if uuids.contains(e.uuid) { return false }
            guard e.type == .user || e.type == .text, let t = e.text, let d = date(e.timestamp) else { return true }
            let text = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return !edge.contains { $0.0 == e.type && $0.1 == text && abs($0.2.timeIntervalSince(d)) < 60 }
        }
    }

    func loadMoreOutput(sessionId: String) {
        let current = loadedLines[sessionId] ?? 80
        let next = current + 80
        loadedLines[sessionId] = next
        wsClient?.requestMoreOutput(id: sessionId, lines: next)
    }

    func disconnectWebSocket() {
        wsClient?.disconnect()
        wsClient = nil
    }

    private func rebuildClient() {
        let token = authToken.isEmpty ? nil : authToken
        let config = ServerConfig(host: serverHost, port: serverPort, token: token)
        client = APIClient(config: config)
        telemetry = TelemetryClient(config: ServerConfig(host: serverHost, port: serverPort))
        transcriptStore = TranscriptStore(host: serverHost, port: serverPort)
        configureObservability()
        connectWebSocket()
    }

    func checkConnection() async {
        isConnected = await client.healthCheck()
    }

    // MARK: - Background Refresh

    func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundTaskId, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            self.handleBackgroundRefresh(task: task)
        }
    }

    func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func handleBackgroundRefresh(task: BGAppRefreshTask) {
        scheduleBackgroundRefresh() // reschedule next refresh

        let fetchTask = Task {
            do {
                let freshSessions = try await client.fetchSessions()
                AppDelegate.clearRead(sessions: freshSessions)   // docs/spec-notifications.md → Clearing notifications
                await MainActor.run {
                    if !freshSessions.isEmpty {
                        self.sessions = Self.sortedSessions(freshSessions)
                    }
                }
                task.setTaskCompleted(success: true)
            } catch {
                task.setTaskCompleted(success: false)
            }
        }

        task.expirationHandler = { fetchTask.cancel() }
    }

    /// Tell the server `id` was seen, when it says the session is unread or notified, so its
    /// notification goes away too (docs/spec-notifications.md → Clearing notifications).
    func markReadIfUnread(_ id: String) {
        guard let session = sessions.first(where: { $0.id == id }), session.isUnread || session.isNotified else { return }
        markRead(id)
    }

    /// Tell the server `id` was seen (watch detail screens and actions always send it).
    func markRead(_ id: String) {
        guard !markingRead.contains(id) else { return }
        markingRead.insert(id)
        let client = client
        Task { @MainActor [weak self] in
            defer { self?.markingRead.remove(id) }
            try? await client.markRead(id: id)
        }
    }

    /// Oldest first (creation order), id as a stable tie-breaker.
    static func sortedSessions(_ sessions: [ClaudeSession]) -> [ClaudeSession] {
        sessions.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }
}

// MARK: - ASWebAuthenticationSession presenter

final class GoogleSignInPresenter: NSObject, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    static let shared = GoogleSignInPresenter()
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}

/// Where an events-strip tap on the System map lands: a finding's card in a session. `nonce`
/// makes a repeat tap on the same finding a new request.
struct FindingFocus: Equatable {
    let sessionId: String
    let findingId: String
    let nonce = UUID()
}
