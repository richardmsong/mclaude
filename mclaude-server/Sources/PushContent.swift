import Foundation

/// What goes into each push (docs/spec-notifications.md → Pushes, Bodies, Buttons).
enum PushContent {
    enum Kind: String { case finished, question, plan, tool, blocked, ops, test, bedrockKey }

    /// Notification categories the apps register (docs/spec-notifications.md → Buttons).
    enum Category {
        static let tool = "MCLAUDE_TOOL"
        static let plan = "MCLAUDE_PLAN"
        static let question = "MCLAUDE_QUESTION"
        static let reply = "MCLAUDE_REPLY"
    }

    static let bodyLimit = 180          // a Haiku-written body: about a collapsed iPhone banner
    static let fallbackLimit = 220      // the fallback body
    static let shortPlanLimit = 300     // plain-text characters, newlines not counted
    static let toolSummaryLimit = 200
    static let summarizerInputLimit = 6_000

    /// What a tool call would run, like the transcript's tool summary: the command, file path,
    /// pattern or prompt, else the first input key and its value.
    static func toolInputSummary(_ input: [String: Any]) -> String {
        for key in ["file_path", "command", "pattern", "prompt"] {
            if let value = input[key] as? String { return value }
        }
        guard let first = input.keys.sorted().first else { return "" }
        return "\(first): \(input[first] ?? "")"
    }

    /// `Allow <tool>? <what it would run>`, never summarized.
    static func toolBody(toolName: String, input: [String: Any]) -> String {
        let what = cut(collapse(toolInputSummary(input)), toolSummaryLimit)
        return what.isEmpty ? "Allow \(toolName)?" : "Allow \(toolName)? \(what)"
    }

    /// The plan as plain lines: markdown markers and list bullets removed, blank lines dropped,
    /// spaces collapsed within each line.
    static func plainPlan(_ plan: String) -> String {
        plan.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            var line = String(raw)
            for marker in ["**", "__", "`", "#", "> "] { line = line.replacingOccurrences(of: marker, with: "") }
            line = collapse(line)
            for bullet in ["- ", "* "] where line.hasPrefix(bullet) { line = String(line.dropFirst(bullet.count)) }
            line = line.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }.joined(separator: "\n")
    }

    /// The whole plan, when it fits a notification; nil for a long or empty plan.
    static func shortPlan(_ plan: String?) -> String? {
        guard let plan else { return nil }
        let plain = plainPlan(plan)
        let length = plain.filter { !$0.isNewline }.count
        return plain.isEmpty || length > shortPlanLimit ? nil : plain
    }

    /// A `finished` body that needs no Haiku call: the reply when it fits (markdown removed,
    /// whitespace collapsed), or "Finished after …" with no reply. Nil: summarize the reply.
    static func finishedBodyWithoutSummary(reply: String, durationMs: Int) -> String? {
        let plain = fallback(reply)
        if plain.isEmpty {
            let seconds = durationMs / 1000
            return seconds < 60 ? "Finished after \(seconds) s" : "Finished after \(seconds / 60) min"
        }
        return plain.count <= bodyLimit ? plain : nil
    }

    /// A question body: the question, plus its options on a second line when it's the only one.
    static func questionBody(question: String, options: [String], onlyQuestion: Bool) -> String {
        guard onlyQuestion, !options.isEmpty else { return question }
        return question + "\n" + options.joined(separator: " · ")
    }

    /// The fallback body: markdown markers removed, whitespace collapsed, cut at 220 with "…".
    static func fallback(_ text: String) -> String {
        var s = text
        for marker in ["**", "__", "`", "#", "> "] { s = s.replacingOccurrences(of: marker, with: "") }
        return cut(collapse(s), fallbackLimit)
    }

    /// Summarizer input: a long text keeps its first and last 3,000 characters.
    static func summarizerInput(_ text: String) -> String {
        guard text.count > summarizerInputLimit else { return text }
        let half = summarizerInputLimit / 2
        return String(text.prefix(half)) + "\n…\n" + String(text.suffix(half))
    }

    /// The model's reply as a body: its lines joined with spaces, quotes and markdown stripped,
    /// cut at a word boundary with "…" past the body limit. Nil when nothing is left.
    static func cleanModelBody(_ raw: String) -> String? {
        var line = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        for marker in ["**", "__", "`", "#"] { line = line.replacingOccurrences(of: marker, with: "") }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”' ").union(.whitespaces))
        guard !line.isEmpty else { return nil }
        return cut(collapse(line), bodyLimit)
    }

    static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Cut at a word boundary (when there's one in the second half) with "…".
    static func cut(_ s: String, _ limit: Int) -> String {
        guard s.count > limit else { return s }
        var head = String(s.prefix(limit - 1))
        if let space = head.lastIndex(of: " "), head.distance(from: head.startIndex, to: space) > limit / 2 {
            head = String(head[..<space])
        }
        return head.trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Haiku-written push bodies (docs/spec-notifications.md → Bodies): its own one-shot call, not
/// the recap queue; 25 s, then the fallback. A call takes about 8–12 s.
enum PushSummarizer {
    static let timeout: TimeInterval = 25

    static func body(for text: String, kind: PushContent.Kind, claudePath: String, oauthToken: String?) async -> String {
        let what: String
        switch kind {
        case .question: what = "a question Claude is asking the user"
        case .plan: what = "a plan Claude wants the user to approve"
        default: what = "Claude's final reply at the end of a long task"
        }
        let prompt = """
        Write the body of a phone notification about \(what). One or two short sentences, at most \
        \(PushContent.bodyLimit) characters together: what happened or what's being asked, and what's next if the \
        text says so, in the text's own terms. No preamble, no quotes, no markdown. Reply with the body only.

        <text>
        \(PushContent.summarizerInput(text))
        </text>
        """
        let raw = await HaikuOneShot.run(prompt: prompt, claudePath: claudePath, oauthToken: oauthToken,
                                         scratch: "mclaude-push", timeout: timeout, label: "push")
        return raw.flatMap(PushContent.cleanModelBody) ?? PushContent.fallback(text)
    }
}
