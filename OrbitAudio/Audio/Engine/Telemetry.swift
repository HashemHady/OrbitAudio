import Foundation
import Synchronization

/// One dynamic band's live gain change, as published by the render thread.
struct DynamicMeter: Equatable {
    var id: UUID
    var side: Int        // 0: left / linked list, 1: right list of a split EQ
    var channels: Int
    var gain: Double     // dB
}

struct DynamicTelemetrySnapshot: Equatable {
    var generation: UInt64
    var meters: [DynamicMeter]
}

/// Single-writer (render thread) → many-reader snapshot of the dynamic band meters.
///
/// A sequence lock over preallocated atomic words: the writer bumps `sequence` to an odd value, stores the entries,
/// then to the next even value. A reader accepts a copy only when it saw the same even sequence before and after.
/// Every shared word is an atomic, so there is no data race (Thread Sanitizer clean); the writer never allocates,
/// locks or waits. Readers retry a bounded number of times and return nil rather than spin forever.
final class DynamicTelemetry: @unchecked Sendable {
    let capacity: Int
    private static let words = 4                       // id.hi, id.lo, side|channels, gain bits
    private let sequence = Atomic<UInt64>(0)
    private let published = Atomic<UInt64>(0)          // generation << 16 | count (count ≤ 65535)
    private let data: UnsafeMutablePointer<Atomic<UInt64>>
    private var writing = false                         // writer-only
    private var writerSequence: UInt64 = 0              // writer-only

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        data = .allocate(capacity: self.capacity * Self.words)
        for i in 0..<(self.capacity * Self.words) { (data + i).initialize(to: Atomic<UInt64>(0)) }
    }

    deinit {
        data.deinitialize(count: capacity * Self.words)
        data.deallocate()
    }

    // MARK: Writer (render thread only)

    func begin() {
        writerSequence = writerSequence &+ 1            // odd: entries are being written
        sequence.store(writerSequence, ordering: .relaxed)
        atomicMemoryFence(ordering: .releasing)
        writing = true
    }

    func set(_ index: Int, id: UUID, side: Int, channels: Int, gain: Double) {
        guard writing, index >= 0, index < capacity else { return }
        let b = data + index * Self.words
        let u = id.uuid
        let hi = UInt64(u.0) << 56 | UInt64(u.1) << 48 | UInt64(u.2) << 40 | UInt64(u.3) << 32 | UInt64(u.4) << 24 | UInt64(u.5) << 16 | UInt64(u.6) << 8 | UInt64(u.7)
        let lo = UInt64(u.8) << 56 | UInt64(u.9) << 48 | UInt64(u.10) << 40 | UInt64(u.11) << 32 | UInt64(u.12) << 24 | UInt64(u.13) << 16 | UInt64(u.14) << 8 | UInt64(u.15)
        b[0].store(hi, ordering: .relaxed)
        b[1].store(lo, ordering: .relaxed)
        b[2].store(UInt64(UInt32(truncatingIfNeeded: side)) << 32 | UInt64(UInt32(truncatingIfNeeded: channels)), ordering: .relaxed)
        b[3].store(gain.bitPattern, ordering: .relaxed)
    }

    func commit(count: Int, generation: UInt64) {
        guard writing else { return }
        published.store(generation << 16 | UInt64(max(0, min(count, capacity, 0xFFFF))), ordering: .relaxed)
        writerSequence = writerSequence &+ 1            // even: consistent
        sequence.store(writerSequence, ordering: .releasing)
        writing = false
    }

    // MARK: Reader (any thread except render)

    /// A coherent copy (generation, IDs, sides and gains from one publication), or nil if none settled in time.
    func snapshot(maxAttempts: Int = 10_000) -> DynamicTelemetrySnapshot? {
        for _ in 0..<maxAttempts {
            let s1 = sequence.load(ordering: .acquiring)
            if s1 & 1 == 1 { continue }
            let header = published.load(ordering: .relaxed)
            let count = Int(header & 0xFFFF)
            var meters: [DynamicMeter] = []
            meters.reserveCapacity(count)
            for i in 0..<count {
                let b = data + i * Self.words
                let hi = b[0].load(ordering: .relaxed), lo = b[1].load(ordering: .relaxed)
                let meta = b[2].load(ordering: .relaxed), g = b[3].load(ordering: .relaxed)
                let id = UUID(uuid: (UInt8(truncatingIfNeeded: hi >> 56), UInt8(truncatingIfNeeded: hi >> 48), UInt8(truncatingIfNeeded: hi >> 40), UInt8(truncatingIfNeeded: hi >> 32),
                                     UInt8(truncatingIfNeeded: hi >> 24), UInt8(truncatingIfNeeded: hi >> 16), UInt8(truncatingIfNeeded: hi >> 8), UInt8(truncatingIfNeeded: hi),
                                     UInt8(truncatingIfNeeded: lo >> 56), UInt8(truncatingIfNeeded: lo >> 48), UInt8(truncatingIfNeeded: lo >> 40), UInt8(truncatingIfNeeded: lo >> 32),
                                     UInt8(truncatingIfNeeded: lo >> 24), UInt8(truncatingIfNeeded: lo >> 16), UInt8(truncatingIfNeeded: lo >> 8), UInt8(truncatingIfNeeded: lo)))
                meters.append(DynamicMeter(id: id, side: Int(meta >> 32), channels: Int(meta & 0xFFFF_FFFF), gain: Double(bitPattern: g)))
            }
            atomicMemoryFence(ordering: .acquiring)
            if sequence.load(ordering: .relaxed) == s1 { return DynamicTelemetrySnapshot(generation: header >> 16, meters: meters) }
        }
        return nil
    }
}

