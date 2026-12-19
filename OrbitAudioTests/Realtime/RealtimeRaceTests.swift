import Testing
import AVFoundation
import Darwin
import Synchronization

/// T04: remove realtime races. Meters are published as coherent, generation-tagged snapshots (no shared UUID/value
/// pointers); duplicate IDs on split channels never swap; design work/allocation stay off the render path.
/// Run under Thread Sanitizer (`ORBIT_SKIP_PROFILE=1`) for the race check and normally for the profile.

// MARK: allocation counter (malloc_logger), counts only calls made by one chosen thread

private let watchedThread = Atomic<UInt>(0)
private let allocCount = Atomic<Int>(0)
private let mallocLogger: @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void = { type, _, _, _, _, _ in
    if UInt(bitPattern: pthread_self()) == watchedThread.load(ordering: .relaxed) { allocCount.add(1, ordering: .relaxed) }
}
private func setAllocationLogging(_ on: Bool) {
    guard let p = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { fatalError("malloc_logger unavailable") }
    p.assumingMemoryBound(to: Optional<@convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void>.self).pointee = on ? mallocLogger : nil
}
/// malloc/free calls made by the current thread while `body` runs.
private func allocations(_ body: () -> Void) -> Int {
    watchedThread.store(UInt(bitPattern: pthread_self()), ordering: .relaxed); allocCount.store(0, ordering: .relaxed)
    setAllocationLogging(true); body(); setAllocationLogging(false)
    watchedThread.store(0, ordering: .relaxed)
    return allocCount.load(ordering: .relaxed)
}

struct RealtimeRaceTests {
    static let rate = 48_000.0

    static func tone(_ hz: Double, _ amp: Double, _ n: Int) -> [Float] { (0..<n).map { Float(amp * sin(2 * .pi * hz * Double($0) / rate)) } }
    static func level(_ x: ArraySlice<Float>) -> Double { 20 * log10(sqrt(x.reduce(0) { $0 + Double($1) * Double($1) } / Double(x.count)) * sqrt(2)) }

    static func dyn(_ hz: Double, threshold: Double, id: UUID = UUID()) -> EQBand {
        var b = EQBand(kind: .peak, frequency: hz, gain: 0, q: 4); b.id = id
        b.dynamics.enabled = true; b.dynamics.threshold = threshold; b.dynamics.ratio = 2; b.dynamics.range = 24
        b.dynamics.attack = 5; b.dynamics.release = 80
        return b
    }
    static func linked(_ bands: [EQBand]) -> EQState { var s = EQState(); s.autoHeadroom = false; s.left.mode = .expert; s.left.design = .matched; s.left.expert = bands; return s }

