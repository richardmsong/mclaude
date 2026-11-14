import SwiftUI
#if os(watchOS)
import WatchKit
#endif

/// docs/plan-watch-app.md → Turn view. Opens straight into one turn: the one streaming, or the
/// last completed one, prompt first. A new prompt clears it to that prompt.
struct SessionDetailView: View {
    let sessionId: String
    @Environment(WatchStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    /// Per question: ticked option indexes, and the Other text (Other counts when non-blank).
    @State private var picks: [Int: Set<Int>] = [:]
    @State private var otherText: [Int: String] = [:]
    /// Single-select questions whose Other is the chosen answer.
    @State private var otherChosen: Set<Int> = []
    @State private var sending: String?
    @State private var failed = false
    /// A message that failed to send, offered again as a suggestion by Compose.
    @State private var retryText: String?
    /// The newest turn, loaded whole from history when Claude isn't working.
    @State private var latestTurn: HistoryTurn?
    /// A prompt you just sent while Claude was idle: shown until its turn arrives.
    @State private var pendingPrompt: String?
    @State private var pendingAfterTurn = 0
    /// Keep the newest line in view (scrolling up pauses it, watchOS 11+).
    @State private var following = true
    /// The screen has been put on the latest message (or you scrolled first): no more automatic moves.
    @State private var landed = false
    /// The screen followed a live turn that hasn't been replaced by its whole version yet.
    @State private var followedLive = false
    /// The Talk screen's recording, while it's open.
    @State private var talk: TalkModel?

    private var session: WatchSession? { store.session(sessionId) }

    var body: some View {
        Group {
            if let session {
                screen(session)
                    .navigationTitle(session.name)
            } else {
                Color.clear
            }
        }
        // Subscribed to the live turn the whole time the screen is open.
        .task { await store.followLive(sessionId) }
        .onAppear { store.markRead(sessionId); store.visibleSessionId = sessionId }
        .onDisappear { if store.visibleSessionId == sessionId { store.visibleSessionId = nil } }
        .onChange(of: session?.since) { _, _ in if session != nil { store.markRead(sessionId) } }
        .onChange(of: session == nil) { _, gone in if gone { dismiss() } }
        // A new pending request starts with fresh selections; a new turn starts collapsed.
        .onChange(of: session?.questions ?? []) { _, _ in picks = [:]; otherText = [:]; otherChosen = [] }
        // A new turn starts collapsed and is followed, even if you'd scrolled up in the last one.
        // A new turn: the screen clears to it and follows it.
        .onChange(of: store.live[sessionId]?.turn) { _, newTurn in
            following = true
            if let newTurn, newTurn > pendingAfterTurn { pendingPrompt = nil }
        }
        // When Claude isn't working, show the newest turn whole, from history.
        .task(id: historyKey) { await loadLatestTurn() }
    }

    // MARK: - The screen

    private func screen(_ s: WatchSession) -> some View {
        let turn = shownTurn
        let queued = s.queue ?? []
        let working = s.state == .working || store.live[sessionId]?.active == true
        let questionPending = !s.pendingQuestions.isEmpty
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    TimelineView(.periodic(from: .now, by: 5)) { context in header(s, now: context.date) }.id("top")
                    if turn != nil || pendingPrompt != nil {
                        TurnView(sessionId: sessionId, turn: turn, pendingPrompt: turn == nil ? pendingPrompt : nil)
                    } else if let text = s.lastText {
                        // Nothing loaded yet: Claude's last message.
                        WatchMarkdown(blocks: WatchMarkdown.parse(text)).id("last")
                    }
                    queue(queued)
                    pending(s)
                    if !working, s.state != .waiting, s.recap?.nextBy == "claude" {
                        actionButton("Continue", action: "continue", primary: false)
                    }
                    if failed {
                        Text("Couldn't send. Try again.").font(.caption2).foregroundStyle(WatchTheme.danger)
                    }
                    // Room for the bottom toolbar, so the newest line sits above the buttons.
                    Color.clear.frame(height: 52).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(FollowTracker(following: $following, onInteract: { landed = true }))
            // Opens on the latest message (its start at the top); follows the newest line while Claude writes.
            .onAppear {
                following = working
                DispatchQueue.main.async { land(proxy, turn: turn, working: working) }
            }
            // Until it has landed (or you scroll), each thing that loads moves it to the latest message again.
            .onChange(of: landingKey(turn)) { _, _ in
                guard !landed else { return }
                DispatchQueue.main.async { land(proxy, turn: shownTurn, working: working) }
            }
            // A new turn (not the first live reply after opening) starts at its prompt.
            .onChange(of: store.live[sessionId]?.turn) { old, new in
                if old != nil, new != old { landed = true; proxy.scrollTo("top", anchor: .top) }
            }
            .onChange(of: pendingPrompt) { _, p in if p != nil { proxy.scrollTo("top", anchor: .top) } }
            // Follow the newest line only while Claude writes; a finished turn stays where you are.
            .onChange(of: store.liveRevision[sessionId] ?? 0) { _, _ in
                if following, working {
                    followedLive = true
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            // The finished turn replaces the streamed one: keep its newest line in view if you were following.
            .onChange(of: latestTurn?.id) { _, _ in
                guard followedLive else { return }
                followedLive = false
                if following { DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
            }
        }
        .toolbar {
            // Past turns: a small button beside the title, so the conversation starts at the top.
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: WatchRoute.history(s.id)) {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.white)
                }
                .accessibilityLabel("History")
            }
            ToolbarItemGroup(placement: .bottomBar) {
                if working {
                    // One button: Stop, or Send now when something is queued (stopping delivers the queue anyway).
                    Button { send(queued.isEmpty ? "stop" : "sendNow", extra: [:], spinner: "stop") } label: {
                        if sending == "stop" { ProgressView() }
                        else { Image(systemName: queued.isEmpty ? "stop.fill" : "paperplane.fill").foregroundStyle(.white) }
                    }
                    .tint(queued.isEmpty ? WatchTheme.danger : WatchTheme.clay)
                    .accessibilityLabel(queued.isEmpty ? "Stop" : "Send now")
                    .disabled(sending != nil)
                }
                if !questionPending {
                    Button(action: compose) {
                        if sending == "compose" { ProgressView() } else { Image(systemName: "keyboard").foregroundStyle(.white) }
                    }
                    .tint(.gray)
                    .accessibilityLabel("Compose")
                    .disabled(sending != nil)
                    Button { talk = TalkModel(sessionId: sessionId, store: store) } label: {
                        Image(systemName: "mic.fill").foregroundStyle(.white)
                    }
                    .tint(WatchTheme.clay)
                    .accessibilityLabel("Talk")
                    .disabled(sending != nil)
                }
            }
        }
        .fullScreenCover(isPresented: Binding(get: { talk != nil }, set: { if !$0 { talk = nil } })) {
            if let talk {
                NavigationStack {
                    TalkView(model: talk, onSent: talkSent, onFailed: { text in
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { retryText = t }
                    })
                }
            }
        }
    }

