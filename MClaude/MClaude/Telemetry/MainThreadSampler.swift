import Darwin
import Foundation
import MachO

/// Samples the main thread's call stack from the stall watchdog while the main thread is stuck
/// (docs/plan-observability.md → Main-thread stalls; Ops F-51: a 1.2 s stall right before the
/// keyboard appeared, with nothing in the rings to say whose work it was).
///
/// Each sample suspends the main thread for a few microseconds, reads its pc, lr and frame-pointer
/// chain into preallocated buffers, and resumes it. Nothing allocates or takes a lock while the
/// thread is suspended: the main thread could be holding the malloc or dyld lock. Addresses are
/// turned into image + offset (and image UUID) only after it resumes, for offline symbolication.
final class MainThreadSampler: @unchecked Sendable {
    static let maxFrames = 48
    static let maxSamples = 12

    private var mainThread: thread_act_t = 0
    /// Raw return addresses, `maxSamples` rows of `maxFrames`; written only by the watchdog thread.
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: maxSamples * maxFrames)
    private let counts = UnsafeMutablePointer<Int>.allocate(capacity: maxSamples)
    private(set) var sampleCount = 0

    /// Call on the main thread, once.
    func captureMainThread() {
        mainThread = pthread_mach_thread_np(pthread_self())
    }

    func reset() { sampleCount = 0 }

    /// One sample of the main thread's stack. Watchdog thread only.
    func sample() {
        guard mainThread != 0, sampleCount < Self.maxSamples else { return }
        let row = frames.advanced(by: sampleCount * Self.maxFrames)
        var n = 0
        guard thread_suspend(mainThread) == KERN_SUCCESS else { return }
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var stateCount = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) {
                thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &stateCount)
            }
        }
        if kr == KERN_SUCCESS {
            // Pointer authentication bits stripped: user-space addresses fit in 39 bits.
            let mask: UInt = 0x0000_007F_FFFF_FFFF
            row[n] = UInt(state.__pc) & mask; n += 1
            row[n] = UInt(state.__lr) & mask; n += 1
            var fp = UInt(state.__fp) & mask
            var pair: (UInt, UInt) = (0, 0)   // (next fp, return address)
            while n < Self.maxFrames, fp != 0, fp & 0x7 == 0 {
                var size = vm_size_t(0)
                let ok = withUnsafeMutablePointer(to: &pair) { p -> Bool in
                    vm_read_overwrite(mach_task_self_, vm_address_t(fp), vm_size_t(MemoryLayout<(UInt, UInt)>.size),
                                      vm_address_t(UInt(bitPattern: p)), &size) == KERN_SUCCESS
                }
                guard ok, pair.1 != 0 else { break }
                row[n] = pair.1 & mask; n += 1
                let next = pair.0 & mask
                guard next > fp else { break }   // frames grow toward higher addresses
                fp = next
            }
        }
        #endif
        thread_resume(mainThread)
        counts[sampleCount] = n
        sampleCount += 1
    }

    /// The samples as frame strings ("Image+0xoffset"), plus each image's UUID. After resuming.
    func report() -> [String: Any] {
        var images: [String: String] = [:]
        var samples: [[String]] = []
        for s in 0..<sampleCount {
            let row = frames.advanced(by: s * Self.maxFrames)
            var out: [String] = []
            for i in 0..<counts[s] {
                let addr = row[i]
                var info = Dl_info()
                guard dladdr(UnsafeRawPointer(bitPattern: addr), &info) != 0, let base = info.dli_fbase else {
                    out.append(String(format: "?+0x%lx", addr)); continue
                }
                let path = info.dli_fname.map { String(cString: $0) } ?? "?"
                let name = (path as NSString).lastPathComponent
                // Text-segment offset, as MetricKit and atos -l use it
                out.append("\(name)+0x\(String(UInt(bitPattern: Int(bitPattern: addr) - Int(bitPattern: base)), radix: 16))")
                if images[name] == nil { images[name] = Self.uuid(of: base) }
            }
            samples.append(out)
        }
        return ["main_stack_samples": samples, "main_stack_images": images]
    }

    private static func uuid(of header: UnsafeRawPointer) -> String {
        let mh = header.assumingMemoryBound(to: mach_header_64.self)
        var cmd = header.advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<mh.pointee.ncmds {
            let lc = cmd.assumingMemoryBound(to: load_command.self).pointee
            if lc.cmd == LC_UUID {
                let u = cmd.assumingMemoryBound(to: uuid_command.self).pointee.uuid
                return UUID(uuid: u).uuidString
            }
            cmd = cmd.advanced(by: Int(lc.cmdsize))
        }
        return "?"
    }
}
