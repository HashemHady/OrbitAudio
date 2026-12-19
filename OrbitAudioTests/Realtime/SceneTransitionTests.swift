import Testing
import AVFoundation
import Synchronization

/// T06: safe transitions. Whole scenes are adopted together at block boundaries and aligned with the linear-phase
/// latency; fades are acknowledged by the render callback and bounded when callbacks stop; rate changes rebuild cleanly.
struct SceneTransitionTests {
    static let rate = 48_000.0
    static let block = 512

    // MARK: helpers

    static func tone(_ hz: Double, _ amp: Double, _ n: Int, rate r: Double = rate) -> [Float] { (0..<n).map { Float(amp * sin(2 * .pi * hz * Double($0) / r)) } }
    static func mix(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }

    static func bell(_ hz: Double, _ gain: Double, id: UUID = UUID()) -> EQBand { var b = EQBand(kind: .peak, frequency: hz, gain: gain, q: 4); b.id = id; return b }
    static func dynBell(_ hz: Double, staticGain: Double, id: UUID) -> EQBand {
        var b = bell(hz, staticGain, id: id)
        b.dynamics.enabled = true; b.dynamics.threshold = 0; b.dynamics.ratio = 2; b.dynamics.range = 12; b.dynamics.attack = 5; b.dynamics.release = 80   // never triggers: pure static gain
        return b
    }
    static func scene(_ bands: [EQBand], phase: EQPhase = .minimum) -> SceneState {
        var s = SceneState(); s.spatial = false
        s.eq.autoHeadroom = false; s.eq.phase = phase; s.eq.left.mode = .expert; s.eq.left.design = .matched; s.eq.left.expert = bands
        return s
    }

    /// Streams `input` through the real Feed block by block. `switches` maps a block index to the scene applied just before it.
    static func stream(_ space: Space, _ l: [Float], _ r: [Float], switches: [Int: SceneState] = [:], blocks: Int? = nil) -> (l: [Float], r: [Float]) {
        let feed = space.feed, out = UnsafeMutablePointer<Float>.allocate(capacity: block); defer { out.deallocate() }
        var ol = [Float](), or = [Float](), clock = 0.0
        let count = blocks ?? l.count / block
        for k in 0..<count {
            if let s = switches[k] { precondition(space.apply(s), "scene \(k) refused") }
            l.withUnsafeBufferPointer { a in r.withUnsafeBufferPointer { b in feed.push(a.baseAddress! + k * block, b.baseAddress! + k * block, block) } }
            if k >= 1 {   // the feed needs two blocks queued before it starts reading
                feed.pull(clock, block, 0, out); ol += UnsafeBufferPointer(start: out, count: block)
                feed.pull(clock, block, 1, out); or += UnsafeBufferPointer(start: out, count: block); clock += Double(block)
            }
        }
        return (ol, or)
    }

    /// Amplitude of a bin-centred tone (window 256) every `hop` samples.
    static func envelope(_ x: [Float], hz: Double, window: Int = 256, hop: Int = 32) -> [Double] {
        let w = 2 * Double.pi * hz / rate
        return stride(from: 0, to: x.count - window, by: hop).map { s in
            var re = 0.0, im = 0.0
            for i in 0..<window { re += Double(x[s + i]) * cos(w * Double(s + i)); im += Double(x[s + i]) * sin(w * Double(s + i)) }
            return 2 * (re * re + im * im).squareRoot() / Double(window)
        }
    }
    /// Sample index (window centre) where the envelope crosses halfway between its start and end level.
    static func midpoint(_ env: [Double], window: Int = 256, hop: Int = 32) -> Double {
        let a = env.prefix(4).reduce(0, +) / 4, b = env.suffix(4).reduce(0, +) / 4, half = (a + b) / 2
        for i in 1..<env.count where (env[i - 1] - half) * (env[i] - half) <= 0 && env[i - 1] != env[i] {
            return Double(i - 1) * Double(hop) + Double(window) / 2 + Double(hop) * (half - env[i - 1]) / (env[i] - env[i - 1])
        }
        return .nan
    }
    static func db(_ x: Double) -> Double { 20 * log10(x) }
    static func maxStep(_ x: ArraySlice<Float>) -> Double { var m = 0.0; var p = x.first ?? 0; for v in x.dropFirst() { m = max(m, Double(abs(v - p))); p = v }; return m }

    // MARK: uneven callbacks (T06 follow-up)

