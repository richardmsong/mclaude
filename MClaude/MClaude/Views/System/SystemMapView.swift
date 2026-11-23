import SwiftUI

// System map (docs/plan-observability.md → System map → Map screen): a vertical journey drawn like
// a subway line (phone → HK proxy → Mac: server, Claude → Bedrock), the events of the selected
// moment, and a 24 h scrubber. Live polls the map every 3 s and the timeline every 60 s, only while the
// screen is visible and the app is active.

// MARK: - State styling

extension ObsState {
    var color: Color {
        switch self {
        case .ok: Theme.success
        case .degraded: Theme.warning
        case .failing: Theme.danger
        case .nodata: Theme.textMuted
        }
    }

    var word: String {
        switch self {
        case .ok: "ok"
        case .degraded: "degraded"
        case .failing: "failing"
        case .nodata: "no data"
        }
    }
}

extension ObsNode {
    // Bedrock "idle" (no model request) arrives as state ok with value "idle", so no special case.
    var stateWord: String { state.word }
    var stateColor: Color { state.color }
}

enum ObsFormat {
    static func hm(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
    static func hms(_ d: Date) -> String { d.formatted(.dateTime.hour().minute().second()) }
}

// MARK: - Model

@MainActor @Observable
final class SystemMapModel {
    var host = ""
    var client: ObsAPIClient { ObsAPIClient(host: host) }

    private(set) var map: ObsMap?
    private(set) var timeline: ObsTimeline?
    /// The range the timeline was requested for (the last 24 h when it was fetched).
    private(set) var timelineRange: ClosedRange<Date>?
    private(set) var live = true
    /// The scrubbed moment; nil while Live.
    private(set) var selectedAt: Date?
    /// The latest map request failed (the last map, if any, stays on screen).
    private(set) var failed = false
    private(set) var lastUpdated: Date?

    /// Delivered Ops findings by trace ID: which finding sheets get a Show in Ops button.
    private(set) var findingByTrace: [String: String] = [:]

    private var scrubTask: Task<Void, Never>?
    private var scrubGeneration = 0
    /// Maps for scrubbed moments, by request second; cleared when Live comes back.
    private var scrubCache: [Int: ObsMap] = [:]

    static let pollInterval: Duration = .seconds(3)
    static let timelineInterval: TimeInterval = 60
    static let span: TimeInterval = 24 * 3600
    static let bins = 96