    /// A talk was sent: like Compose, a prompt that went straight to Claude clears the screen to
    /// it; a queued one shows in the queue (from the reply's snapshot).
    private func talkSent(_ text: String, _ status: String) {
        retryText = nil
        guard status == "sent" else { return }
        pendingAfterTurn = store.live[sessionId]?.turn ?? 0
        pendingPrompt = text
        latestTurn = nil
    }

    // MARK: - Header

    /// One small status line: dot, state · age.
    private func header(_ s: WatchSession, now: Date) -> some View {
        HStack(spacing: 5) {
            if let dot = s.dot(readLocally: true) { StatusDot(dot: dot) }
            Text("\(s.state == .waiting ? "Needs you" : s.state.label) · \(s.stateAge(now: now))")
                .font(.caption2)
                .foregroundStyle(WatchTheme.textMuted)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(WatchTheme.textMuted)
    }

    // MARK: - Which turn

    /// The live turn while Claude works; otherwise the newest turn from history (or the live
    /// turn's blocks until it loads). Nil while a just-sent prompt waits for its turn.
    private var shownTurn: LiveTurn? {
        let live = store.live[sessionId]
        if let live, live.active, live.turn > pendingAfterTurn || pendingPrompt == nil { return live }
        if pendingPrompt != nil { return nil }
        if let latestTurn { return latestTurn.asLiveTurn }
        if let live, live.turn > 0 { return live }
        return nil
    }

    /// Put the screen on the latest message: the newest line while Claude writes, otherwise the
    /// start of Claude's last message (clamped to the bottom when it's short). It has landed once
    /// the turn shown is the whole one from history, or a live one being followed.
    private func land(_ proxy: ScrollViewProxy, turn: LiveTurn?, working: Bool) {
        guard !landed else { return }
        if working {
            proxy.scrollTo("end", anchor: .bottom)
        } else if let id = turn?.latestItemId {
            proxy.scrollTo(id, anchor: .top)
        } else if session?.lastText != nil, turn == nil, pendingPrompt == nil {
            proxy.scrollTo("last", anchor: .top)
        }
        if working || latestTurn != nil { landed = true }
    }

    /// Changes whenever what the screen would land on changes.
    private func landingKey(_ turn: LiveTurn?) -> String {
        "\(latestTurn?.id ?? "-")|\(turn?.turn ?? -1)|\(turn?.latestItemId ?? -1)|\(turn?.active ?? false)"
    }

    /// Reload the whole newest turn whenever a turn ends or a new one is known.
    private var historyKey: String {
        let live = store.live[sessionId]
        return "\(live?.turn ?? -1)-\(live?.active ?? false)"
    }

    /// Retries every 3 s while the iPhone can't be reached (the task is cancelled when the key changes).
    private func loadLatestTurn() async {
        while !Task.isCancelled, store.live[sessionId]?.active != true {
            switch await store.historyTurn(sessionId) {
            case .turn(let t): latestTurn = t; return
            case .none: return
            case .failed: try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    @ViewBuilder private func queue(_ queued: [WatchSession.Queued]) -> some View {
        if !queued.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                label("Queued")
                ForEach(queued) { q in
                    Text(WatchMarkdown.inline(q.text))
                        .font(.footnote)
                        .foregroundStyle(WatchTheme.textSecondary)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .stroke(WatchTheme.textMuted, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                }
                Text("Claude reads these at its next step")
                    .font(.caption2)
                    .foregroundStyle(WatchTheme.textMuted)
            }
        }
    }

    // MARK: - Waiting on you

    @ViewBuilder private func pending(_ s: WatchSession) -> some View {
        let kind = s.pendingKind
        let questions = s.pendingQuestions
        if !questions.isEmpty {
            ForEach(Array(questions.enumerated()), id: \.offset) { i, q in questionCard(i, q) }
            actionButton("Send", action: "answer", primary: true, enabled: allAnswered(questions)) {
                ["answers": answers(questions)]
            }
        } else if kind == "plan" || kind == "tool" {
            Text(WatchMarkdown.inline(s.question ?? (kind == "plan" ? "Approve the plan?" : "Allow this tool?")))
                .font(.footnote)
                .foregroundStyle(WatchTheme.textPrimary)
            actionButton("Approve", action: "approve", primary: true)
            actionButton("Deny", action: "deny", primary: false)
        }
    }

    private func actionButton(_ title: String, action: String, primary: Bool, enabled: Bool = true,
                              extra: @escaping () -> [String: Any] = { [:] }) -> some View {
        Button {
            send(action, extra: extra())
        } label: {
            HStack {
                Spacer()
                if sending == action { ProgressView().frame(width: 16, height: 16) } else { Text(title) }
                Spacer()
            }
        }
        .tint(primary ? WatchTheme.clay : nil)
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .disabled(!enabled || sending != nil)
    }

    /// Compose: the watch's system text input (dictation, keyboard or Scribble), sent as a reply
    /// when you tap Done. A message that failed to send is offered as a suggestion.
    private func compose() {
        let suggestions = retryText.map { [$0] } ?? []
        let opened = Date()
        let shown = Dictation.present(suggestions: suggestions) { text, pieces in
            let message = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { return }
            // What watchOS returned rides along for the iPhone's telemetry (docs/plan-observability.md → Voice input).
            let info = Bundle.main.infoDictionary ?? [:]
            #if os(watchOS)
            let watchOS = WKInterfaceDevice.current().systemVersion
            #else
            let watchOS = "?"
            #endif
            let input: [String: Any] = [
                "pieces": pieces,
                "openMs": Int(Date().timeIntervalSince(opened) * 1000),
                "watchBuild": info["CFBundleVersion"] as? String ?? "?",
                "watchOS": watchOS,
            ]
            send("reply", extra: ["text": message, "input": input], spinner: "compose",
                 onSuccess: { retryText = nil }, onFailure: { retryText = message })
        }
        if !shown { haptic(success: false) }
    }

    private func send(_ action: String, extra: [String: Any], spinner: String? = nil,
                      onSuccess: @escaping () -> Void = {}, onFailure: @escaping () -> Void = {}) {
        // A prompt sent while Claude isn't working clears the screen to it at once.
        let idle = session?.state != .working && store.live[sessionId]?.active != true
        if action == "reply", idle, let text = extra["text"] as? String {
            pendingAfterTurn = store.live[sessionId]?.turn ?? 0
            pendingPrompt = text
            latestTurn = nil
        }
        sending = spinner ?? action
        failed = false
        Task {
            let ok = await store.perform(action, on: sessionId, extra: extra)
            sending = nil
            haptic(success: ok)
            if ok { onSuccess() } else { failed = true; pendingPrompt = nil; onFailure() }
        }
    }

    private func haptic(success: Bool) {
        #if os(watchOS)
        WKInterfaceDevice.current().play(success ? .success : .failure)
        #endif
    }

    // MARK: - Questions

    private func questionCard(_ i: Int, _ q: PromptQuestion) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(WatchMarkdown.inline(q.question))
                .font(.footnote)
                .foregroundStyle(WatchTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(q.options.enumerated()), id: \.offset) { j, label in
                Button { toggle(i, j, multi: q.multiSelect) } label: {
                    optionRow(label, on: isPicked(i, j, q), multi: q.multiSelect)
                }
                .buttonStyle(.plain)
                .disabled(sending != nil)
            }
            otherRow(i, q)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WatchTheme.raised, in: RoundedRectangle(cornerRadius: 12))
    }

    private func optionRow(_ label: String, on: Bool, multi: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: multi ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                .foregroundStyle(on ? WatchTheme.clay : WatchTheme.textMuted)
            Text(WatchMarkdown.inline(label))
                .font(.footnote)
                .foregroundStyle(WatchTheme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    /// "Other…": a text field (dictation, Scribble or keyboard) that selects Other with its text.
    private func otherRow(_ i: Int, _ q: PromptQuestion) -> some View {
        let text = Binding(get: { otherText[i] ?? "" }, set: { otherText[i] = $0 })
        return HStack(spacing: 6) {
            let on = otherCounts(i, q)
            Image(systemName: q.multiSelect ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                .foregroundStyle(on ? WatchTheme.clay : WatchTheme.textMuted)
            TextField("Other…", text: text)
                .font(.footnote)
                .disabled(sending != nil)
                .onSubmit {
                    let blank = (otherText[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    guard !q.multiSelect else { return }
                    if blank { otherChosen.remove(i) } else { otherChosen.insert(i); picks[i] = [] }
                }
        }
    }

    private func toggle(_ i: Int, _ j: Int, multi: Bool) {
        if multi {
            var set = picks[i] ?? []
            if set.contains(j) { set.remove(j) } else { set.insert(j) }
            picks[i] = set
        } else {
            picks[i] = [j]
            otherChosen.remove(i)
        }
    }

    private func isPicked(_ i: Int, _ j: Int, _ q: PromptQuestion) -> Bool {
        if !q.multiSelect, otherChosen.contains(i) { return false }
        return picks[i]?.contains(j) == true
    }

    private func trimmedOther(_ i: Int) -> String {
        (otherText[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func otherCounts(_ i: Int, _ q: PromptQuestion) -> Bool {
        guard !trimmedOther(i).isEmpty else { return false }
        return q.multiSelect || otherChosen.contains(i)
    }

    private func allAnswered(_ qs: [PromptQuestion]) -> Bool {
        qs.indices.allSatisfy { !answer($0, qs[$0]).isEmpty }
    }

    /// Single-select: the label or the Other text. Multi-select: ticked labels in option order,
    /// Other text last, joined with ", ".
    private func answer(_ i: Int, _ q: PromptQuestion) -> String {
        if !q.multiSelect {
            if otherCounts(i, q) { return trimmedOther(i) }
            guard let j = picks[i]?.first, q.options.indices.contains(j) else { return "" }
            return q.options[j]
        }
        var parts = q.options.indices.filter { picks[i]?.contains($0) == true }.map { q.options[$0] }
        if otherCounts(i, q) { parts.append(trimmedOther(i)) }
        return parts.joined(separator: ", ")
    }

    private func answers(_ qs: [PromptQuestion]) -> [String: String] {
        var out: [String: String] = [:]
        for (i, q) in qs.enumerated() { out[q.question] = answer(i, q) }
        return out
    }
}

/// Following the live feed: on watchOS 11+, your own scrolling (a drag or the Digital Crown)
/// pauses following, and coming to rest at the bottom resumes it. The app's own scrolling to the
/// newest line doesn't count. watchOS 10 always follows.
private struct FollowTracker: ViewModifier {
    @Binding var following: Bool
    /// Called when you scroll it yourself.
    var onInteract: () -> Void = {}

    func body(content: Content) -> some View {
        if #available(watchOS 11.0, iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase, context in
                switch phase {
                case .interacting, .decelerating:
                    following = false
                    onInteract()
                case .idle:
                    let g = context.geometry
                    if g.contentSize.height - (g.contentOffset.y + g.containerSize.height) < 100 { following = true }
                default:
                    break
                }
            }
        } else {
            content
        }
    }
}
