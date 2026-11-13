import Foundation

/// The running turn's thinking, text and tool blocks as the server streams them
/// (docs/plan-watch-app.md → Live stream, Live view).
public struct LiveTurn: Codable, Sendable, Equatable {
    public struct Block: Codable, Sendable, Equatable, Identifiable {
        public let index: Int
        /// "thinking", "text" or "tool".
        public var kind: String
        public var text: String
        public var startedAt: Date?
        public var done: Bool
        /// Tool blocks: which call it was (summary only in turns built from history).
        public var tool: ToolRef?
        public var id: Int { index }

        public init(index: Int, kind: String, text: String, startedAt: Date?, done: Bool, tool: ToolRef? = nil) {
            self.index = index
            self.kind = kind
            self.text = text
            self.startedAt = startedAt
            self.done = done
            self.tool = tool
        }
    }

    public struct ToolRef: Codable, Sendable, Equatable, Hashable {
        public let id: String
        public let name: String
        public let summary: String?
        public init(id: String, name: String, summary: String? = nil) { self.id = id; self.name = name; self.summary = summary }
    }

    /// The message that started the turn (docs/plan-watch-app.md → Live stream).
    public struct Prompt: Codable, Sendable, Equatable {
        public let text: String
        /// nil for your own message; the other session's name for a peer message.
        public let from: String?
        /// Attached photos and video posters (server paths), absent when none.
        public let images: [String]?
        public init(text: String, from: String?, images: [String]? = nil) {
            self.text = text; self.from = from; self.images = images
        }

