import SwiftUI

/// Your past prompts, newest first; tap one to see that turn (docs/plan-watch-app.md → History).
struct HistoryView: View {
    let sessionId: String
    @Environment(WatchStore.self) private var store

    enum Load { case loading, loaded([HistoryTurn.PromptRow]), failed }
    @State private var load: Load = .loading

    var body: some View {
        Group {
            switch load {
            case .loading:
                ProgressView()
            case .loaded(let rows) where rows.isEmpty:
                Text("No prompts yet").font(.footnote).foregroundStyle(WatchTheme.textMuted)
            case .loaded(let rows):
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    List(rows) { row in
                        NavigationLink(value: WatchRoute.historyTurn(sessionId, row.id)) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(promptLine(row))
                                    .font(.footnote)
                                    .foregroundStyle(WatchTheme.textPrimary)
                                    .lineLimit(2)
                                if let at = row.at {
                                    Text(age(at, now: context.date)).font(.caption2).foregroundStyle(WatchTheme.textMuted)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            case .failed:
                retry("Couldn't load history")
            }
        }
        .navigationTitle("History")
        .task { await fetch() }
    }

    private func fetch() async {
        load = .loading
        if let rows = await store.prompts(sessionId) { load = .loaded(rows) } else { load = .failed }
    }

    private func retry(_ text: String) -> some View {
        VStack(spacing: 8) {
            Text(text).font(.footnote).multilineTextAlignment(.center).foregroundStyle(WatchTheme.textSecondary)
            Button("Retry") { Task { await fetch() } }
        }
    }

    private func promptLine(_ r: HistoryTurn.PromptRow) -> AttributedString {
        var s = AttributedString()
        if let from = r.from {
            var f = AttributedString("From \(from): ")
            f.foregroundColor = WatchTheme.textMuted
            s += f
        }
        s += r.text.isEmpty ? AttributedString("Attachment") : WatchMarkdown.inline(r.text)
        return s
    }

    private func age(_ d: Date, now: Date) -> String {
        let s = Int(max(0, now.timeIntervalSince(d)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }
}

/// A past turn, read-only, in the same rendering as the session screen.
struct HistoryTurnView: View {
    let sessionId: String
    let turnId: String
    @Environment(WatchStore.self) private var store
    @State private var load: WatchStore.TurnLoad?

    var body: some View {
        Group {
            switch load {
            case nil:
                ProgressView()
            case .some(.turn(let t)):
                // Opens on Claude's last message, like the session screen.
                ScrollViewReader { proxy in
                    ScrollView {
                        TurnView(sessionId: sessionId, turn: t.asLiveTurn)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onAppear {
                        guard let id = t.asLiveTurn.latestItemId else { return }
                        DispatchQueue.main.async { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            case .some(.none):
                Text("This turn isn't in the history").font(.footnote).foregroundStyle(WatchTheme.textMuted)
            case .some(.failed):
                VStack(spacing: 8) {
                    Text("Couldn't load the turn").font(.footnote).foregroundStyle(WatchTheme.textSecondary)
                    Button("Retry") { Task { await fetch() } }
                }
            }
        }
        .task { await fetch() }
    }

    private func fetch() async {
        load = nil
        load = await store.historyTurn(sessionId, turn: turnId)
    }
}

/// Each call in a run of tools: what it ran and its output (docs/plan-watch-app.md → Tool run).
struct ToolRunView: View {
    let sessionId: String
    let ids: [String]
    let title: String
    @Environment(WatchStore.self) private var store

    enum Load { case loading, loaded([HistoryTurn.ToolDetail]), failed }
    @State private var load: Load = .loading

    var body: some View {
        Group {
            switch load {
            case .loading:
                ProgressView()
            case .loaded(let tools):
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(tools) { call(t: $0) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .failed:
                VStack(spacing: 8) {
                    Text("Couldn't load the tools").font(.footnote).multilineTextAlignment(.center)
                        .foregroundStyle(WatchTheme.textSecondary)
                    Button("Retry") { Task { await fetch() } }
                }
            }
        }
        .navigationTitle(title)
        .task { await fetch() }
    }

    private func fetch() async {
        load = .loading
        if let tools = await store.tools(sessionId, ids: ids) { load = .loaded(tools) } else { load = .failed }
    }

    private func call(t: HistoryTurn.ToolDetail) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t.name).font(.caption2.weight(.semibold)).foregroundStyle(WatchTheme.textSecondary)
            if let input = t.input {
                Text(input)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(WatchTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let images = t.images ?? []
            let onlyImages = !images.isEmpty && (t.output ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if !onlyImages {
                Text(t.output ?? "Running…")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(t.isError ? WatchTheme.danger : WatchTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WatchTheme.raised, in: RoundedRectangle(cornerRadius: 8))
            }
            ForEach(images.indices, id: \.self) { ImageTile(path: images[$0], style: .wide) }
        }
    }
}