    /// Drives a Feed with callbacks of different sizes. Input is a steady two-tone signal; position == input index.
    final class Driver {
        let space: Space, sizes: [Int]
        var l = [Float](), clock = 0.0, pushed = 0, step: Int, longest = 0.0
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        let chunkL = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
        init(_ space: Space, sizes: [Int], start: Int = 0) { self.space = space; self.sizes = sizes; step = start }
        deinit { out.deallocate(); chunkL.deallocate() }
        var position: Int { Int(clock) }
        func sample(_ i: Int) -> Float { Float(0.1 * sin(2 * .pi * 1_125 * Double(i) / SceneTransitionTests.rate) + 0.1 * sin(2 * .pi * 3_000 * Double(i) / SceneTransitionTests.rate)) }
        @discardableResult func pull() -> Int {
            let n = sizes[step % sizes.count]; step += 1
            while pushed - position < 4096 + n {
                for i in 0..<2048 { chunkL[i] = sample(pushed + i) }
                space.feed.push(chunkL, chunkL, 2048); pushed += 2048
            }
            let t0 = ProcessInfo.processInfo.systemUptime
            space.feed.pull(clock, n, 0, out); l += UnsafeBufferPointer(start: out, count: n)
            space.feed.pull(clock, n, 1, out)
            longest = max(longest, ProcessInfo.processInfo.systemUptime - t0)
            clock += Double(n); return n
        }
        func run(until target: Int) { while position < target { pull() } }
        func run(samples: Int) { run(until: position + samples) }
    }

    /// Envelope of a bin-centred tone around [from, to), as absolute sample positions (window-centre indices).
    static func levels(_ x: [Float], hz: Double, from: Int, to: Int, window: Int = 256, hop: Int = 32) -> (starts: Double, ends: Double, mid: Double) {
        let w = 2 * Double.pi * hz / rate
        var env = [Double]()
        for s in stride(from: from, to: min(to, x.count - window), by: hop) {
            var re = 0.0, im = 0.0
            for i in 0..<window { re += Double(x[s + i]) * cos(w * Double(s + i)); im += Double(x[s + i]) * sin(w * Double(s + i)) }
            env.append(2 * (re * re + im * im).squareRoot() / Double(window))
        }
        let a = env.prefix(4).reduce(0, +) / 4, b = env.suffix(4).reduce(0, +) / 4, half = (a + b) / 2
        var mid = Double.nan
        for i in 1..<env.count where (env[i - 1] - half) * (env[i] - half) <= 0 && env[i - 1] != env[i] {
            mid = Double(from) + Double(i - 1) * Double(hop) + Double(window) / 2 + Double(hop) * (half - env[i - 1]) / (env[i] - env[i - 1]); break
        }
        return (db(a / 0.1), db(b / 0.1), mid)
    }
    static func tail(_ x: [Float], hz: Double, end: Int) -> Double { levels(x, hz: hz, from: end - 1_024, to: end).ends }

    static let patterns: [[Int]] = [[1, 63, 128, 257, 512, 1024], [1024, 512, 257, 128, 63, 1], [257, 1, 1024, 63, 512, 128], [63, 63, 1, 1, 1024, 257, 128, 512], [512], [1024, 1024, 1]]