        /// What was typed, with uploaded file paths and video notes removed.
        public static func typedText(of message: String) -> String {
            message.replacingOccurrences(of: #"\[video:[^\]]*\]"#, with: " ", options: .regularExpression)
                .split(whereSeparator: { $0 == " " || $0 == "\n" })
                .filter { !($0.hasPrefix("/tmp/mclaude-screenshots/") || $0.hasPrefix("/tmp/mclaude-files/")) }
                .joined(separator: " ")
        }

        /// Photo paths and video posters (`video-1.mov` → `video-1-poster.jpg`) attached to a message.
        public static func attachedImages(of message: String) -> [String] {
            message.replacingOccurrences(of: #"\[video:[^\]]*\]"#, with: " ", options: .regularExpression)
                .split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { word -> String? in
                    let path = String(word)
                    guard path.hasPrefix("/tmp/mclaude-screenshots/") else { return nil }
                    let ext = (path as NSString).pathExtension.lowercased()
                    if ["png", "jpg", "jpeg", "gif", "webp"].contains(ext) { return path }
                    if ["mov", "mp4"].contains(ext) { return (path as NSString).deletingPathExtension + "-poster.jpg" }
                    return nil
                }
        }
    }

    public var turn: Int
    public var active: Bool
    public var prompt: Prompt?
    public var blocks: [Block]

    public init(turn: Int, active: Bool, prompt: Prompt? = nil, blocks: [Block]) {
        self.turn = turn
        self.active = active
        self.prompt = prompt
        self.blocks = blocks
    }

    /// Apply one pushed frame. Returns false when the frame doesn't continue what we have
    /// (another turn we didn't see start, or a gap in block indexes): re-request the live turn.
    public mutating func apply(_ frame: LiveFrame) -> Bool {
        if frame.turn < turn { return true }                       // late frame from an older turn
        if frame.turn > turn {
            // A new turn: only usable if this frame starts it (its first block is block 0).
            guard let first = frame.blocks.first, first.index == 0, first.new == true else {
                if frame.blocks.isEmpty {
                    turn = frame.turn; active = !(frame.ended ?? false); blocks = []; prompt = frame.prompt
                    return true
                }
                return false
            }
            turn = frame.turn
            active = true
            blocks = []
            prompt = nil
        }
        if let p = frame.prompt { prompt = p }
        for fb in frame.blocks {
            if let i = blocks.firstIndex(where: { $0.index == fb.index }) {
                blocks[i].text += fb.append
            } else if fb.index == (blocks.last?.index ?? -1) + 1 {
                if !blocks.isEmpty { blocks[blocks.count - 1].done = true }
                blocks.append(Block(index: fb.index, kind: fb.kind, text: fb.append,
                                    startedAt: fb.startedAt, done: false, tool: fb.tool))
            } else {
                return false
            }
        }
        if frame.ended == true {
            active = false
            for i in blocks.indices { blocks[i].done = true }
        }
        return true
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) { return d }
            f.formatOptions = [.withInternetDateTime]
            if let d = f.date(from: s) { return d }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "bad date \(s)"))
        }
        return d
    }()

    public static func decode(_ data: Data) -> LiveTurn? { try? decoder.decode(LiveTurn.self, from: data) }
    public static func decodeFrame(_ data: Data) -> LiveFrame? { try? decoder.decode(LiveFrame.self, from: data) }
    public static func decodeTurn(_ data: Data) -> HistoryTurn? { try? decoder.decode(HistoryTurn.self, from: data) }
    public static func decodePrompts(_ data: Data) -> [HistoryTurn.PromptRow]? { try? decoder.decode([HistoryTurn.PromptRow].self, from: data) }
    public static func decodeTools(_ data: Data) -> [HistoryTurn.ToolDetail]? { try? decoder.decode([HistoryTurn.ToolDetail].self, from: data) }

    /// The feed as the watch shows it: thinking and text blocks, and each run of consecutive
    /// tool blocks folded into one item.
    public var feed: [FeedItem] {
        var items: [FeedItem] = []
        var i = 0
        while i < blocks.count {
            let b = blocks[i]
            if b.kind == "tool" {
                var j = i
                while j + 1 < blocks.count, blocks[j + 1].kind == "tool" { j += 1 }
                let next = j + 1 < blocks.count ? blocks[j + 1] : nil
                let running = next == nil && active
                let refs = blocks[i...j].compactMap(\.tool)
                items.append(.tools(id: b.index, start: b.startedAt, end: next?.startedAt, running: running, tools: refs))
                i = j + 1
            } else {
                let growing = !b.done && active && i == blocks.count - 1
                items.append(b.kind == "thinking" ? .thinking(id: b.index, text: b.text, growing: growing)
                                                  : .text(id: b.index, text: b.text, growing: growing))
                i += 1
            }
        }
        return items
    }

    public enum FeedItem: Equatable, Identifiable, Sendable {
        case thinking(id: Int, text: String, growing: Bool)
        case text(id: Int, text: String, growing: Bool)
        case tools(id: Int, start: Date?, end: Date?, running: Bool, tools: [ToolRef])

        public var id: Int {
            switch self {
            case .thinking(let id, _, _), .text(let id, _, _), .tools(let id, _, _, _, _): id
            }
        }
    }
}

/// A WebSocket `live` frame's data: what's new in the turn since the last frame.
public struct LiveFrame: Codable, Sendable {
    public struct Block: Codable, Sendable {
        public let index: Int
        public let kind: String
        public let append: String
        public let new: Bool?
        public let startedAt: Date?
        public let tool: LiveTurn.ToolRef?
    }

    public let id: String
    public let turn: Int
    public let ended: Bool?
    /// Present once, in the first frame after the turn's starting message is known.
    public let prompt: LiveTurn.Prompt?
    public let blocks: [Block]
}

/// Turns read from a session's history (docs/plan-watch-app.md → Relay → Turns from history).
public struct HistoryTurn: Codable, Sendable, Equatable {
    public let id: String
    public let prompt: LiveTurn.Prompt
    public let at: Date?
    public var blocks: [LiveTurn.Block]

    public init(id: String, prompt: LiveTurn.Prompt, at: Date?, blocks: [LiveTurn.Block]) {
        self.id = id; self.prompt = prompt; self.at = at; self.blocks = blocks
    }

    /// As a finished live turn, for the turn view.
    public var asLiveTurn: LiveTurn { LiveTurn(turn: 0, active: false, prompt: prompt, blocks: blocks) }

    public struct PromptRow: Codable, Sendable, Equatable, Identifiable, Hashable {
        public let id: String
        public let text: String
        public let from: String?
        public let at: Date?
        public init(id: String, text: String, from: String?, at: Date?) { self.id = id; self.text = text; self.from = from; self.at = at }
    }

