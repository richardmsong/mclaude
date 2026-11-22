import Foundation
import Network
import UIKit

/// Phone→server probe (docs/plan-observability.md → System map → What feeds it → Phone → Server probe):
/// in the foreground, `GET /health` every 30 s and on each activation, on its own connection (no HTTP
/// client span, no WebSocket), one `mclaude.net.probe` log record per probe. Observe-only.
@MainActor
final class ServerProbe {
    static let shared = ServerProbe()

    static let interval: TimeInterval = 30
    static let timeout: TimeInterval = 8

    private var baseURL: URL?
    private var timer: Timer?
    private var inFlight = false
    private var started = false

    private let pathMonitor = NWPathMonitor()
    private let pathLock = NSLock()
    nonisolated(unsafe) private var path: NWPath?

    /// Its own session: keep-alive between probes, nothing shared with the API client.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = ServerProbe.timeout
        config.timeoutIntervalForResource = ServerProbe.timeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config)
    }()

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            self.pathLock.withLock { self.path = p }
        }
        pathMonitor.start(queue: DispatchQueue(label: "server-probe-path", qos: .utility))
    }

    /// Called whenever the server config changes; the first call starts the foreground schedule.
    func configure(baseURL: URL) {
        let changed = self.baseURL != baseURL
        self.baseURL = baseURL
        if !started {
            started = true
            let nc = NotificationCenter.default
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ServerProbe.shared.resume() }
            }
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { ServerProbe.shared.pause() }
            }
            if UIApplication.shared.applicationState == .active { resume() }
        } else if changed, timer != nil {
            probe()
        }
    }

    private func resume() {
        probe()   // once on each activation
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { ServerProbe.shared.probe() }
        }
    }

    private func pause() {
        timer?.invalidate()
        timer = nil
    }

    private func probe() {
        guard let baseURL, !inFlight else { return }   // one at a time: skip the tick
        inFlight = true
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.timeoutInterval = Self.timeout
        let metrics = MetricsCollector()
        let start = Date()
        Task { @MainActor in
            var status = -1
            var failure: Error?
            do {
                let (_, response) = try await session.data(for: request, delegate: metrics)
                status = (response as? HTTPURLResponse)?.statusCode ?? -1
            } catch {
                failure = error
            }
            inFlight = false
            record(status: status, error: failure, ms: Int(Date().timeIntervalSince(start) * 1000),
                   timing: RequestTiming(metrics: metrics.value, serverTiming: nil))
        }
    }

    private func record(status: Int, error: Error?, ms: Int, timing: RequestTiming) {
        let outcome = error.map(Self.outcome) ?? (status == 200 ? "ok" : "http_error")
        let net = TalkProbe.describe(pathLock.withLock { path }) ?? [:]
        let reused = timing.reused ?? false
        var attrs: [String: Any] = [
            "outcome": outcome,
            "duration_ms": ms,
            "http.response.status_code": status,
            "reused": reused,
            "connect_ms": reused ? -1 : (timing.connectMs ?? -1),
            "tls_ms": reused ? -1 : (timing.tlsMs ?? -1),
            "mclaude.net.interface": net["interface"] as? String ?? "unknown",
            "mclaude.net.vpn": net["vpn"] as? Bool ?? false,
        ]
        if let error {
            let ns = error as NSError
            attrs["error.domain"] = ns.domain
            attrs["error.code"] = ns.code
        }
        Telemetry.shared.log("mclaude.net.probe", attributes: attrs, severity: outcome == "ok" ? 9 : 13)
    }

    nonisolated static func outcome(_ error: Error) -> String {
        guard let e = error as? URLError else { return "other" }
        switch e.code {
        case .timedOut: return "timeout"
        case .cannotFindHost, .dnsLookupFailed: return "dns"
        case .cannotConnectToHost, .networkConnectionLost: return "connect"
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return "offline"
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
            return "tls"
        default: return "other"
        }
    }
}
