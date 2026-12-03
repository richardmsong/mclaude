import SwiftUI
import UIKit
import UserNotifications

/// Push notifications (docs/spec-notifications.md). This delegate asks for permission, hands the
/// APNs device token to the server, routes taps to the session, runs notification buttons in the
/// background and removes notifications that were read elsewhere.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by MClaudeApp once the app state exists.
    weak var appState: AppState? {
        didSet { if let token = pendingToken { register(token) } }
    }
    private var pendingToken: String?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(PushActions.categories)
        // Early, so a watch refresh that wakes the app in the background gets answered.
        WatchRelay.shared.activate()
        return true
    }

    /// Ask once (iOS remembers the answer) and register with APNs.
    static func requestPermissionAndRegister() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        if appState == nil { pendingToken = token } else { register(token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("[push] registration failed: \(error.localizedDescription)")
    }

    private func register(_ token: String) {
        pendingToken = nil
        guard let appState else { return }
        #if DEBUG
        let environment = "sandbox"       // Xcode builds talk to the APNs sandbox
        #else
        let environment = "production"    // TestFlight / App Store
        #endif
        Task { try? await appState.client.registerDevice(token: token, environment: environment) }
    }

    // Banner even in the foreground, unless the user is already looking at that session.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let sessionId = notification.request.content.userInfo["sessionId"] as? String
        // A Bedrock key push has no session (""), so it always shows; refresh the drawer warning too.
        if notification.request.content.userInfo["kind"] as? String == "bedrockKey" {
            Task { @MainActor [weak self] in await self?.appState?.refreshBedrockKey() }
        }
        let viewing = sessionId?.isEmpty == false && sessionId == appState?.visibleSessionId
        completionHandler(viewing ? [] : [.banner, .sound, .list])
    }

    // Tap → open that session. A button runs in the background without opening the app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        let sessionId = content.userInfo["sessionId"] as? String ?? ""
        let button = response.actionIdentifier
        guard button != UNNotificationDefaultActionIdentifier, button != UNNotificationDismissActionIdentifier else {
            if content.userInfo["kind"] as? String == "bedrockKey" {
                // Not a session's push (docs/plan-bedrock-key.md → Push tap): open Settings → Claude backend
                if button == UNNotificationDefaultActionIdentifier {
                    DispatchQueue.main.async { self.appState?.openBedrockKeyRequest = true }
                }
            } else if !sessionId.isEmpty {
                DispatchQueue.main.async { self.appState?.openSessionRequest = sessionId }
            }
            completionHandler()
            return
        }
        guard !sessionId.isEmpty else { completionHandler(); return }
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let requestId = content.userInfo["requestId"] as? String
        let question = content.userInfo["question"] as? String
        let title = content.title
        // Keep running until the server answers, also when iOS launched us just for this.
        let task = UIApplication.shared.beginBackgroundTask(withName: "push-action")
        Task {
            await Self.runAction(button, sessionId: sessionId, title: title, requestId: requestId,
                                 question: question, text: text)
            await MainActor.run {
                completionHandler()
                if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            }
        }
    }

    /// A notification button → its server call (docs/spec-notifications.md → What a button does).
    /// On success (other than Mark read) the session is marked read too; on failure a local
    /// notification says so. Uses the saved server settings: the app may not be signed in on
    /// screen yet when iOS launches it in the background for a button.
    nonisolated static func runAction(_ button: String, sessionId id: String, title: String, requestId: String?,
                                      question: String?, text: String?) async {
        let reply = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if button == PushActions.reply, reply.isEmpty { return }   // empty Reply does nothing
        guard let client = WatchRelay.shared.client() else {
            PushActions.postFailure(sessionId: id, title: title, button: button, stale: false)
            return
        }
        do {
            switch button {
            case PushActions.allow, PushActions.approve:
                try await client.approve(id: id, requestId: requestId)
            case PushActions.deny, PushActions.reject:
                try await client.cancel(id: id, requestId: requestId)
            case PushActions.reply:
                if let question, !question.isEmpty {
                    try await client.answerQuestion(id: id, answers: [question: reply], requestId: requestId)
                } else {
                    try await client.sendInput(id: id, text: reply)
                }
            case PushActions.markRead:
                try await client.markRead(id: id)
                return
            default:
                return
            }
            try? await client.markRead(id: id)
        } catch {
            let stale = (error as? APIError)?.isConflict == true
            PushActions.postFailure(sessionId: id, title: title, button: button, stale: stale)
        }
    }

    // MARK: - Clearing (docs/spec-notifications.md → Clearing notifications)

    /// Silent push `{"clear": ["s12"]}`: remove those sessions' delivered notifications.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let ids = userInfo["clear"] as? [String], !ids.isEmpty else { completionHandler(.noData); return }
        let clear = Set(ids)
        Self.removeDelivered { clear.contains($0) } done: { completionHandler(.noData) }
    }

    /// A sessions list arrived (WebSocket update or fetch): remove delivered notifications for every
    /// session that isn't `notified` any more, including sessions no longer in the list. Notifications
    /// without a session (test) stay. An empty list (a brief reconnect) changes nothing.
    nonisolated static func clearRead(sessions: [ClaudeSession]) {
        guard !sessions.isEmpty else { return }
        let notified = Set(sessions.lazy.filter(\.isNotified).map(\.id))
        removeDelivered { !notified.contains($0) }
    }

    /// One look at the delivered notifications; removes those whose session matches, if any.
    nonisolated private static func removeDelivered(where matches: @escaping @Sendable (String) -> Bool,
                                        done: (@Sendable () -> Void)? = nil) {
        UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
            let ids = delivered.compactMap { n -> String? in
                guard let session = n.request.content.userInfo["sessionId"] as? String, !session.isEmpty,
                      matches(session) else { return nil }
                return n.request.identifier
            }
            if !ids.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids) }
            done?()
        }
    }
}