    static func process(_ d: DynamicEQ, _ l: inout [Float], _ r: inout [Float], from: Int = 0, to: Int? = nil, chunk: Int = 512) {
        var i = from; let end = to ?? l.count
        l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in
            while i < end { let m = min(chunk, end - i); d.process(a.baseAddress! + i, b.baseAddress! + i, m); i += m }
        } }
    }

    final class Flag: @unchecked Sendable { let v = Atomic<Bool>(false); var stop: Bool { v.load(ordering: .acquiring) }; func set() { v.store(true, ordering: .releasing) } }
    final class Tally: @unchecked Sendable {
        let snapshots = Atomic<Int>(0), bad = Atomic<Int>(0), nils = Atomic<Int>(0), backwards = Atomic<Int>(0)
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)

        // 1. Raw telemetry: one writer, several readers. Every field of a snapshot derives from one generation.
        do {
            let t = DynamicTelemetry(capacity: 64), stop = Flag(), tally = Tally()
            func id(_ g: UInt64, _ i: Int) -> UUID { UUID(uuid: (UInt8(truncatingIfNeeded: g), UInt8(truncatingIfNeeded: g >> 8), UInt8(truncatingIfNeeded: g >> 16), UInt8(truncatingIfNeeded: g >> 24), 0, 0, 0, 0, UInt8(i), 0, 0, 0, 0, 0, 0, 0xA5)) }
            let writer = Thread {
                var g: UInt64 = 0
                while !stop.stop {
                    g += 1; let n = Int(g % 64) + 1
                    t.begin()
                    for i in 0..<n { t.set(i, id: id(g, i), side: Int(g & 1), channels: Int(g % 3) + 1, gain: Double(g) + Double(i) / 100) }
                    t.commit(count: n, generation: g)
                    usleep(20)       // the render thread publishes once per block, not in a tight loop
                }
            }
            let readers = (0..<3).map { _ in Thread {
                var lastG: UInt64 = 0
                while !stop.stop {
                    guard let s = t.snapshot() else { tally.nils.add(1, ordering: .relaxed); continue }
                    tally.snapshots.add(1, ordering: .relaxed)
                    var ok = s.meters.count == Int(s.generation % 64) + 1 || s.generation == 0
                    for (i, m) in s.meters.enumerated() where s.generation != 0 {
                        ok = ok && m.id == id(s.generation, i) && m.side == Int(s.generation & 1) && m.channels == Int(s.generation % 3) + 1 && m.gain == Double(s.generation) + Double(i) / 100
                    }
                    if !ok { tally.bad.add(1, ordering: .relaxed) }
                    if s.generation < lastG { tally.backwards.add(1, ordering: .relaxed) }
                    lastG = s.generation
                }
            } }
            readers.forEach { $0.start() }; writer.start()
            Thread.sleep(forTimeInterval: ProcessInfo.processInfo.environment["ORBIT_SKIP_PROFILE"] != nil ? 1.5 : 3)
            stop.set(); Thread.sleep(forTimeInterval: 0.2)
            let n = tally.snapshots.load(ordering: .relaxed), bad = tally.bad.load(ordering: .relaxed), back = tally.backwards.load(ordering: .relaxed)
            precondition(n > 100 && bad == 0 && back == 0, "telemetry: \(n) snapshots, \(bad) torn/stale, \(back) backwards")
            print("PASS: \(n) concurrent snapshots, 0 torn/stale/non-monotone (\(tally.nils.load(ordering: .relaxed)) gave up)")
        }

        // 2. Duplicate IDs on split L/R: the left meter must not read the right band and vice versa.
        do {
            let shared = UUID(), n = 96_000
            var s = EQState(); s.autoHeadroom = false; s.setSeparated(true)
            s.left.mode = .expert; s.left.design = .matched; s.left.expert = [dyn(1_000, threshold: -30, id: shared)]       // triggers: −8.96 dB
            var right = s[.right]; right.mode = .expert; right.design = .matched; right.expert = [dyn(1_000, threshold: 0, id: shared)]   // idle
            s[.right] = right
            let d = DynamicEQ(); precondition(d.update(s, rate: rate) == nil)
            let x = tone(1_000, 0.25, n); var l = x, r = x; process(d, &l, &r)
            let gl = level(l[60_000..<90_000]) - level(x[60_000..<90_000]), gr = level(r[60_000..<90_000]) - level(x[60_000..<90_000])
            let left = d.readout(shared, channel: .left), rightValue = d.readout(shared, channel: .right)
            precondition(left != nil && rightValue != nil && abs(left! - gl) < 0.3 && abs(rightValue! - gr) < 0.3 && abs(left! - rightValue!) > 5, "dup IDs swapped: \(String(describing: left)) \(String(describing: rightValue))")
            precondition(d.readout(UUID()) == nil && d.readout(UUID(), channel: .right) == nil)
            print(String(format: "PASS: duplicate ID on L/R: left %.2f dB (measured %.2f), right %.2f dB (measured %.2f); unknown ID nil", left!, gl, rightValue!, gr))
        }

        // 3. Generation advances with each published scene; replaced and disabled bands leave no stale meter.
        do {
            let a = dyn(1_000, threshold: -30), b = dyn(2_000, threshold: -30)
            let d = DynamicEQ(); var l = tone(1_000, 0.25, 4_096), r = l
            d.update(linked([a]), rate: rate); process(d, &l, &r)
            let g1 = d.telemetrySnapshot()!
            precondition(g1.meters.map(\.id) == [a.id])
            d.update(linked([b]), rate: rate); process(d, &l, &r)
            let g2 = d.telemetrySnapshot()!
            precondition(g2.generation > g1.generation && g2.meters.map(\.id) == [b.id] && d.readout(a.id) == nil, "stale meter after replacement")
            var off = b; off.dynamics.enabled = false
            d.update(linked([off]), rate: rate); process(d, &l, &r)
            let g3 = d.telemetrySnapshot()!
            precondition(g3.generation > g2.generation && g3.meters.isEmpty && d.readout(b.id) == nil, "stale meter after disabling")
            print("PASS: generation \(g1.generation)→\(g2.generation)→\(g3.generation); replaced and disabled bands leave no stale meter")
        }

        // 4. Rapid edits while rendering and polling: every snapshot is one complete scene, newest generation never goes back.
        do {
            let scenes: [[EQBand]] = (0..<8).map { k in (0..<(k % 5 + 1)).map { dyn(500 + 700 * Double($0 + k), threshold: -30) } }
            let ids = scenes.map { Set($0.map(\.id)) }
            let d = DynamicEQ(), stop = Flag(), tally = Tally()
            d.update(linked(scenes[0]), rate: rate)
            let skipping = ProcessInfo.processInfo.environment["ORBIT_SKIP_PROFILE"] != nil
                        let producer = Thread {
                var k = 0; var edits = 0
                while !stop.stop { k = (k + 1) % scenes.count; d.update(linked(scenes[k]), rate: rate); edits += 1; editsSoFar.store(edits, ordering: .relaxed); usleep(1_000) }
                editsDone.store(edits, ordering: .relaxed)
            }
            let poller = Thread {
                var lastG: UInt64 = 0
                while !stop.stop {
                    guard let s = d.telemetrySnapshot(), s.generation > 0 else { continue }
                    tally.snapshots.add(1, ordering: .relaxed)
                    let set = Set(s.meters.map(\.id))
                    if !(ids.contains(set) && set.count == s.meters.count) || s.meters.contains(where: { !$0.gain.isFinite }) { tally.bad.add(1, ordering: .relaxed) }
                    if s.generation < lastG { tally.backwards.add(1, ordering: .relaxed) }
                    lastG = s.generation
                }
            }
            producer.start(); poller.start()
            var frames = 0
            var l = tone(1_300, 0.25, 512), r = l
            let start = Date()
            while editsSoFar.load(ordering: .relaxed) < (skipping ? 40 : 150) && Date().timeIntervalSince(start) < 30 { l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { c in d.process(a.baseAddress!, c.baseAddress!, 512) } }; frames += 512; usleep(300) }
            stop.set(); Thread.sleep(forTimeInterval: 0.1)
            let n = tally.snapshots.load(ordering: .relaxed), bad = tally.bad.load(ordering: .relaxed), back = tally.backwards.load(ordering: .relaxed)
            precondition(n > 10 && bad == 0 && back == 0, "edit/poll: \(n) snapshots, \(bad) incoherent, \(back) backwards")
            print("PASS: edit/poll stress: \(editsDone.load(ordering: .relaxed)) edits, \(n) snapshots, \(frames) rendered frames, 0 stale/mixed")
        }

        // 5. Optimized profile (separate from the race check): callback time and render-thread allocations.
        if ProcessInfo.processInfo.environment["ORBIT_SKIP_PROFILE"] == nil {
            let bands = (0..<64).map { i in dyn(100 * pow(150, Double(i) / 63), threshold: -40) }
            let d = DynamicEQ(capacity: 64); precondition(d.update(linked(bands), rate: rate) == nil)
            var l = tone(1_000, 0.25, 512), r = l
            func block() { l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { c in d.process(a.baseAddress!, c.baseAddress!, 512) } } }
            for _ in 0..<200 { block() }                                            // warm up (first publish, tables)
            var times = [Double](); times.reserveCapacity(5_000)
            let mallocs = allocations { for _ in 0..<5_000 {
                let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); block(); times.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1000)
            } }
            times.sort()
            func q(_ p: Double) -> Double { times[min(times.count - 1, Int(Double(times.count) * p))] }
            let budget = 512 / rate * 1e6
            print(String(format: "PROFILE: 64 dynamic bands, 512-frame block: median %.1f µs, p99 %.1f µs, p99.9 %.1f µs, max %.1f µs (budget %.0f µs); render-thread malloc/free calls in DynamicEQ.process: %d", q(0.5), q(0.99), q(0.999), times.last!, budget, mallocs))
            precondition(mallocs == 0, "DynamicEQ.process allocated \(mallocs) times")
            precondition(q(0.999) < 0.7 * budget, "p99.9 over 70% of buffer duration")

            // Whole render path (Feed.pull = EQ + dynamics + fade) including a scene change adopted on the render thread.
            var scene = SceneState(); scene.eq = linked(bands)
            let space = try Space(rate: rate, state: scene, preview: previewSound(rate: rate), offline: true); defer { space.stop() }
            let feed = space.feed, out = UnsafeMutablePointer<Float>.allocate(capacity: 512); defer { out.deallocate() }
            var clock = 0.0
            for _ in 0..<200 { feed.pull(clock, 512, 0, out); feed.pull(clock, 512, 1, out); clock += 512 }
            var next = scene; next.eq = linked(Array(bands.dropFirst(8)))
            _ = space.apply(next)                                                   // producer side (this thread, not counted)
            let feedMallocs = allocations { for _ in 0..<2_000 { feed.pull(clock, 512, 0, out); feed.pull(clock, 512, 1, out); clock += 512 } }
            print("PROFILE: Feed.pull (EQ + dynamics + fade, scene change adopted inside): render-thread malloc/free calls: \(feedMallocs)")
            precondition(feedMallocs == 0, "Feed.pull allocated \(feedMallocs) times")
            print("PASS: no allocation in DynamicEQ.process or Feed.pull; p99.9 below 70% of the buffer duration")
        }
        print("RealtimeRaceTests PASS")
    }
    static let editsDone = Atomic<Int>(0), editsSoFar = Atomic<Int>(0)
}

extension RealtimeRaceTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Realtime race")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try RealtimeRaceTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "RealtimeRaceTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "RealtimeRaceTests-stderr.txt")
        }
    }
}
