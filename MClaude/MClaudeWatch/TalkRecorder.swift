import AVFoundation
import Foundation

/// Records the watch's microphone for Talk (docs/plan-watch-app.md → Talk): 16 kHz mono, G.711
/// μ-law, in half-second chunks (8,000 bytes), handed to `onChunk` on the main thread. Stopping
/// hands over the last partial chunk. A microphone interruption (a call, Siri) stops it.
final class TalkRecorder: @unchecked Sendable {
    static let sampleRate = 16_000.0
    static let chunkSamples = 8_000   // half a second

    /// Called on the main thread with each chunk's μ-law bytes and its sample count.
    var onChunk: (Data, Int) -> Void = { _, _ in }
    /// Called on the main thread when watchOS interrupted the microphone.
    var onInterrupted: () -> Void = {}

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var pending: [Int16] = []
    private var converter: AVAudioConverter?
    private var running = false
    private var interruption: NSObjectProtocol?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: TalkRecorder.sampleRate,
                                       channels: 1, interleaved: true)!

    enum Permission { case granted, denied }

    /// Asks for microphone access the first time.
    static func requestPermission() async -> Permission {
        await withCheckedContinuation { c in
            AVAudioApplication.requestRecordPermission { ok in c.resume(returning: ok ? .granted : .denied) }
        }
    }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .default)
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        converter = AVAudioConverter(from: format, to: target)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            self?.convert(buffer)
        }
        engine.prepare()
        try engine.start()
        lock.withLock { running = true; pending = [] }
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                              object: session, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.onInterrupted()
        }
    }

    /// Stops recording; the last partial chunk (if any) goes to `onChunk` before this returns.
    func stop() {
        let wasRunning: Bool = lock.withLock { defer { running = false }; return running }
        guard wasRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let rest: [Int16] = lock.withLock { defer { pending = [] }; return pending }
        if !rest.isEmpty { deliver(rest, sync: true) }
    }

    // MARK: - Audio thread

    private func convert(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let chunks: [[Int16]] = lock.withLock {
            guard running else { return [] }
            pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
            var ready: [[Int16]] = []
            while pending.count >= Self.chunkSamples {
                ready.append(Array(pending.prefix(Self.chunkSamples)))
                pending.removeFirst(Self.chunkSamples)
            }
            return ready
        }
        for chunk in chunks { deliver(chunk, sync: false) }
    }

    private func deliver(_ samples: [Int16], sync: Bool) {
        let data = Data(samples.map(Self.mulaw))
        let count = samples.count
        if sync, Thread.isMainThread { onChunk(data, count) }
        else { DispatchQueue.main.async { self.onChunk(data, count) } }
    }

    /// G.711 μ-law encoding of one 16-bit sample.
    static func mulaw(_ sample: Int16) -> UInt8 {
        let bias = 0x84, clip = 32635
        var s = Int(sample)
        let sign = s < 0 ? 0x80 : 0
        if s < 0 { s = -s }
        if s > clip { s = clip }
        s += bias
        var exponent = 7
        var mask = 0x4000
        while exponent > 0 && (s & mask) == 0 { exponent -= 1; mask >>= 1 }
        let mantissa = (s >> (exponent + 3)) & 0x0F
        return UInt8(~(sign | (exponent << 4) | mantissa) & 0xFF)
    }
}