    /// Runs until cancelled (the view went away, the app left the foreground, or Live was turned off).
    func pollLive() async {
        var lastTimeline = Date.distantPast
        while !Task.isCancelled, live {
            await loadMap(at: nil)
            if timeline == nil || Date().timeIntervalSince(lastTimeline) >= Self.timelineInterval {
                if await loadTimeline() { lastTimeline = Date() }
                await loadFindings()
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    private func loadMap(at: Date?) async {
        do {
            let m = try await client.map(at: at)
            guard !Task.isCancelled else { return }
            // Drop answers for a moment that's no longer selected.
            if at == nil ? !live : (live || selectedAt != at) { return }
            map = m
            failed = false
            lastUpdated = Date()
            if at == nil { SystemStatus.shared.anyFailing = m.anyFailing }
        } catch {
            guard !Task.isCancelled else { return }
            if at == nil ? live : (!live && selectedAt == at) { failed = true }
        }
    }

    @discardableResult
    private func loadTimeline() async -> Bool {
        let to = Date(), from = to.addingTimeInterval(-Self.span)
        guard let t = try? await client.timeline(from: from, to: to, bins: Self.bins), !Task.isCancelled else { return false }
        timeline = t
        timelineRange = from...to
        return true
    }

    @discardableResult
    func loadFindings() async -> Bool {
        guard let list = try? await client.findings(), !Task.isCancelled else { return false }
        var byTrace: [String: String] = [:]
        for f in list.reversed() where f.delivered {   // oldest first, so the newest finding wins a shared trace
            for t in f.traceIds { byTrace[t] = f.id }
        }
        findingByTrace = byTrace
        return true
    }

    /// The delivered finding an event belongs to. Not linked yet: fetch the list once more.
    func resolveFinding(trace: String) async -> String? {
        if let id = findingByTrace[trace] { return id }
        await loadFindings()
        return findingByTrace[trace]
    }

    /// Scrubbing: Live off, and the map follows the finger. A cached moment shows at once; otherwise
    /// one fetch runs at a time, and when it lands it fetches whatever is selected by then, so the
    /// map keeps updating mid-drag and the moment under the finger when it stops is fetched last.
    func select(_ date: Date) {
        live = false
        selectedAt = date
        if let m = scrubCache[Self.scrubKey(date)] { show(m) }
        guard scrubTask == nil else { return }
        scrubGeneration += 1
        let gen = scrubGeneration
        scrubTask = Task { [weak self] in
            await self?.followScrub()
            if self?.scrubGeneration == gen { self?.scrubTask = nil }
        }
    }

    private func followScrub() async {
        while !Task.isCancelled, !live, let at = selectedAt {
            let key = Self.scrubKey(at)
            if scrubCache[key] == nil {
                do {
                    let m = try await client.map(at: at)
                    guard !Task.isCancelled, !live else { return }
                    if scrubCache.count >= 300 { scrubCache.removeAll() }
                    scrubCache[key] = m
                } catch {
                    guard !Task.isCancelled, !live else { return }
                    // Only a failure for the moment still selected counts; otherwise try the newer one.
                    if selectedAt.map(Self.scrubKey) == key { failed = true; return }
                    continue
                }
            }
            // Shown even if the finger has moved on: it's still newer than what's on screen.
            if let m = scrubCache[key] { show(m) }
            if selectedAt.map(Self.scrubKey) == key { return }
        }
    }

    private func show(_ m: ObsMap) {
        map = m
        failed = false
        lastUpdated = Date()
    }

    /// The request's `at`, in whole seconds (the client rounds up the same way).
    private static func scrubKey(_ d: Date) -> Int { Int(d.timeIntervalSince1970.rounded(.up)) }

    func goLive() {
        scrubTask?.cancel()
        scrubTask = nil
        scrubCache.removeAll()
        selectedAt = nil
        live = true
    }

    func retry() async {
        failed = false
        await loadMap(at: live ? nil : selectedAt)
        if timeline == nil { await loadTimeline() }
    }
}

// MARK: - Screen

struct SystemMapView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = SystemMapModel()
    @State private var detailNodeId: NodeRef?
    @State private var detailEdge: EdgeRef?
    @State private var finding: FindingRef?

    private struct NodeRef: Identifiable { let id: String }
    private struct EdgeRef: Identifiable { let from: String; let to: String; var id: String { from + ">" + to } }
    struct FindingRef: Identifiable { let id: String; let nodeLabel: String? }
    private struct PollKey: Equatable { let live: Bool; let active: Bool; let host: String }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.bgPage)
                .navigationTitle("System")
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Theme.bgPage, for: .navigationBar)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { dismiss() }
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ToolbarItem(placement: .topBarTrailing) { liveButton }
                }
        }
        .tint(Theme.clay)
        .task(id: PollKey(live: model.live, active: scenePhase == .active, host: appState.serverHost)) {
            model.host = appState.serverHost
            guard model.live, scenePhase == .active else { return }
            await model.pollLive()
        }
        .sheet(item: $detailNodeId) { ref in
            NodeDetailSheet(node: node(ref.id))
        }
        .sheet(item: $detailEdge) { ref in
            EdgeDetailSheet(edge: edge(ref.from, ref.to),
                            fromLabel: nodeLabel(ref.from) ?? ref.from, toLabel: nodeLabel(ref.to) ?? ref.to)
        }
        .sheet(item: $finding) { ref in
            FindingSheet(traceId: ref.id, nodeLabel: ref.nodeLabel, client: model.client,
                         opsTarget: { await opsTarget(trace: ref.id) },
                         onShowInOps: showInOps)
        }
    }

    private var liveButton: some View {
        Button { model.goLive() } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(model.live ? Theme.success : Theme.textMuted)
                    .frame(width: 7, height: 7)
                Text("Live")
                    .font(.claudeUISemibold)
                    .foregroundStyle(model.live ? Theme.textPrimary : Theme.clay)
            }
        }
        .disabled(model.live)
        .accessibilityLabel(model.live ? "Live" : "Return to live")
        .accessibilityValue(model.live ? "on" : "off")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let map = model.map {
            VStack(spacing: 0) {
                // The board and the events strip scroll together; the scrubber stays pinned.
                ScrollView {
                    VStack(spacing: 0) {
                        JourneyBoard(map: map,
                                     onNode: { detailNodeId = NodeRef(id: $0) },
                                     onEdge: { detailEdge = EdgeRef(from: $0.from, to: $0.to) })
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                        eventsStrip(map)
                    }
                    .padding(.bottom, 12)
                }
                TimelineScrubber(
                    timeline: model.timeline,
                    range: model.timelineRange,
                    selected: model.selectedAt,
                    onSelect: { model.select($0) }
                )
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .background(Theme.bgPage)
                .overlay(alignment: .top) { Rectangle().fill(Theme.border).frame(height: 0.5) }
            }
        } else if model.failed {
            VStack(spacing: 10) {
                Text("Can't reach observability (\(model.client.hostLabel))")
                    .font(.system(size: 20, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .multilineTextAlignment(.center)
                Button("Retry") { Task { await model.retry() } }
                    .font(.claudeUISemibold)
                    .foregroundStyle(Theme.clay)
            }
            .padding(.horizontal, 32)
        } else {
            ProgressView("Loading system map…")
                .tint(Theme.textMuted)
                .foregroundStyle(Theme.textMuted)
        }
    }

    private func node(_ id: String) -> ObsNode {
        model.map.flatMap { m in m.nodes.first { $0.id == id } } ?? JourneyBoard.placeholder(id)
    }

    private func edge(_ from: String, _ to: String) -> ObsEdge {
        model.map.flatMap { m in m.edges.first { $0.from == from && $0.to == to } }
            ?? JourneyBoard.placeholderEdge(from, to)
    }

    private func nodeLabel(_ id: String?) -> String? {
        guard let id else { return nil }
        return model.map?.nodes.first { $0.id == id }?.label ?? JourneyBoard.defaultLabels[id] ?? id
    }

    // MARK: Events strip

    /// Where the finding sheet's Show in Ops lands: the delivered finding holding `trace`, in the
    /// Ops session. Nil (no button) when it was held, there's no finding, or no Ops session.
    private func opsTarget(trace: String) async -> FindingFocus? {
        guard let findingId = await model.resolveFinding(trace: trace), let ops = appState.opsSessionId else { return nil }
        return FindingFocus(sessionId: ops, findingId: findingId)
    }

    /// docs/plan-observability.md → Map screen → Finding sheet → Show in Ops.
    private func showInOps(_ focus: FindingFocus) {
        finding = nil
        appState.findingFocus = focus
        dismiss()
    }

    private func eventsStrip(_ map: ObsMap) -> some View {
        let events = map.events.sorted { $0.t > $1.t }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Rectangle().fill(Theme.border).frame(width: 14, height: 1)
                Text("At \(ObsFormat.hm(Date(timeIntervalSince1970: map.at)))")
                    .font(.claudeCaptionSemibold)
                    .foregroundStyle(Theme.textSecondary)
                if model.failed, let last = model.lastUpdated {
                    Text("Last updated \(ObsFormat.hms(last))")
                        .font(.claudeCaption)
                        .foregroundStyle(Theme.warning)
                        .lineLimit(1)
                        .fixedSize()
                }
                Rectangle().fill(Theme.border).frame(height: 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 4)
            .accessibilityElement(children: .combine)

            if events.isEmpty {
                Text("No events at this moment")
                    .font(.claudeCaption)
                    .foregroundStyle(Theme.textMuted)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(events) { eventRow($0) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func eventRow(_ e: ObsEvent) -> some View {
        let label = nodeLabel(e.node)
        let title = e.title
        let marked = e.isRule || e.isFreeze
        let row = HStack(spacing: 8) {
            Text(marked ? "▲" : "•")
                .font(.claudeCaption)
                .foregroundStyle(e.isRule ? Theme.danger : e.isFreeze ? Theme.warning : Theme.textMuted)
                .frame(width: 12)
            Text([title, label].compactMap { $0 }.joined(separator: " · "))
                .font(marked ? .claudeCaptionSemibold : .claudeCaption)
                .foregroundStyle(marked ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(ObsFormat.hms(Date(timeIntervalSince1970: e.t)))
                .font(.claudeMono(11))
                .foregroundStyle(Theme.textMuted)
            if e.isRule, e.traceId != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(Theme.textMuted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .contentShape(Rectangle())

        if e.isRule, let trace = e.traceId {
            Button { finding = FindingRef(id: trace, nodeLabel: label) } label: { row }
                .buttonStyle(DrawerRowStyle(selected: false))
                .accessibilityLabel("Rule break \(title)\(label.map { " on \($0)" } ?? ""), \(ObsFormat.hms(Date(timeIntervalSince1970: e.t)))")
                .accessibilityHint("Opens the finding")
        } else if e.isFreeze {
            row.accessibilityElement(children: .ignore)
                .accessibilityLabel("Tunnel freeze, \(title)\(label.map { " on \($0)" } ?? ""), \(ObsFormat.hms(Date(timeIntervalSince1970: e.t)))")
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Board (the vertical journey)

/// Top to bottom in the order a message travels, drawn like a subway line
/// (docs/plan-observability.md → Map screen → Layout): a track down the left with a stop per hop,
/// each piece's card to the right of its stop, and each edge's label on the track between two
/// stops. Server and Claude (plus Obs, which has a card but no stop) sit in the Mac · Toronto panel.
/// The HK proxy stop is there only while the API returns a `proxy` node; then phone–server (kept
/// for older builds) isn't drawn.
private struct JourneyBoard: View {
    let map: ObsMap
    let onNode: (String) -> Void
    let onEdge: (ObsEdge) -> Void

    static let defaultLabels = ["phone": "Phone", "server": "Server", "claude": "Claude",
                                "bedrock": "Bedrock", "mac": "Mac", "obs": "Obs", "proxy": "HK proxy"]
    static let icons = ["phone": "iphone", "proxy": "globe.asia.australia", "mac": "desktopcomputer",
                        "server": "server.rack", "claude": "sparkle", "obs": "chart.xyaxis.line",
                        "bedrock": "cloud"]

    /// A node the API didn't return: drawn as "no data", never as healthy.
    static func placeholder(_ id: String) -> ObsNode {
        ObsNode(id: id, label: defaultLabels[id] ?? id, state: .nodata, value: nil, reason: "Not in the API response", details: nil)
    }

    static func placeholderEdge(_ from: String, _ to: String) -> ObsEdge {
        ObsEdge(from: from, to: to, state: .nodata, label: nil, reason: "Not in the API response", details: nil)
    }

    /// Leading space before the track, inside and outside the Mac panel, so the track is one line.
    static let inset: CGFloat = 8
    static let panelRadius: CGFloat = 16

    private var hasProxy: Bool { map.nodes.contains { $0.id == "proxy" } }

    private func node(_ id: String) -> ObsNode { map.nodes.first { $0.id == id } ?? Self.placeholder(id) }

    private func edge(_ a: String, _ b: String) -> ObsEdge {
        map.edges.first { $0.joins(a, b) } ?? Self.placeholderEdge(a, b)
    }

    var body: some View {
        let phoneOut = hasProxy ? edge("phone", "proxy") : edge("phone", "server")
        let toServer = hasProxy ? edge("proxy", "server") : phoneOut
        let serverClaude = edge("server", "claude")
        let claudeBedrock = edge("claude", "bedrock")

        VStack(alignment: .leading, spacing: 0) {
            stop(node("phone"), above: nil, below: phoneOut, ring: Theme.bgPage)
                .padding(.leading, Self.inset)
            if hasProxy {
                segment(phoneOut).padding(.leading, Self.inset)
                stop(node("proxy"), above: phoneOut, below: toServer, ring: Theme.bgPage)
                    .padding(.leading, Self.inset)
            }
            segment(toServer).padding(.leading, Self.inset)
            macPanel(toServer: toServer, serverClaude: serverClaude, claudeBedrock: claudeBedrock)
            segment(claudeBedrock).padding(.leading, Self.inset)
            stop(node("bedrock"), above: claudeBedrock, below: nil, ring: Theme.bgPage)
                .padding(.leading, Self.inset)
        }
    }

    /// Server, Claude and Obs run on the Mac; the panel's header is the Mac's own box.
    private func macPanel(toServer: ObsEdge, serverClaude: ObsEdge, claudeBedrock: ObsEdge) -> some View {
        let ring = Theme.bgSunken
        return VStack(alignment: .leading, spacing: 0) {
            MacHeader(node: node("mac")) { onNode("mac") }
                .padding(.vertical, 12)
                .trackRow(above: toServer, below: toServer)
            stop(node("server"), above: toServer, below: serverClaude, ring: ring)
            segment(serverClaude)
            stop(node("claude"), above: serverClaude, below: claudeBedrock, ring: ring)
            // Obs has a card but no stop: messages don't pass through it.
            card(node("obs"))
                .padding(.top, 10)
                .padding(.bottom, 12)
                .trackRow(above: claudeBedrock, below: claudeBedrock)
        }
        .padding(.horizontal, Self.inset)
        .background(Theme.bgSunken, in: RoundedRectangle(cornerRadius: Self.panelRadius, style: .continuous))
        .claudeHairline(radius: Self.panelRadius)
    }

    private func card(_ n: ObsNode) -> some View {
        NodeCard(node: n, title: Self.title(n), value: Self.value(n)) { onNode(n.id) }
    }

    private func stop(_ n: ObsNode, above: ObsEdge?, below: ObsEdge?, ring: Color) -> some View {
        card(n).trackRow(above: above, below: below, dot: n.stateColor, ring: ring)
    }

    private func segment(_ e: ObsEdge) -> some View {
        EdgeSegment(edge: e, from: nodeLabel(e.from), to: nodeLabel(e.to)) { onEdge(e) }
    }

    private func nodeLabel(_ id: String) -> String {
        map.nodes.first { $0.id == id }?.label ?? Self.defaultLabels[id] ?? id
    }

    /// The card's title, with the fixed place text from the spec.
    static func title(_ n: ObsNode) -> String {
        switch n.id {
        case "bedrock": "\(n.label) · AWS"
        case "mac": "\(n.label) · Toronto"
        default: n.label
        }
    }

    static func value(_ n: ObsNode) -> String? {
        let v = n.value?.isEmpty == false ? n.value : nil
        if n.id == "proxy" { return ["Hong Kong", v].compactMap { $0 }.joined(separator: " · ") }
        return v
    }
}

private extension View {
    /// Leaves room for the track on the left and draws it behind the row at the row's full height:
    /// `above` from the top to the middle, `below` from the middle to the bottom, and a stop dot in
    /// the middle when `dot` is set.
    func trackRow(above: ObsEdge?, below: ObsEdge?, dot: Color? = nil, ring: Color = Theme.bgPage) -> some View {
        padding(.leading, Track.width + Track.gap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .leading) {
                Track(above: above, below: below, dot: dot, ring: ring)
                    .frame(width: Track.width)
            }
    }
}

/// One row's piece of the track: coloured by the edge's state, dashed when it's `nodata`.
private struct Track: View {
    static let width: CGFloat = 18
    static let gap: CGFloat = 8
    let above: ObsEdge?
    let below: ObsEdge?
    let dot: Color?
    let ring: Color

    var body: some View {
        Canvas { ctx, size in
            let x = size.width / 2, mid = size.height / 2
            func line(_ e: ObsEdge, _ y0: CGFloat, _ y1: CGFloat) {
                guard y1 > y0 else { return }
                var p = Path()
                p.move(to: CGPoint(x: x, y: y0))
                p.addLine(to: CGPoint(x: x, y: y1))
                ctx.stroke(p, with: .color(e.state.color),
                           style: StrokeStyle(lineWidth: 3, lineCap: .butt, dash: e.state == .nodata ? [5, 4] : []))
            }
            // Half a point past each row edge, so neighbouring rows' pieces join without a seam.
            if let above { line(above, -0.5, mid) }
            if let below { line(below, mid, size.height + 0.5) }
            if let dot {
                let r: CGFloat = 6, ringW: CGFloat = 3
                ctx.fill(Path(ellipseIn: CGRect(x: x - r - ringW, y: mid - r - ringW,
                                                width: 2 * (r + ringW), height: 2 * (r + ringW))),
                         with: .color(ring))
                ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: mid - r, width: 2 * r, height: 2 * r)), with: .color(dot))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The state dot and word ("ok", "degraded", "failing", "no data"), always shown together.
private struct StateBadge: View {
    let state: ObsState

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(state.color).frame(width: 7, height: 7)
            Text(state.word)
                .font(.claudeCaptionSemibold)
                .foregroundStyle(state.color)
                .lineLimit(1)
        }
        .fixedSize()
    }
}

private struct NodeIcon: View {
    let node: ObsNode

    var body: some View {
        Image(systemName: JourneyBoard.icons[node.id] ?? "circle")
            .font(.system(size: 15, weight: .regular))
            .foregroundStyle(node.stateColor)
            .frame(width: 20)
    }
}

/// A piece's card: icon, label, state dot and word, and the value on a second line.
private struct NodeCard: View {
    let node: ObsNode
    let title: String
    let value: String?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    NodeIcon(node: node)
                    Text(title)
                        .font(.claudeUISemibold)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    StateBadge(state: node.state)
                }
                Text(value ?? "—")
                    .font(.claudeMono(12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.leading, 28)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .claudeCard()
            .overlay {
                // Healthy cards keep the hairline; anything else is outlined in its state colour.
                if node.state != .ok {
                    RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                        .strokeBorder(node.state.color.opacity(node.state == .nodata ? 0.6 : 1),
                                      style: StrokeStyle(lineWidth: 1.5, dash: node.state == .nodata ? [4, 3] : []))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(JourneyBoard.accessibilityText([title, node.stateWord, value, node.reason]))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows details")
    }
}

/// The Mac panel's header: the Mac's own box (CPU, free space).
private struct MacHeader: View {
    let node: ObsNode
    let onTap: () -> Void

    var body: some View {
        let title = JourneyBoard.title(node)
        let value = JourneyBoard.value(node)
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    NodeIcon(node: node)
                    Text(title)
                        .font(.claudeUISemibold)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    StateBadge(state: node.state)
                }
                Text(value ?? "—")
                    .font(.claudeMono(12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.leading, 28)
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(JourneyBoard.accessibilityText([title, node.stateWord, value, node.reason]))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows details")
    }
}

/// The track between two stops, with the edge's label beside it (and, when the edge isn't ok, its
/// state word and reason). The whole row is the tap target for the edge's sheet.
private struct EdgeSegment: View {
    let edge: ObsEdge
    let from: String
    let to: String
    let onTap: () -> Void

    var body: some View {
        let label = edge.label?.isEmpty == false ? edge.label : nil
        let reason = edge.state != .ok && edge.reason?.isEmpty == false ? edge.reason : nil
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let label {
                        Text(label)
                            .font(.claudeMono(12))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    // The word, unless the label already says it (the API labels a nodata edge "no data").
                    if edge.state != .ok || label == nil, label?.lowercased() != edge.state.word {
                        Text(edge.state.word)
                            .font(.claudeCaptionSemibold)
                            .foregroundStyle(edge.state.color)
                            .lineLimit(1)
                    }
                }
                if let reason {
                    Text(reason)
                        .font(.claudeFootnote)
                        .foregroundStyle(Theme.textMuted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.leading, 12)
            .padding(.vertical, 9)
            .frame(minHeight: 34)
            .trackRow(above: edge, below: edge)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(JourneyBoard.accessibilityText(["\(from) to \(to) link", edge.state.word, label, reason]))
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Shows details")
    }
}

extension JourneyBoard {
    /// "Phone, ok, Cellular · build 177": the non-empty parts, comma-separated.
    static func accessibilityText(_ parts: [String?]) -> String {
        var out: [String] = []
        for case let p? in parts where !p.isEmpty && !out.contains(where: { $0.lowercased() == p.lowercased() }) {
            out.append(p)
        }
        return out.joined(separator: ", ")
    }
}

// MARK: - Scrubber

/// The last 24 h in bins coloured by their worst state, with ▲ pins: red for rule breaks, amber for
/// tunnel freezes. Dragging selects a moment (snapping to a pin within 8 pt).
private struct TimelineScrubber: View {
    let timeline: ObsTimeline?
    let range: ClosedRange<Date>?
    let selected: Date?
    let onSelect: (Date) -> Void

    private let pinH: CGFloat = 10
    private let barH: CGFloat = 30

    private func height(_ s: ObsState) -> CGFloat {
        switch s {
        case .ok: 0.3
        case .degraded: 0.6
        case .failing: 1
        case .nodata: 0.12
        }
    }

    private func fraction(_ d: Date, _ r: ClosedRange<Date>) -> CGFloat {
        let span = r.upperBound.timeIntervalSince(r.lowerBound)
        guard span > 0 else { return 1 }
        return CGFloat(min(1, max(0, d.timeIntervalSince(r.lowerBound) / span)))
    }

    /// Round hours (every 6 h) inside the range, for the axis.
    private func ticks(_ r: ClosedRange<Date>) -> [Date] {
        let cal = Calendar.current
        guard var d = cal.nextDate(after: r.lowerBound, matching: DateComponents(minute: 0, second: 0),
                                   matchingPolicy: .nextTime) else { return [] }
        var out: [Date] = []
        while d <= r.upperBound {
            if cal.component(.hour, from: d) % 6 == 0 { out.append(d) }
            d = d.addingTimeInterval(3600)
        }
        return out
    }

    var body: some View {
        if let timeline, let range, !timeline.bins.isEmpty {
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        let n = timeline.bins.count
                        let bw = size.width / CGFloat(n)
                        for (i, bin) in timeline.bins.enumerated() {
                            let h = barH * height(bin.state)
                            let rect = CGRect(x: CGFloat(i) * bw + 0.5, y: pinH + barH - h,
                                              width: max(1, bw - 1), height: h)
                            ctx.fill(Path(rect), with: .color(bin.state.color.opacity(bin.state == .ok ? 0.7 : 1)))
                        }
                        for pin in timeline.pins {
                            let x = fraction(Date(timeIntervalSince1970: pin.t), range) * size.width
                            var tri = Path()
                            tri.move(to: CGPoint(x: x, y: 0))
                            tri.addLine(to: CGPoint(x: x + 4.5, y: pinH - 1))
                            tri.addLine(to: CGPoint(x: x - 4.5, y: pinH - 1))
                            tri.closeSubpath()
                            ctx.fill(tri, with: .color(pin.isFreeze ? Theme.warning : Theme.danger))
                        }
                        // Selected moment (or now, while Live).
                        let sx = selected.map { fraction($0, range) * size.width } ?? size.width - 1
                        ctx.fill(Path(CGRect(x: sx - 1, y: pinH - 2, width: 2, height: barH + 4)),
                                 with: .color(selected == nil ? Theme.textMuted : Theme.clay))
                    }
                    .frame(height: pinH + barH)

                    ForEach(ticks(range), id: \.self) { t in
                        Text(ObsFormat.hm(t))
                            .font(.claudeFootnote)
                            .foregroundStyle(Theme.textMuted)
                            .fixedSize()
                            .position(x: min(w - 18, max(18, fraction(t, range) * w)), y: pinH + barH + 10)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in onSelect(date(at: v.location.x, width: w, range: range)) }
                )
            }
            .frame(height: pinH + barH + 20)
            .accessibilityElement()
            .accessibilityLabel("Timeline, last 24 hours")
            .accessibilityValue(accessibilityValue(timeline, range))
            .accessibilityAdjustableAction { dir in
                let step = range.upperBound.timeIntervalSince(range.lowerBound) / Double(max(1, timeline.bins.count))
                let current = selected ?? range.upperBound
                let next = current.addingTimeInterval(dir == .increment ? step : -step)
                onSelect(min(range.upperBound, max(range.lowerBound, next)))
            }
        } else {
            Text(timeline == nil ? "Loading timeline…" : "No timeline")
                .font(.claudeCaption)
                .foregroundStyle(Theme.textMuted)
                .frame(maxWidth: .infinity, minHeight: pinH + barH + 20)
        }
    }

    private func date(at x: CGFloat, width: CGFloat, range: ClosedRange<Date>) -> Date {
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        let clampedX = min(width, max(0, x))
        // Snap to a nearby rule pin so its event shows.
        if let pins = timeline?.pins, width > 0 {
            let near = pins.map { (pin: $0, dx: abs(fraction(Date(timeIntervalSince1970: $0.t), range) * width - clampedX)) }
                .filter { $0.dx <= 8 }
                .min { $0.dx < $1.dx }
            if let near { return Date(timeIntervalSince1970: near.pin.t) }
        }
        return range.lowerBound.addingTimeInterval(span * Double(clampedX / max(1, width)))
    }

    private func accessibilityValue(_ timeline: ObsTimeline, _ range: ClosedRange<Date>) -> String {
        let at = selected ?? range.upperBound
        let i = min(timeline.bins.count - 1, Int(fraction(at, range) * CGFloat(timeline.bins.count)))
        let state = timeline.bins[max(0, i)].state.word
        let rules = timeline.pins.filter(\.isRule).count
        let freezes = timeline.pins.filter(\.isFreeze).count
        var text = "\(selected == nil ? "Live" : "At \(ObsFormat.hm(at))"), worst state \(state), \(rules) rule breaks"
        if freezes > 0 { text += ", \(freezes) tunnel \(freezes == 1 ? "freeze" : "freezes")" }
        return text
    }
}
