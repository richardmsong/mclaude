import Foundation

/// One request's timing, for telemetry (docs/plan-observability.md → Voice input → Watch Talk):
/// from URLSession's metrics (the last transaction, the one that reached the network) and the
/// server's `Server-Timing` header. Each value is nil when it isn't known.
public struct RequestTiming: Sendable {
    public var reused: Bool?
    public var proto: String?
    public var dnsMs: Int?
    public var connectMs: Int?
    public var tlsMs: Int?
    public var ttfbMs: Int?
    /// `Server-Timing` durations by name (`body`, `handle`), in ms.
    public var server: [String: Double] = [:]

    public init(metrics: URLSessionTaskMetrics?, serverTiming: String?) {
        if let t = metrics?.transactionMetrics.last {
            reused = t.isReusedConnection
            proto = t.networkProtocolName
            dnsMs = Self.ms(t.domainLookupStartDate, t.domainLookupEndDate)
            connectMs = Self.ms(t.connectStartDate, t.connectEndDate)
            tlsMs = Self.ms(t.secureConnectionStartDate, t.secureConnectionEndDate)
            ttfbMs = Self.ms(t.requestStartDate, t.responseStartDate)
        }
        server = Self.parse(serverTiming)
    }

    private static func ms(_ a: Date?, _ b: Date?) -> Int? {
        guard let a, let b else { return nil }
        return Int((b.timeIntervalSince(a) * 1000).rounded())
    }

    /// `name;dur=1.5, other;desc="x";dur=2` → ["name": 1.5, "other": 2].
    static func parse(_ header: String?) -> [String: Double] {
        guard let header else { return [:] }
        var out: [String: Double] = [:]
        for metric in header.split(separator: ",") {
            let parts = metric.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, !name.isEmpty else { continue }
            for p in parts.dropFirst() where p.hasPrefix("dur=") {
                if let d = Double(p.dropFirst(4)) { out[name] = d }
            }
        }
        return out
    }
}

/// Collects a task's metrics (a per-task delegate, so the shared session is unchanged).
final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metrics: URLSessionTaskMetrics?
    var value: URLSessionTaskMetrics? { lock.lock(); defer { lock.unlock() }; return metrics }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock(); self.metrics = metrics; lock.unlock()
    }
}
