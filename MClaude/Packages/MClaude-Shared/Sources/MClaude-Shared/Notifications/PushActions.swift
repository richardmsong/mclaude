import Foundation
import UserNotifications

/// Notification buttons, registered by both the iPhone and the watch app
/// (docs/spec-notifications.md → Acting from a notification → Buttons).
public enum PushActions {
    public static let toolCategory = "MCLAUDE_TOOL"
    public static let planCategory = "MCLAUDE_PLAN"
    public static let questionCategory = "MCLAUDE_QUESTION"
    public static let replyCategory = "MCLAUDE_REPLY"

    public static let allow = "allow"
    public static let deny = "deny"
    public static let approve = "approve"
    public static let reject = "reject"
    public static let reply = "reply"
    public static let markRead = "markRead"

    /// `kind` of the local notification posted when an action fails.
    public static let failedKind = "actionFailed"

    /// The four categories. Allow, Approve and Reply need an unlocked device; none opens the app.
    public static var categories: Set<UNNotificationCategory> {
        let allowAction = UNNotificationAction(identifier: allow, title: "Allow", options: [.authenticationRequired])
        let denyAction = UNNotificationAction(identifier: deny, title: "Deny", options: [.destructive])
        let approveAction = UNNotificationAction(identifier: approve, title: "Approve", options: [.authenticationRequired])
        let rejectAction = UNNotificationAction(identifier: reject, title: "Reject", options: [.destructive])
        let answer = UNTextInputNotificationAction(identifier: reply, title: "Reply", options: [.authenticationRequired],
                                                   textInputButtonTitle: "Send", textInputPlaceholder: "Your answer")
        let message = UNTextInputNotificationAction(identifier: reply, title: "Reply", options: [.authenticationRequired],
                                                    textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let markReadAction = UNNotificationAction(identifier: markRead, title: "Mark read", options: [])
        return [
            UNNotificationCategory(identifier: toolCategory, actions: [allowAction, denyAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: planCategory, actions: [approveAction, rejectAction],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: questionCategory, actions: [answer],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: replyCategory, actions: [message, markReadAction],
                                   intentIdentifiers: [], options: []),
        ]
    }

    /// The body of the "action failed" notification (docs/spec-notifications.md → What a button does → Failure).
    public static func failureBody(button: String, stale: Bool) -> String {
        if stale { return "No longer waiting. Tap to open." }
        let what: String
        switch button {
        case allow: what = "allow"
        case deny: what = "deny"
        case approve: what = "approve"
        case reject: what = "reject"
        case markRead: what = "mark it read"
        default: what = "send your reply"
        }
        return "Couldn't \(what). Tap to open."
    }

    /// Posts the "action failed" notification for `sessionId`; tapping it opens the session.
    public static func postFailure(sessionId: String, title: String, button: String, stale: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = failureBody(button: button, stale: stale)
        content.sound = .default
        content.threadIdentifier = sessionId
        content.userInfo = ["sessionId": sessionId, "kind": failedKind]
        let request = UNNotificationRequest(identifier: "\(failedKind)-\(sessionId)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { print("[push] failure notification not posted: \(error.localizedDescription)") }
        }
    }
}
