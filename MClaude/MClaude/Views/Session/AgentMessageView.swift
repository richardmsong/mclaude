import SwiftUI

/// One `<agent-message from="…">…</agent-message>` block: a message from an agent inside this
/// same session. A subagent's hand-back (its final report) is the common case
/// (docs/design-claude-uplift.md → Work groups and thinking → Subagent report cards).
struct AgentMessage: Identifiable, Equatable {
    let id: String
    /// The sending agent's id (equals the task id of its `<task-notification>`), or a name.
    let from: String
    /// The body was a `[Subagent hand-back]` frame; `text` is the report inside it.
    let isHandBack: Bool
    /// The cleaned body: frame, harness notes and indent removed.
    let text: String
}

enum AgentMessageParser {
    private static let block = try! NSRegularExpression(
        pattern: #"<agent-message\b([^>]*)>(.*?)</agent-message>"#, options: [.dotMatchesLineSeparators])
    private static let fromAttr = try! NSRegularExpression(pattern: #"\bfrom="([^"]*)""#)
    static let wrapperLine = "Another Claude session sent a message:"
    /// Trailer paragraphs Claude Code appends after an idle delivery.
    private static let trailerPrefixes = [
        #"That "other Claude session" is an agent"#,
        "This came from another Claude session",
    ]
    private static let handBackPrefix = "[Subagent hand-back]"
    private static let frameEnd = "The report follows:"

    static func contains(_ text: String) -> Bool { text.contains("<agent-message") }

    /// The messages in `text` plus any other text (wrapper line and trailer removed), or nil when
    /// there's no well-formed tag (the event then renders as a plain bubble).
    static func parse(_ text: String) -> (messages: [AgentMessage], remainder: String)? {
        guard contains(text) else { return nil }
        let ns = text as NSString
        let matches = block.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        var messages: [AgentMessage] = []
        for (i, m) in matches.enumerated() {
            let attrs = ns.substring(with: m.range(at: 1))
            let attrsNS = attrs as NSString
            let from = fromAttr.firstMatch(in: attrs, range: NSRange(location: 0, length: attrsNS.length))
                .map { attrsNS.substring(with: $0.range(at: 1)) } ?? ""
            let (isHandBack, body) = clean(ns.substring(with: m.range(at: 2)))
            messages.append(AgentMessage(id: "\(from)#\(i)", from: from, isHandBack: isHandBack, text: body))
        }
        var rest = block.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
        rest = rest.replacingOccurrences(of: wrapperLine, with: "")
        for prefix in trailerPrefixes {
            // The trailer runs to the end of its paragraph
            while let start = rest.range(of: prefix) {
                let end = rest.range(of: "\n\n", range: start.upperBound..<rest.endIndex)?.lowerBound ?? rest.endIndex
                rest.removeSubrange(start.lowerBound..<end)
            }
        }
        return (messages, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Agent ids that handed back a report in these (top-level) events.
    static func handBackIds(in events: [SessionEvent]) -> Set<String> {
        var ids: Set<String> = []
        for e in events where e.type == .user && e.subagentInfo == nil {
            guard let text = e.text, contains(text), !LongText.isHuge(text),
                  let parsed = parse(text) else { continue }
            for m in parsed.messages where m.isHandBack && !m.from.isEmpty { ids.insert(m.from) }
        }
        return ids
    }

    /// Strip the hand-back frame, the harness's 2-space indent and its leading notes.
    static func clean(_ raw: String) -> (isHandBack: Bool, text: String) {
        var body = raw
        while body.hasPrefix("\n") || body.hasPrefix("\r") { body.removeFirst() }
        guard body.hasPrefix(handBackPrefix) else {
            return (false, body.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let end = body.range(of: frameEnd) {
            body = String(body[end.upperBound...])
        } else if let nl = body.firstIndex(of: "\n") {
            body = String(body[body.index(after: nl)...])
        } else {
            body = ""
        }
        var lines = body.components(separatedBy: "\n").map { line -> String in
            line.hasPrefix("  ") ? String(line.dropFirst(2)) : line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : line
        }
        // Leading blank lines and "[harness: …]" notes
        while let first = lines.first,
              first.trimmingCharacters(in: .whitespaces).isEmpty || first.hasPrefix("[harness:") {
            lines.removeFirst()
        }
        let text = lines.joined(separator: "\n")
            .replacingOccurrences(of: "<\\", with: "<")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, text)
    }

    /// `Agent "<description>" finished` → `<description>`; any other summary as is.
    static func description(fromSummary summary: String) -> String {
        guard summary.hasPrefix("Agent \""), let close = summary.range(of: "\" ", options: .backwards),
              close.lowerBound > summary.index(summary.startIndex, offsetBy: 7) else { return summary }
        return String(summary[summary.index(summary.startIndex, offsetBy: 7)..<close.lowerBound])
    }
}

extension TaskNotificationParser {
    /// `text` without the notification blocks whose task id is in `ids`, or nil when none matched.
    static func removing(ids: Set<String>, from text: String) -> String? {
        guard !ids.isEmpty, containsNotice(text) else { return nil }
        var out = text
        var removed = false
        var search = out.startIndex
        while let start = out.range(of: "<task-notification>", range: search..<out.endIndex),
              let end = out.range(of: "</task-notification>", range: start.upperBound..<out.endIndex) {
            let body = out[start.upperBound..<end.lowerBound]
            let id = body.range(of: "<task-id>").flatMap { s in
                body.range(of: "</task-id>", range: s.upperBound..<body.endIndex).map {
                    body[s.upperBound..<$0.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if let id, ids.contains(id) {
                let lower = start.lowerBound
                out.removeSubrange(start.lowerBound..<end.upperBound)
                search = lower
                removed = true
            } else {
                search = end.upperBound
            }
        }
        return removed ? out : nil
    }
}

/// A subagent's report (or another in-session agent's message): one compact card with the
/// matching task notification's status and description, expandable to the full markdown.
struct AgentReportCard<Report: View>: View {
    let message: AgentMessage
    /// The matching `<task-notification>` (same task id), when there is one.
    let notice: TaskNotice?
    /// What the agent was asked to do (its Agent call's description), when known.
    let subtitle: String?
    let expanded: Bool
    let onToggle: () -> Void
    @ViewBuilder let report: () -> Report

    private var title: String { message.isHandBack ? "Subagent report" : "Message from \(message.from.isEmpty ? "an agent" : message.from)" }
    private var icon: String { notice?.icon ?? (message.isHandBack ? "checkmark.circle" : "arrow.down.left") }
    private var tint: Color { notice?.tint ?? (message.isHandBack ? Theme.success : Theme.textSecondary) }
    private var preview: AttributedString {
        ConversationView.inlineMarkdown(Self.previewSource(message.text), codeSize: 12)
            ?? AttributedString(Self.previewSource(message.text))
    }

    /// The first few non-empty lines, markdown block markers stripped, joined into one paragraph.
    static func previewSource(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
            .map { line -> String in
                var l = Substring(line)
                while l.hasPrefix("#") { l = l.dropFirst() }
                if l.hasPrefix("- ") || l.hasPrefix("* ") { l = l.dropFirst(2) }
                return l.trimmingCharacters(in: .whitespaces)
            }
            .prefix(6)
        return lines.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(tint)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.claudeFootnote)
                            .foregroundStyle(Theme.textMuted)
                        if let subtitle {
                            Text(subtitle)
                                .font(.claudeCaption)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 6)
                    if !message.text.isEmpty {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textMuted)
                            .padding(.top, 3)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    UIPasteboard.general.string = message.text
                } label: { Label("Copy report", systemImage: "doc.on.doc") }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint(expanded ? "Collapses the report" : "Shows the full report")
            .accessibilityAddTraits(.isButton)

            if !message.text.isEmpty {
                if expanded {
                    report()
                } else {
                    Button(action: toggle) {
                        Text(preview)
                            .font(.claudeCaption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bgSunken, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
        .padding(.vertical, 2)
    }

    private func toggle() {
        guard !message.text.isEmpty else { return }
        withAnimation(.snappy(duration: 0.2)) { onToggle() }
    }

    private var accessibilityLabel: String {
        var parts = [title]
        if let subtitle { parts.append(subtitle) }
        if let status = notice?.status, !status.isEmpty { parts.append(status) }
        if !expanded, !message.text.isEmpty { parts.append(Self.previewSource(message.text)) }
        return parts.joined(separator: ", ")
    }
}