    public struct ToolDetail: Codable, Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let input: String?
        public let output: String?
        public let isError: Bool
        /// Images in the result (server paths), absent when none.
        public let images: [String]?
        public init(id: String, name: String, input: String?, output: String?, isError: Bool, images: [String]? = nil) {
            self.id = id; self.name = name; self.input = input; self.output = output; self.isError = isError
            self.images = images
        }
    }

    /// Group history (oldest first) into turns. A turn starts at a main-thread user message (yours,
    /// or another session's); its blocks are Claude's main-thread thinking, text and tool calls.
    public static func group(_ events: [SessionEvent]) -> [HistoryTurn] {
        var turns: [HistoryTurn] = []
        for e in events where e.subagentInfo == nil {
            switch e.type {
            case .user:
                if let prompt = prompt(of: e) {
                    turns.append(HistoryTurn(id: e.uuid, prompt: prompt, at: date(e.timestamp), blocks: []))
                }
            case .thinking:
                append(&turns, kind: "thinking", text: e.thinking ?? e.text ?? "", e)
            case .text:
                guard let t = e.text, !t.allSatisfy(\.isWhitespace) else { continue }
                append(&turns, kind: "text", text: t, e)
            case .toolUse:
                guard let u = e.toolUse else { continue }
                append(&turns, kind: "tool", text: "", e,
                       tool: LiveTurn.ToolRef(id: u.id, name: u.name, summary: u.inputSummary.isEmpty ? nil : u.inputSummary))
            default:
                continue
            }
        }
        return turns.map { $0.capped() }
    }

    private static func append(_ turns: inout [HistoryTurn], kind: String, text: String, _ e: SessionEvent,
                               tool: LiveTurn.ToolRef? = nil) {
        guard !turns.isEmpty else { return }
        let index = turns[turns.count - 1].blocks.count
        turns[turns.count - 1].blocks.append(LiveTurn.Block(index: index, kind: kind, text: text,
                                                            startedAt: date(e.timestamp), done: true, tool: tool))
    }

    /// The message that starts a turn, or nil (slash-command echoes, restart nudges, empty lines).
    static func prompt(of e: SessionEvent) -> LiveTurn.Prompt? {
        if let peers = e.peerMessages, let first = peers.first(where: { !$0.isSent }),
           (e.peerOtherText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return LiveTurn.Prompt(text: first.body, from: first.peer?.name ?? "Another session")
        }
        let text = (e.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("The previous turn was interrupted"),
              !text.hasPrefix("Caveat:"), !text.hasPrefix("[Request interrupted") else { return nil }
        let images = LiveTurn.Prompt.attachedImages(of: text)
        return LiveTurn.Prompt(text: LiveTurn.Prompt.typedText(of: text), from: nil, images: images.isEmpty ? nil : images)
    }

    /// Thinking keeps its last 4,000 characters, text its first 8,000; over 60,000 in all, the
    /// oldest thinking goes first.
    func capped() -> HistoryTurn {
        var t = self
        for i in t.blocks.indices {
            let text = t.blocks[i].text
            if t.blocks[i].kind == "thinking", text.count > 4000 { t.blocks[i].text = "…" + text.suffix(3999) }
            if t.blocks[i].kind == "text", text.count > 8000 { t.blocks[i].text = text.prefix(7999) + "…" }
        }
        var total = t.blocks.reduce(0) { $0 + $1.text.count }
        var i = 0
        while total > 60_000, i < t.blocks.count {
            if t.blocks[i].kind == "thinking", !t.blocks[i].text.isEmpty {
                total -= t.blocks[i].text.count
                t.blocks[i].text = ""
            }
            i += 1
        }
        t.blocks.removeAll { $0.kind == "thinking" && $0.text.isEmpty }
        for i in t.blocks.indices { t.blocks[i] = LiveTurn.Block(index: i, kind: t.blocks[i].kind, text: t.blocks[i].text,
                                                                  startedAt: t.blocks[i].startedAt, done: true, tool: t.blocks[i].tool) }
        return t
    }

    /// Prompt rows, newest first, up to 50, text capped at 200 characters.
    public static func prompts(_ turns: [HistoryTurn]) -> [PromptRow] {
        turns.reversed().prefix(50).map {
            PromptRow(id: $0.id, text: $0.prompt.text.count > 200 ? $0.prompt.text.prefix(199) + "…" : $0.prompt.text,
                      from: $0.prompt.from, at: $0.at)
        }
    }

    /// Each requested call's input (≤ 1,500 chars) and result (≤ 3,000; nil while running), in order.
    public static func tools(_ ids: [String], in events: [SessionEvent]) -> [ToolDetail] {
        var uses: [String: ToolUseBlock] = [:]
        var results: [String: ToolResultBlock] = [:]
        for e in events {
            if let u = e.toolUse { uses[u.id] = u }
            for r in e.toolResults ?? [] { results[r.toolUseId] = r }
        }
        func cap(_ s: String, _ n: Int) -> String { s.count > n ? s.prefix(n - 1) + "…" : s }
        return ids.compactMap { id in
            guard let u = uses[id] else { return nil }
            let input = ranText(u.fullInput) ?? u.fullInput ?? (u.inputSummary.isEmpty ? nil : u.inputSummary)
            return ToolDetail(id: id, name: u.name, input: input.map { cap($0, 1500) },
                              output: results[id].map { cap($0.content, 3000) }, isError: results[id]?.isError ?? false,
                              images: results[id]?.images.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// What a call ran, from its JSON input: the command, file, pattern, URL or query (nil if none).
    static func ranText(_ fullInput: String?) -> String? {
        guard let data = fullInput?.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for key in ["command", "file_path", "notebook_path", "pattern", "url", "query", "prompt", "description"] {
            if let v = json[key] as? String, !v.isEmpty {
                if key == "pattern", let path = json["path"] as? String { return "\(v)  in \(path)" }
                return v
            }
        }
        return nil
    }

    private static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

/// "Read 3 files · ran 2 commands" for a run of tool calls (docs/plan-watch-app.md → Turn view).
public enum ToolSummary {
    public static func describe(_ tools: [LiveTurn.ToolRef]) -> String {
        guard !tools.isEmpty else { return "Worked" }
        var order: [String] = []
        var counts: [String: Int] = [:]
        for t in tools {
            let k = kind(t.name)
            if counts[k] == nil { order.append(k) }
            counts[k, default: 0] += 1
        }
        let parts = order.map { phrase($0, counts[$0]!) }
        let joined = parts.joined(separator: " · ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    private static func kind(_ name: String) -> String {
        switch name {
        case "Read": return "read"
        case "Grep", "Glob": return "search"
        case "Bash", "BashOutput": return "bash"
        case "Edit", "Write", "NotebookEdit", "MultiEdit": return "edit"
        case "WebFetch", "WebSearch": return "web"
        case "Agent", "Task": return "agent"
        default:
            if name.hasPrefix("mcp__") { return "use:" + (name.split(separator: "_").dropFirst(1).first.map(String.init) ?? name) }
            return "use:" + name
        }
    }

    private static func phrase(_ kind: String, _ n: Int) -> String {
        switch kind {
        case "read": return n == 1 ? "read 1 file" : "read \(n) files"
        case "search": return n == 1 ? "searched once" : "searched \(n) times"
        case "bash": return n == 1 ? "ran 1 command" : "ran \(n) commands"
        case "edit": return n == 1 ? "edited 1 file" : "edited \(n) files"
        case "web": return "searched the web"
        case "agent": return n == 1 ? "ran 1 agent" : "ran \(n) agents"
        default:
            let name = String(kind.dropFirst(4))
            return "used " + name
        }
    }
}

public enum LiveFormat {
    /// "41s", "2m 5s", "1h 3m".
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return s % 60 == 0 ? "\(s / 60)m" : "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \((s % 3600) / 60)m"
    }

    /// Long thinking shows only its end: the last `limit` characters, starting with "…".
    public static func tail(_ text: String, limit: Int = 1500) -> String {
        guard text.count > limit else { return text }
        let cut = text.suffix(limit)
        let start = cut.firstIndex(of: " ").map { cut.index(after: $0) } ?? cut.startIndex
        return "…" + cut[start...]
    }
}
