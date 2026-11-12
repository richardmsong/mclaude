import Foundation
#if os(watchOS)
import WatchKit
#endif

/// The watch's system text input (docs/plan-watch-app.md → Compose). Current watchOS always shows
/// its picker (dictation, keyboard, Scribble); SwiftUI has no way to open it on watchOS, so this
/// uses WatchKit's text input controller.
enum Dictation {
    /// Open the text input, with `suggestions` at the top. `done` gets the text (nil when cancelled)
    /// and what watchOS returned, piece by piece, for telemetry (docs/plan-observability.md → Voice
    /// input). Returns false if it couldn't be shown.
    @MainActor
    static func present(suggestions: [String] = [], _ done: @escaping (String?, [[String: Any]]) -> Void) -> Bool {
        #if os(watchOS)
        let app = WKApplication.shared()
        guard let controller = app.visibleInterfaceController ?? app.rootInterfaceController else { return false }
        controller.presentTextInputController(withSuggestions: suggestions, allowedInputMode: .plain) { results in
            let text = (results ?? []).compactMap { $0 as? String }.joined(separator: " ")
            let pieces: [[String: Any]] = (results ?? []).map { piece in
                let type = piece is String ? "string"
                    : piece is NSAttributedString ? "attributed" : String(describing: Swift.type(of: piece))
                let pieceText = (piece as? String) ?? (piece as? NSAttributedString)?.string ?? String(describing: piece)
                return ["type": type, "text": pieceText]
            }
            DispatchQueue.main.async { done(results == nil ? nil : text, pieces) }
        }
        return true
        #else
        return false
        #endif
    }
}