/// Lets a multi-part scene (static EQ, linear-phase EQ, dynamic EQ) be adopted by the render thread together.
///
/// Ownership rule. A scene is *prepared* (all slow design work) outside the gate. The producer then does
/// `hold()` … publish every part … `release()`; only that short publication is inside the hold. The render thread
/// brackets each adoption point (every part of one scene that adopts at the same output sample) in a *window*:
/// `openWindow()` … receivers … `closeWindow()`. The window takes ONE decision, `admitted`, which every receiver in
/// it obeys, and during the window the producer cannot start publishing: `hold()` waits for an open window to close
/// (the producer waits, never the render thread; normally one window, i.e. at most one callback). If the window does
/// not close within the timeout, `hold()` fails closed: it unwinds its own hold, returns false, and the producer must
/// publish NOTHING (keep the previous scene, report the rejection or retry later).
/// So all parts of a window see either the previous complete scene or the next complete one, never a mix, however
/// the producer thread is scheduled. A hold already active when the window opens makes the decision "not admitted":
/// the parts keep the previous scene and the complete new one is taken at a later window.
///
/// The two sides use a Dekker handshake with sequentially consistent atomics: the render thread stores `open` then
/// loads `holds`; the producer adds to `holds` then loads `open`. At least one of them sees the other.
final class SceneGate: @unchecked Sendable {
    private let holds = Atomic<Int>(0)
    private let open = Atomic<Int>(0)
    private let published = Atomic<UInt64>(0)       // completed scenes (releases)
    private let waiting = Atomic<Int>(0)            // producers currently waiting for a window to close
    private var decision = true                     // render-owned
    private var decidedAt: UInt64 = 0               // render-owned: scene count the decision was made against

    /// Producer thread. Nestable. Returns true once no render window is open: the caller now holds and MUST call
    /// `release()` after publishing every part. Returns false if a window stayed open for `timeout` seconds (a stuck
    /// or very slow render thread; the wait is bounded so the UI is never wedged): the hold has already been unwound,
    /// so the caller must not publish anything and must not call `release()`.
    @discardableResult
    func hold(timeout: Double = 0.25) -> Bool {
        holds.add(1, ordering: .sequentiallyConsistent)
        if open.load(ordering: .sequentiallyConsistent) == 0 { return true }
        waiting.add(1, ordering: .relaxed)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while open.load(ordering: .sequentiallyConsistent) != 0, ProcessInfo.processInfo.systemUptime < deadline { usleep(20) }
        waiting.subtract(1, ordering: .relaxed)
        if open.load(ordering: .sequentiallyConsistent) == 0 { return true }   // closed at the deadline: still safe
        holds.subtract(1, ordering: .sequentiallyConsistent)
        return false
    }
    /// Active holds (tests).
    var activeHolds: Int { holds.load(ordering: .sequentiallyConsistent) }

    func release() {
        published.add(1, ordering: .releasing)
        holds.subtract(1, ordering: .sequentiallyConsistent)
    }

    /// Producers blocked in `hold()` on an open window (tests).
    var producersWaiting: Int { waiting.load(ordering: .relaxed) }
    /// Completed scene publications so far (tests).
    var scenesPublished: UInt64 { published.load(ordering: .acquiring) }

    /// Render thread. Opens an adoption window and takes the one decision for it.
    func openWindow() {
        open.store(1, ordering: .sequentiallyConsistent)
        decision = holds.load(ordering: .sequentiallyConsistent) == 0
        decidedAt = published.load(ordering: .acquiring)
    }

    /// Render thread. Ends the window; a producer waiting in `hold()` may proceed.
    func closeWindow() { open.store(0, ordering: .releasing) }

    /// Render thread. The window's decision: false while a scene is being published (then nothing may be adopted).
    var admitted: Bool { decision }
    /// Render thread. Number of completed scenes when the window opened.
    var windowScene: UInt64 { decidedAt }
}