    /// Scene changes applied between callbacks at many different offsets: static EQ (FIR, adopted at its own fill
    /// boundary) and dynamic EQ must switch together, and at the FIR's boundary.
    static func uneven() throws {
        var worst = 0.0, worstAbs = 0.0, trials = 0
        for (pi, sizes) in patterns.enumerated() {
            let id = UUID()
            let p = scene([bell(1_125, 6), dynBell(3_000, staticGain: 0, id: id)], phase: .linear)
            let q = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: pi % 2 == 0 ? id : UUID())], phase: .linear)
            let space = try Space(rate: rate, state: p, preview: nil, offline: true); defer { space.stop() }
            let d = Driver(space, sizes: sizes, start: pi)
            let offsets = [0, 37, 255, 300, 511, 129]
            var applied = [(pos: Int, big: Bool)]()
            d.run(until: 24_000)
            for (j, off) in offsets.enumerated() {
                d.run(until: d.position + 9_000 + off)
                let at = d.position
                precondition(space.apply(j % 2 == 0 ? q : p), "scene refused")
                applied.append((at, j % 2 == 0))
                d.run(samples: 6_000)
            }
            for a in applied {
                let boundary = (a.pos / 512 + 1) * 512                   // FIR input block that completes after the change
                let s = levels(d.l, hz: 1_125, from: a.pos - 256, to: a.pos + 4_096), y = levels(d.l, hz: 3_000, from: a.pos - 256, to: a.pos + 4_096)
                precondition(s.mid.isFinite && y.mid.isFinite, "pattern \(pi): no transition")
                let gap = y.mid - s.mid, off = s.mid - Double(boundary + 256)
                worst = max(worst, abs(gap)); worstAbs = max(worstAbs, abs(off)); trials += 1
                precondition(abs(gap) <= 64, String(format: "pattern %d sizes %@ apply at %d (fill %d): dynamic part %+.0f samples from static part", pi, "\(sizes)", a.pos, a.pos % 512, gap))
                precondition(abs(off) <= 64, String(format: "pattern %d apply at %d: static transition %+.0f samples away from the FIR block boundary", pi, a.pos, off))
            }
            precondition(d.l.allSatisfy { $0.isFinite })
        }
        print(String(format: "PASS: %d scene changes at uneven callback sizes (1,63,128,257,512,1024 in 6 orders) and offsets: static/dynamic gap ≤ %.0f samples, both at the FIR boundary (≤ %.0f samples)", trials, worst, worstAbs))
    }

    /// A hold that starts at any moment after a scene was published must never leave the static and dynamic parts on
    /// different scenes (old/new), and the held, newer scene must not be lost.
    static func holdTrials() throws {
        var trials = 0, adoptedBeforeHold = 0
        for (pi, sizes) in patterns.enumerated() {
            let id = UUID()
            let r = scene([bell(1_125, 0), dynBell(3_000, staticGain: 0, id: id)], phase: .linear)
            let q = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: id)], phase: .linear)
            let space = try Space(rate: rate, state: r, preview: nil, offline: true); defer { space.stop() }
            let d = Driver(space, sizes: sizes, start: 2 * pi), feed = space.feed
            d.run(until: 20_000)
            for delay in [0, 1, 63, 130, 257, 300, 511, 513, 700, 1_023, 1_100] {
                precondition(space.apply(q), "refused")
                d.run(samples: delay)
                feed.gate.hold()                                           // scene R is being published again…
                feed.linear!.update(r.eq, rate: rate)                      // …half done: only the static part is out
                d.run(samples: 6_000)
                let s = tail(d.l, hz: 1_125, end: d.position), y = tail(d.l, hz: 3_000, end: d.position)
                let old = abs(s) < 0.4 && abs(y) < 0.4, new = abs(s + 6) < 0.4 && abs(y - 6) < 0.4
                precondition(old || new, String(format: "pattern %d, hold %d samples after the change: static %+.2f dB, dynamic %+.2f dB (mixed scene held)", pi, delay, s, y))
                if new { adoptedBeforeHold += 1 }
                precondition(feed.dynamics.update(r.eq, rate: rate) == nil)
                feed.gate.release()
                d.run(samples: 6_000)
                let s2 = tail(d.l, hz: 1_125, end: d.position), y2 = tail(d.l, hz: 3_000, end: d.position)
                precondition(abs(s2) < 0.3 && abs(y2) < 0.3, String(format: "pattern %d, hold %d: the held scene was not adopted: static %+.2f, dynamic %+.2f", pi, delay, s2, y2))
                precondition(space.apply(r), "refused")                    // lastEQ was q: republish r so the next round starts from it
                d.run(samples: 3_000)
                trials += 1
            }
        }
        print("PASS: \(trials) holds started 0…1100 samples after a scene change never mix scenes (\(adoptedBeforeHold) held the new scene in both parts, the rest the old in both); the held scene is adopted by both parts after release")
    }

    /// 128 dynamic bands in linear phase: the long design runs on another thread under the gate while the render
    /// keeps going with the previous scene, never blocking, then both parts switch together.
    static func longDesign() throws {
        let ids = (0..<127).map { _ in UUID() }, id = UUID()
        func big(_ stat: Double, _ dyn: Double) -> SceneState {
            var bands = [bell(1_125, stat)] + (0..<127).map { dynBell(5_000 + 100 * Double($0), staticGain: 0, id: ids[$0]) }
            bands.append(dynBell(3_000, staticGain: dyn, id: id))
            return scene(bands, phase: .linear)
        }
        let a = big(6, 0), b = big(-6, 6)
        // 127 filler dynamic bands + the 3 kHz dynamic band = 128 dynamic; the 1.1 kHz bell is static.
        precondition(DynamicEQ.requiredCapacity(a.eq, rate: rate) == 128, "need 128 dynamic bands, have \(DynamicEQ.requiredCapacity(a.eq, rate: rate))")
        for sizes in [patterns[0], patterns[3]] {
            let space = try Space(rate: rate, state: a, preview: nil, offline: true); defer { space.stop() }
            let d = Driver(space, sizes: sizes)
            d.run(until: 30_000); d.run(samples: 20_000)
            let steady = d.longest; d.longest = 0                          // slowest callback of the 128-band scene alone (sanitizers inflate it)
            let flag = Atomic<Int>(0), took = Atomic<Int>(0)
            let t0 = ProcessInfo.processInfo.systemUptime
            let thread = Thread {
                precondition(space.apply(b)); took.store(Int((ProcessInfo.processInfo.systemUptime - t0) * 1000), ordering: .releasing); flag.store(1, ordering: .releasing)
            }
            thread.start()
            var during = 0
            while flag.load(ordering: .acquiring) == 0 { d.pull(); during += 1; if d.position > 2_000_000 { break } }
            let done = d.position
            precondition(flag.load(ordering: .acquiring) == 1, "apply never finished")
            d.run(samples: 8_000)
            let held = done - 2_048
            let s0 = tail(d.l, hz: 1_125, end: held), y0 = tail(d.l, hz: 3_000, end: held)
            precondition(abs(s0 - 6) < 0.4 && abs(y0) < 0.4, String(format: "scene changed while the design was running: static %+.2f, dynamic %+.2f", s0, y0))
            let s1 = tail(d.l, hz: 1_125, end: d.position), y1 = tail(d.l, hz: 3_000, end: d.position)
            precondition(abs(s1 + 6) < 0.4 && abs(y1 - 6) < 0.4, String(format: "after the design: static %+.2f dB, dynamic %+.2f dB", s1, y1))
            let s = levels(d.l, hz: 1_125, from: done - 1_024, to: done + 6_000), y = levels(d.l, hz: 3_000, from: done - 1_024, to: done + 6_000)
            precondition(abs(y.mid - s.mid) <= 64, "128-band scene: parts \(y.mid - s.mid) samples apart")
            precondition(d.longest < 4 * steady + 0.005, String(format: "a callback took %.2f ms while the design ran (%.2f ms without)", d.longest * 1000, steady * 1000))
            print(String(format: "PASS: 128-band linear-phase design under the gate took %d ms on the producer; %d callbacks rendered meanwhile (longest %.2f ms, %.2f ms without the design), old scene held, then both parts adopted together (gap %+.0f samples)", took.load(ordering: .acquiring), during, d.longest * 1000, steady * 1000, y.mid - s.mid))
        }
    }

    /// The residual split-scene race, made deterministic: a producer starts publishing scene C exactly between the
    /// static/FIR part's adoption of scene B and the dynamic part's adoption (the `windowHook` seam sits there).
    /// The adoption window must make the producer wait; both parts then adopt B together, the producer's hold then
    /// keeps the render on B (never a mix) until C is complete, and then both adopt C together.
    static func check(_ ok: Bool, _ message: @autoclosure () -> String = "") {
        if !ok { print("FAIL: \(message())"); exit(1) }
    }
    static func interleave() throws {
        var trials = 0
        for phase in [EQPhase.linear, .minimum] {
            for (pi, sizes) in patterns.enumerated() {
                let id = UUID()
                let a = scene([bell(1_125, 6), dynBell(3_000, staticGain: 0, id: id)], phase: phase)
                let b = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: id)], phase: phase)
                let c = scene([bell(1_125, 3), dynBell(3_000, staticGain: -3, id: id)], phase: phase)
                let space = try Space(rate: rate, state: a, preview: nil, offline: true); defer { space.stop() }
                let feed = space.feed, d = Driver(space, sizes: sizes, start: pi)
                d.run(until: 24_000 + 37 * pi)
                // C is fully prepared up front (as `Space.apply` does outside the hold).
                let firs = feed.linear?.design(c.eq, rate: rate)
                guard case .success(let dyn) = feed.dynamics.prepare(c.eq, rate: rate) else { preconditionFailure("prepare C") }
                check(space.apply(b), "B refused")                      // B is complete and pending
                let armed = Atomic<Int>(1), blocked = Atomic<Int>(0), go = Atomic<Int>(0), holding = Atomic<Int>(0), finished = Atomic<Int>(0)
                let thread = Thread {
                    feed.gate.hold()                                           // blocks while the render window is open
                    holding.store(1, ordering: .releasing)
                    while go.load(ordering: .acquiring) == 0 { usleep(100) }   // keep the scene half-published for a while
                    feed.dynamics.publish(dyn)
                    if let linear = feed.linear { if let firs { linear.publish(firs) } } else { feed.eq.update(c.eq, rate: rate) }
                    feed.gate.release()
                    finished.store(1, ordering: .releasing)
                }
                var fired = 0
                feed.windowHook = {
                    guard armed.load(ordering: .acquiring) == 1 else { return }
                    if let linear = feed.linear, linear.framesToBoundary != linear.block { return }   // FIR has not just adopted
                    armed.store(0, ordering: .releasing)
                    thread.start()
                    var spins = 0
                    while feed.gate.producersWaiting == 0 && spins < 50_000 { usleep(100); spins += 1 }
                    blocked.store(feed.gate.producersWaiting == 1 && holding.load(ordering: .acquiring) == 0 ? 1 : 0, ordering: .releasing)
                    fired += 1
                }
                let start = d.position
                while armed.load(ordering: .acquiring) == 1 && d.position < start + 20_000 { d.pull() }
                feed.windowHook = nil
                check(fired == 1, "interleave point never reached")
                check(blocked.load(ordering: .acquiring) == 1, "\(phase) pattern \(pi): producer was not held off by the open adoption window")
                var wait = 0; while holding.load(ordering: .acquiring) == 0 && wait < 50_000 { usleep(100); wait += 1 }   // window closed: the producer now holds
                let hit = d.position
                d.run(samples: 7_000)                                          // render continues on B; C is half-published
                check(holding.load(ordering: .acquiring) == 1 && finished.load(ordering: .acquiring) == 0, "producer state")
                let s0 = tail(d.l, hz: 1_125, end: d.position), y0 = tail(d.l, hz: 3_000, end: d.position)
                check(abs(s0 + 6) < 0.4 && abs(y0 - 6) < 0.4, String(format: "%@ pattern %d: parts split while C was half-published: static %+.2f dB (want -6), dynamic %+.2f dB (want +6)", "\(phase)", pi, s0, y0))
                let ab = (s: levels(d.l, hz: 1_125, from: hit - 1_024, to: hit + 4_096), y: levels(d.l, hz: 3_000, from: hit - 1_024, to: hit + 4_096))
                check(ab.s.mid.isFinite && ab.y.mid.isFinite && abs(ab.y.mid - ab.s.mid) <= 64, String(format: "%@ pattern %d: A→B parts %.0f samples apart", "\(phase)", pi, ab.y.mid - ab.s.mid))
                go.store(1, ordering: .releasing)
                while finished.load(ordering: .acquiring) == 0 { usleep(100) }
                let release = d.position
                d.run(samples: 7_000)
                let s1 = tail(d.l, hz: 1_125, end: d.position), y1 = tail(d.l, hz: 3_000, end: d.position)
                check(abs(s1 - 3) < 0.4 && abs(y1 + 3) < 0.4, String(format: "%@ pattern %d: C not adopted by both parts: static %+.2f (want +3), dynamic %+.2f (want -3)", "\(phase)", pi, s1, y1))
                let bc = (s: levels(d.l, hz: 1_125, from: release - 256, to: release + 4_096), y: levels(d.l, hz: 3_000, from: release - 256, to: release + 4_096))
                check(bc.s.mid.isFinite && bc.y.mid.isFinite && abs(bc.y.mid - bc.s.mid) <= 64, String(format: "%@ pattern %d: B→C parts %.0f samples apart", "\(phase)", pi, bc.y.mid - bc.s.mid))
                check(d.l.allSatisfy { $0.isFinite }, "non-finite")
                trials += 1
            }
        }
        print("PASS: \(trials) deterministic interleavings (producer starts publishing between the static/FIR adoption and the dynamic adoption, linear and minimum phase, 6 callback-size patterns): the producer is held off until the window closes, both parts adopt B together, never a mix while C is half-published, then both adopt C together")
    }

    /// A window that stays open past the hold timeout must make the producer publish NOTHING (no static/dynamic split),
    /// keep the previous scene, unwind its hold, and later updates must succeed. Both phase modes.
    static func timeoutFailsClosed() throws {
        for phase in [EQPhase.linear, .minimum] {
            let id = UUID()
            let a = scene([bell(1_125, 6), dynBell(3_000, staticGain: 0, id: id)], phase: phase)
            let b = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: id)], phase: phase)
            let c = scene([bell(1_125, 3), dynBell(3_000, staticGain: -3, id: id)], phase: phase)
            let space = try Space(rate: rate, state: a, preview: nil, offline: true); defer { space.stop() }
            space.holdTimeout = 0.02
            let feed = space.feed, d = Driver(space, sizes: [512], start: 0)
            d.run(until: 24_000)
            check(space.apply(b), "\(phase): B refused")
            d.run(samples: 12_000)                                   // B fully adopted
            var published = [SceneState](), armed = true, results = [Bool](), held = -1, waitedNothing = true
            feed.windowHook = {                                       // inside the open window, between static/FIR and dynamic
                guard armed else { return }
                if let linear = feed.linear, linear.framesToBoundary != linear.block { return }
                armed = false
                let before = feed.gate.scenesPublished
                let o = EditGate.commit(old: b, new: c, rejection: { $0.eq.dynamicRejection }, needsRebuild: { _, _ in false },
                                        apply: { space.apply($0) }, publish: { published.append($0) })   // real Space.apply through EditGate
                results.append(o == .published(rebuild: false))      // forced timeout: window is open on this very thread
                held = feed.gate.activeHolds
                waitedNothing = feed.gate.scenesPublished == before && feed.gate.producersWaiting == 0
            }
            let start = d.position
            while armed && d.position < start + 20_000 { d.pull() }
            feed.windowHook = nil
            check(!armed && results == [false], "\(phase): apply(C) did not fail closed: \(results)")
            check(held == 0 && waitedNothing, "\(phase): hold not unwound (holds \(held))")
            d.run(samples: 7_000)
            let s0 = tail(d.l, hz: 1_125, end: d.position), y0 = tail(d.l, hz: 3_000, end: d.position)
            check(abs(s0 + 6) < 0.4 && abs(y0 - 6) < 0.4, String(format: "%@: scene split or changed after timeout: static %+.2f (want -6), dynamic %+.2f (want +6)", "\(phase)", s0, y0))
            check(published.isEmpty, "\(phase): EditGate published a failed edit")
            // The same newest scene is applied afterwards (lastEQ was not advanced), then another one.
            check(space.apply(c) && feed.gate.activeHolds == 0, "\(phase): C refused after timeout")
            d.run(samples: 7_000)
            let s1 = tail(d.l, hz: 1_125, end: d.position), y1 = tail(d.l, hz: 3_000, end: d.position)
            check(abs(s1 - 3) < 0.4 && abs(y1 + 3) < 0.4, String(format: "%@: C not adopted by both parts: static %+.2f (want +3), dynamic %+.2f (want -3)", "\(phase)", s1, y1))
            check(space.apply(a) && feed.gate.activeHolds == 0, "\(phase): A refused")
            d.run(samples: 7_000)
            let s2 = tail(d.l, hz: 1_125, end: d.position), y2 = tail(d.l, hz: 3_000, end: d.position)
            check(abs(s2 - 6) < 0.4 && abs(y2) < 0.4, String(format: "%@: A not adopted: static %+.2f, dynamic %+.2f", "\(phase)", s2, y2))
        }
        print("PASS: gate timeout fails closed in linear and minimum phase: apply returns false with an open window, nothing published (no split), hold unwound, EditGate publishes nothing, then the same and later scenes are adopted by both parts")
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        if let only = ProcessInfo.processInfo.environment["ORBIT_T06_ONLY_NEW"] {   // "uneven", "hold", "long" or any value for all three
            if only == "uneven" || only == "1" { try uneven() }
            if only == "hold" || only == "1" { try holdTrials() }
            if only == "long" || only == "1" { try longDesign() }
            if only == "interleave" || only == "1" { try interleave() }
            if only == "timeout" || only == "1" { try timeoutFailsClosed() }
            print("SceneTransitionTests (new) PASS"); return
        }

        // 1. Scene gate: while a multi-part scene is being published the previous complete scene keeps playing.
        do {
            let id = UUID()
            let a = scene([bell(1_125, 6), dynBell(3_000, staticGain: 0, id: id)]), b = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: id)])
            let space = try Space(rate: rate, state: a, preview: nil, offline: true); defer { space.stop() }
            let feed = space.feed, input = mix(tone(1_125, 0.1, 150 * block), tone(3_000, 0.1, 150 * block))
            // Blocks 0–40 under A. Then B's static part is published while the gate is held, dynamics still A.
            var l = [Float](), r = [Float](), clock = 0.0
            let out = UnsafeMutablePointer<Float>.allocate(capacity: block); defer { out.deallocate() }
            func step(_ k: Int) {
                input.withUnsafeBufferPointer { p in feed.push(p.baseAddress! + k * block, p.baseAddress! + k * block, block) }
                if k >= 1 { feed.pull(clock, block, 0, out); l += UnsafeBufferPointer(start: out, count: block); feed.pull(clock, block, 1, out); clock += Double(block) }
            }
            for k in 0..<40 { step(k) }
            feed.gate.hold()
            feed.eq.update(b.eq, rate: rate)                    // half-published scene
            for k in 40..<80 { step(k) }                        // 40 blocks ≈ 427 ms while half-published
            precondition(feed.dynamics.update(b.eq, rate: rate) == nil)
            for k in 80..<84 { step(k) }                        // still held: nothing may change
            let eS = envelope(l, hz: 1_125), eD = envelope(l, hz: 3_000)
            let held = eS.count - 10
            precondition(abs(db(eS[held] / eS[20 * block / 32])) < 0.05 && abs(db(eD[held] / eD[20 * block / 32])) < 0.05, "half-published scene was audible")
            feed.gate.release()
            for k in 84..<140 { step(k) }
            let tailS = db(envelope(l, hz: 1_125).suffix(4).reduce(0, +) / 4 / 0.1), tailD = db(envelope(l, hz: 3_000).suffix(4).reduce(0, +) / 4 / 0.1)
            precondition(abs(tailS + 6) < 0.3 && abs(tailD - 6) < 0.3, "after release static \(tailS) dB, dynamic \(tailD) dB")
            print(String(format: "PASS: held gate keeps scene A (static/dynamic unchanged for 44 blocks); after release both parts adopt B (static %.2f dB, dynamic %+.2f dB)", tailS, tailD))
        }

        // 2. Alignment: static and dynamic parts of a scene change at the same point in the audio, in both engines.
        for (title, phase) in [("minimum phase", EQPhase.minimum), ("linear phase", EQPhase.linear)] {
            for same in [true, false] {
                let id = UUID()
                let a = scene([bell(1_125, 6), dynBell(3_000, staticGain: 0, id: id)], phase: phase)
                let b = scene([bell(1_125, -6), dynBell(3_000, staticGain: 6, id: same ? id : UUID())], phase: phase)
                let space = try Space(rate: rate, state: a, preview: nil, offline: true); defer { space.stop() }
                let total = phase == .linear ? 420 : 150, at = phase == .linear ? 60 : 60
                let x = mix(tone(1_125, 0.1, total * block), tone(3_000, 0.1, total * block))
                let (l, _) = stream(space, x, x, switches: [at: b])
                let from = (at - 4) * block / 32       // skip the start-up transient: only the switch
                let ms = midpoint(Array(envelope(l, hz: 1_125).dropFirst(from))), md = midpoint(Array(envelope(l, hz: 3_000).dropFirst(from)))
                let latency = Double(space.feed.linear?.latencySamples ?? 0)
                precondition(ms.isFinite && md.isFinite, "\(title): no transition found")
                let gap = md - ms
                print(String(format: "  %@, %@ band: static midpoint %.0f, dynamic midpoint %.0f samples (gap %+.0f = %+.1f ms; linear latency %.0f)", title, same ? "same dynamic band changed in place" : "dynamic band replaced", ms, md, gap, gap / rate * 1000, latency))
                precondition(abs(gap) <= 64, "\(title): dynamic and static parts are \(gap) samples apart")
            }
        }
        print("PASS: static and dynamic parts of a scene switch within 64 samples (1.3 ms) of each other in minimum and linear phase")

        // 3. Switching scenes during a steady tone: no stale bank, bounded step, no spike.
        do {
            let ids = (0..<4).map { _ in UUID() }
            let scenes = (0..<7).map { k in scene([bell(1_000, Double(k % 3) * 2 - 2), dynBell(1_000, staticGain: Double((k + 1) % 3) * 2 - 2, id: ids[k % 4])]) }
            let space = try Space(rate: rate, state: scenes[0], preview: nil, offline: true); defer { space.stop() }
            var switches = [Int: SceneState](); for k in 1..<scenes.count { switches[20 * k] = scenes[k] }
            let x = tone(1_000, 0.5, 20 * 8 * block)
            let (l, _) = stream(space, x, x, switches: switches)
            let fine = l[(3 * block)...]
            precondition(fine.allSatisfy { $0.isFinite }, "non-finite sample")
            let peak = Double(fine.map { abs($0) }.max()!), allowed = 0.5 * pow(10, 3.0 / 20)       // scenes total at most +4 dB … bounded by the louder steady state
            let slope = 2 * Double.pi * 1_000 / rate * allowed
            precondition(peak <= allowed * 1.05, "spike: peak \(peak) vs steady max \(allowed)")
            precondition(maxStep(fine) <= slope * 1.05, "step \(maxStep(fine)) exceeds steady-tone slope \(slope)")
            // Final scene must be the one that sounds (no stale bank): gain = +0 dB static −... compute from the scene
            let final = scenes.last!.eq.analysis(rate: rate)
            _ = final
            let tail = envelope(Array(l.suffix(4096)), hz: 1_000).suffix(4).reduce(0, +) / 4
            let expected = (scenes.last!.eq.left.expert[0].gain + scenes.last!.eq.left.expert[1].gain)   // bells at the same frequency add in dB
            precondition(abs(db(tail / 0.5) - expected) < 0.3, "last scene not in effect: \(db(tail / 0.5)) dB, expected \(expected)")
            print(String(format: "PASS: 6 scene switches during a steady tone: peak %.3f ≤ %.3f, max step %.4f ≤ tone slope %.4f, final scene %.2f dB (expected %+.1f)", peak, allowed, maxStep(fine), slope, db(tail / 0.5), expected))
        }

        // 4. Fade: linear, click-free, acknowledged by the render callback; bounded when no callback ever runs.
        do {
            let s = scene([])
            let space = try Space(rate: rate, state: s, preview: nil, offline: true); defer { space.stop() }
            let feed = space.feed, x = tone(1_000, 0.5, 80 * block)
            var l = [Float](), clock = 0.0
            let out = UnsafeMutablePointer<Float>.allocate(capacity: block); defer { out.deallocate() }
            var ticket = 0, ackedAt = -1
            for k in 0..<80 {
                x.withUnsafeBufferPointer { p in feed.push(p.baseAddress! + k * block, p.baseAddress! + k * block, block) }
                if k == 30 { precondition(!feed.fadeAcknowledged(1)); ticket = feed.fade(to: 0, milliseconds: 15) }
                if k >= 1 { feed.pull(clock, block, 0, out); l += UnsafeBufferPointer(start: out, count: block); feed.pull(clock, block, 1, out); clock += Double(block) }
                if ticket > 0, ackedAt < 0, feed.fadeAcknowledged(ticket) { ackedAt = k }
            }
            precondition(ackedAt >= 31 && ackedAt <= 32, "ack at block \(ackedAt)")      // 15 ms = 720 frames ≈ 2 blocks
            precondition(l.suffix(block).allSatisfy { $0 == 0 }, "not silent after fade-out")
            precondition(maxStep(l[block...]) <= 2 * Double.pi * 1_000 / rate * 0.5 * 1.05, "fade-out clicked")
            // Engines built for live use start silent and ramp up over 10 ms.
            let live = try Space(rate: rate, state: s, preview: nil, offline: false); defer { live.stop() }
            let (fl, _) = stream(live, x, x, blocks: 4)
            precondition(fl[0] == 0 && abs(fl[479]) < 0.5 && fl.suffix(512).map({ abs($0) }).max()! > 0.49, "no fade-in")
            print("PASS: fade-out 15 ms → silent, acknowledged by the callback at block \(ackedAt) (requested at 30), no step above tone slope; live engine fades in from exact 0")

            // Bounded wait: a callback that never runs (device gone) must not hang the rebuild.
            var clockNow = 0.0, pending = [(Double, () -> Void)](), result: Bool?
            FadeWait.run(feed: Feed(rate: rate), isRunning: { true }, now: { clockNow }, after: { d, f in pending.append((clockNow + d, f)) }, done: { result = $0 })
            var iterations = 0
            while result == nil, iterations < 1_000 { iterations += 1; guard let next = pending.min(by: { $0.0 < $1.0 }) else { break }; pending.removeAll { $0.0 == next.0 }; clockNow = max(clockNow, next.0); next.1() }
            precondition(result == false && clockNow <= 0.015 + 0.25 + 0.01 && iterations < 200, "dead-callback wait: result \(String(describing: result)) after \(clockNow) s")
            let waited = clockNow
            // Engine not running at all: gives up immediately.
            var instant: Bool?; FadeWait.run(feed: Feed(rate: rate), isRunning: { false }, done: { instant = $0 })
            precondition(instant == false)
            // Healthy callback: acknowledged, then settles.
            let healthy = Feed(rate: rate); var ok: Bool?; var t2 = 0.0, queue = [(Double, () -> Void)]()
            FadeWait.run(feed: healthy, isRunning: { true }, now: { t2 }, after: { d, f in queue.append((t2 + d, f)) }, done: { ok = $0 })
            let o2 = UnsafeMutablePointer<Float>.allocate(capacity: block); defer { o2.deallocate() }
            var c2 = 0.0
            while ok == nil, let next = queue.min(by: { $0.0 < $1.0 }) { queue.removeAll { $0.0 == next.0 }; t2 = max(t2, next.0); if t2 > 0.003 && c2 < 2 * Double(block) { healthy.pull(c2, block, 0, o2); healthy.pull(c2, block, 1, o2); c2 += Double(block) }; next.1() }
            precondition(ok == true, "healthy fade not acknowledged")
            print(String(format: "PASS: fade wait gives up after %.0f ms when no callback runs (bound 15+250 ms), immediately if the engine is stopped, and reports true once the callback acknowledges", waited * 1000))
        }

        // 5. Rate changes: each rate gets a fresh engine; no stale bank, clean start, bounded level.
        for r in [48_000.0, 44_100, 96_000, 48_000] {
            let id = UUID()
            let s = scene([bell(1_000, 3), dynBell(2_000, staticGain: 2, id: id)])
            let sp = try Space(rate: r, state: s, preview: nil, offline: true); defer { sp.stop() }
            let n = 80 * block, x = tone(997, 0.3, n, rate: r)
            let feed = sp.feed, out = UnsafeMutablePointer<Float>.allocate(capacity: block); defer { out.deallocate() }
            var y = [Float](), clock = 0.0
            for k in 0..<80 {
                x.withUnsafeBufferPointer { p in feed.push(p.baseAddress! + k * block, p.baseAddress! + k * block, block) }
                if k >= 1 { feed.pull(clock, block, 0, out); y += UnsafeBufferPointer(start: out, count: block); feed.pull(clock, block, 1, out); clock += Double(block) }
            }
            precondition(y.allSatisfy { $0.isFinite } && y[0] == 0 || abs(y[0]) < 0.001, "rate \(r): not clean at start")
            let peak = Double(y[(40 * block)..<y.count].map { abs($0) }.max()!)
            let expected = 0.3 * pow(10, 3.0 / 20)
            precondition(peak <= expected * 1.1 && peak >= 0.3 * 0.9, "rate \(r): peak \(peak), expected ≈ \(expected)")
            precondition(sp.feed.dynamics.telemetrySnapshot()?.meters.map(\.id) == [id], "rate \(r): stale or missing meter")
            print(String(format: "PASS: rate %.0f Hz: fresh engine, clean start, finite, peak %.3f (≈ %.3f), only the current band reports", r, peak, expected))
        }
        try uneven(); try holdTrials(); try longDesign(); try interleave(); try timeoutFailsClosed()
        print("SceneTransitionTests PASS")
    }
}

extension SceneTransitionTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Scene transition")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try SceneTransitionTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SceneTransitionTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SceneTransitionTests-stderr.txt")
        }
    }
}
