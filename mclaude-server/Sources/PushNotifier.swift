import Foundation
import CryptoKit

/// Apple Push Notification service client (token-based auth). Sends the pushes in
/// docs/spec-notifications.md to the iPhones the app registered, and the silent "clear" push.
///
/// Config: ~/.mclaude/apns/config.json
///   {"keyId": "L9T69BWT57", "teamId": "Y63FV5M5D9", "topic": "com.rsong.mclaude.app",
///    "keyPath": "~/.mclaude/apns/AuthKey_L9T69BWT57.p8"}
/// Devices: ~/.mclaude/apns/devices.json (written by POST /devices).
actor PushNotifier {
    struct Config: Codable {
        var keyId: String
        var teamId: String
        var topic: String
        var keyPath: String
    }

    struct Device: Codable, Equatable {
        var token: String
        var environment: String      // "production" (TestFlight/App Store) or "sandbox" (Xcode builds)
        var userId: String?
        var registeredAt: Date
    }

    private let dir: String
    private var config: Config?
    private var key: P256.Signing.PrivateKey?
    private var devices: [Device] = []
    private var cachedJWT: (token: String, issuedAt: Date)?

    init(dir: String = NSHomeDirectory() + "/.mclaude/apns") {
        self.dir = dir
    }

    var isConfigured: Bool { config != nil && key != nil }

    func load() {
        let fm = FileManager.default
        if let data = fm.contents(atPath: dir + "/config.json"),
           let cfg = try? JSONDecoder().decode(Config.self, from: data) {
            let path = (cfg.keyPath as NSString).expandingTildeInPath
            if let pem = try? String(contentsOfFile: path, encoding: .utf8),
               let k = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
                config = cfg
                key = k
            } else {
                print("[push] can't read APNs key at \(path); push disabled")
            }
        } else {
            print("[push] no \(dir)/config.json; push disabled")
        }
        if let data = fm.contents(atPath: dir + "/devices.json"),
           let list = try? JSONDecoder.iso.decode([Device].self, from: data) {
            devices = list
        }
        if isConfigured { print("[push] APNs ready (key \(config!.keyId), \(devices.count) device(s))") }
    }

    func register(token: String, environment: String, userId: String?) {
        let token = token.lowercased().filter { $0.isHexDigit }
        guard !token.isEmpty else { return }
        let env = environment == "sandbox" ? "sandbox" : "production"
        devices.removeAll { $0.token == token }
        devices.append(Device(token: token, environment: env, userId: userId, registeredAt: Date()))
        save()
        print("[push] registered device …\(token.suffix(8)) (\(env))")
    }

    private func save() {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder.iso.encode(devices) else { return }
        let path = dir + "/devices.json"
        FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    /// Notify every registered device (optionally only the session owner's).
    /// `extra`: payload fields beside `sessionId` and `kind` (`requestId`, `question`).
    /// `thread`: thread and collapse id when it isn't the session's (docs/plan-bedrock-key.md → Expiry pushes).
    func notify(title: String, body: String, sessionId: String, userId: String?,
                kind: PushContent.Kind, category: String? = nil, extra: [String: String] = [:],
                thread: String? = nil) async {
        guard isConfigured else { return }
        var aps: [String: Any] = ["alert": ["title": title, "body": body], "sound": "default", "thread-id": thread ?? sessionId]
        if let category { aps["category"] = category }
        var payload: [String: Any] = ["aps": aps, "sessionId": sessionId, "kind": kind.rawValue]
        for (key, value) in extra { payload[key] = value }
        for device in targets(userId) {
            await send(to: device, payload: payload, pushType: "alert", priority: "10",
                       collapseId: thread ?? "mclaude-\(sessionId)", label: title)   // prunes dead tokens
        }
    }

    /// The silent push that removes these sessions' delivered notifications
    /// (docs/spec-notifications.md → Clearing notifications). Best effort: iOS may delay or drop it.
    func clear(sessionIds: [String]) async {
        guard isConfigured, !sessionIds.isEmpty else { return }
        let payload: [String: Any] = ["aps": ["content-available": 1], "clear": sessionIds]
        for device in targets(nil) {
            await send(to: device, payload: payload, pushType: "background", priority: "5", collapseId: nil,
                       label: "clear \(sessionIds.joined(separator: ","))")
        }
    }

    private func targets(_ userId: String?) -> [Device] {
        devices.filter { userId == nil || $0.userId == nil || $0.userId == userId || userId == "owner" }
    }

    /// Returns the HTTP status (0 on transport error).
    @discardableResult
    private func send(to device: Device, payload: [String: Any], pushType: String, priority: String,
                      collapseId: String?, label: String) async -> Int {
        guard let config, let jwt = authToken() else { return 0 }
        let host = device.environment == "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(device.token)") else { return 0 }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(config.topic, forHTTPHeaderField: "apns-topic")
        request.setValue(pushType, forHTTPHeaderField: "apns-push-type")
        request.setValue(priority, forHTTPHeaderField: "apns-priority")
        if let collapseId { request.setValue(collapseId, forHTTPHeaderField: "apns-collapse-id") }
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 {
                let reason = String(data: data, encoding: .utf8) ?? ""
                print("[push] APNs \(status) for …\(device.token.suffix(8)): \(reason)")
                if status == 410 || reason.contains("BadDeviceToken") || reason.contains("Unregistered") {
                    devices.removeAll { $0.token == device.token }
                    save()
                }
            } else {
                print("[push] sent to …\(device.token.suffix(8)): \(label)")
            }
            return status
        } catch {
            print("[push] APNs error: \(error.localizedDescription)")
            return 0
        }
    }

    /// ES256 provider token; Apple wants it refreshed between 20 and 60 minutes.
    private func authToken() -> String? {
        if let cached = cachedJWT, Date().timeIntervalSince(cached.issuedAt) < 40 * 60 { return cached.token }
        guard let config, let key else { return nil }
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let now = Date()
        let header = b64(try! JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": config.keyId]))
        let claims = b64(try! JSONSerialization.data(withJSONObject: ["iss": config.teamId, "iat": Int(now.timeIntervalSince1970)]))
        let signingInput = "\(header).\(claims)"
        guard let signature = try? key.signature(for: Data(signingInput.utf8)) else { return nil }
        let token = "\(signingInput).\(b64(signature.rawRepresentation))"
        cachedJWT = (token, now)
        return token
    }
}
