import SwiftUI

/// One turn, top-down: the prompt that started it, then thinking (muted), Claude's text
/// (formatted) and each run of tools as a tappable summary line
/// (docs/plan-watch-app.md → Turn view). Used by the session screen and History.
struct TurnView: View {
    let sessionId: String
    let turn: LiveTurn?
    /// Shown as the prompt while the turn's own prompt isn't known yet (a prompt you just sent).
    var pendingPrompt: String? = nil

    var body: some View {
        let items = turn?.feed ?? []
        VStack(alignment: .leading, spacing: 8) {
            if let p = turn?.prompt ?? pendingPrompt.map({ LiveTurn.Prompt(text: $0, from: nil) }) {
                PromptBubble(prompt: p)
            }
            if items.isEmpty, turn?.active == true || pendingPrompt != nil {
                Text("Starting…").font(.footnote).foregroundStyle(WatchTheme.textMuted)
            }
            ForEach(items) { item in
                row(item).id(item.id)
            }
        }
    }

    @ViewBuilder private func row(_ item: LiveTurn.FeedItem) -> some View {
        switch item {
        case .thinking(_, let text, let growing):
            streamed(text, growing: growing)
        case .text(_, let text, let growing):
            // Claude's text keeps its formatting (headings, bullets) as it streams.
            VStack(alignment: .leading, spacing: 2) {
                WatchMarkdown(blocks: WatchMarkdown.parse(text))
                if growing {
                    RoundedRectangle(cornerRadius: 1).fill(WatchTheme.clay).frame(width: 7, height: 13)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .tools(_, let start, let end, let running, let tools):
            let summary = ToolSummary.describe(tools)
            let line = TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(summary) \(toolTime(start: start, end: end, running: running, now: context.date))")
                        .font(.caption2)
                        .foregroundStyle(WatchTheme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !tools.isEmpty {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(WatchTheme.textMuted)
                    }
                }
            }
            if tools.isEmpty {
                line
            } else {
                NavigationLink(value: WatchRoute.toolRun(sessionId, tools.map(\.id), summary)) { line }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows what ran and its output")
            }
        }
    }

    private func streamed(_ text: String, growing: Bool) -> some View {
        var s = WatchMarkdown.inline(LiveFormat.tail(text, limit: 4000))
        s.foregroundColor = WatchTheme.textMuted
        if growing {
            var cursor = AttributedString(" ▍")
            cursor.foregroundColor = WatchTheme.clay
            s += cursor
        }
        return Text(s)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "⋯ 12s" while the run is going, "· 41s" after (nothing if the end isn't known).
    private func toolTime(start: Date?, end: Date?, running: Bool, now: Date) -> String {
        guard let start else { return running ? "⋯" : "" }
        if running { return "⋯ \(LiveFormat.duration(now.timeIntervalSince(start)))" }
        guard let end else { return "" }
        return "· \(LiveFormat.duration(end.timeIntervalSince(start)))"
    }
}

extension LiveTurn {
    /// Where a turn view opens: Claude's last message, else the turn's last item.
    var latestItemId: Int? {
        let items = feed
        return (items.last { if case .text = $0 { true } else { false } } ?? items.last)?.id
    }
}

/// The prompt that started a turn: a right-aligned bubble, in full.
struct PromptBubble: View {
    let prompt: LiveTurn.Prompt

    var body: some View {
        let images = prompt.images ?? []
        VStack(alignment: .trailing, spacing: 2) {
            if let from = prompt.from {
                Text("From \(from)").font(.caption2).foregroundStyle(WatchTheme.textMuted)
            }
            if !images.isEmpty {
                PromptImages(paths: images).padding(.bottom, 2)
            }
            if !prompt.text.isEmpty || images.isEmpty {
                Text(prompt.text.isEmpty ? AttributedString("Attachment") : WatchMarkdown.inline(prompt.text))
                    .font(.footnote)
                    .foregroundStyle(prompt.text.isEmpty ? WatchTheme.textMuted : WatchTheme.textPrimary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .background(WatchTheme.raised, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 16)
    }
}
