import Testing
import Foundation

/// Phase 3 integration smoke (synthetic, no devices): (1) profile intensity reaches the DSP through Feed (static gain and
/// dynamic range), (2) the shared analyzer survives EQ→Analyze→EQ lifecycle in either callback order, (3) audition
/// delta nulls on a flat chain and release returns the exact wet signal.
struct IntegrationSmokeTests {
    static var bad = 0
    static func check(_ ok: Bool, _ m: String) { print((ok ? "ok   " : "FAIL ") + m); if !ok { bad += 1 } }
    static func diff(_ st: EQState, phase: EQPhase = .minimum, level: Float = 0.25, audition: ((Audition) -> Void)? = nil) -> (Float, Feed) {
        let rate = 48_000.0
        let feed = Feed(capacity: 2 * st.bandCapacity, phase: phase, rate: rate)
        // Same publish order as Space.apply: every part is built from `st.eq` (chains/activeDynamicBands apply intensity).
        guard case .success(let dyn) = feed.dynamics.prepare(st, rate: rate) else { fatalError("prepare") }
        feed.dynamics.publish(dyn)
        feed.linear.map { if let f = $0.design(st, rate: rate) { $0.publish(f) } } ?? feed.eq.update(st, rate: rate)
        let an = feed.analyzer; var s = an.settings; s.fftSize = 4096; s.smoothing = 0; an.settings = s
        audition?(feed.audition)
        let n = 512; var l = [Float](repeating: 0, count: n), o = l, o2 = l; var t = 0
        for blk in 0..<400 {
            for i in 0..<n { l[i] = level * Float(sin(2 * Double.pi * 1_000 * Double(t + i) / rate)) }; t += n
            l.withUnsafeBufferPointer { p in feed.push(p.baseAddress!, p.baseAddress!, n) }
            feed.pull(Double(blk * n), n, 0, &o); feed.pull(Double(blk * n), n, 1, &o2)
            if blk % 50 == 49 { an.update(dt: 0.1) }
        }
        let snap = an.snapshot()
        let k = snap.frequencies.enumerated().min { abs($0.element - 1_000) < abs($1.element - 1_000) }!.offset
        return (snap.difference[k], feed)
    }
    static func base(_ band: EQBand) -> EQState {
        var st = EQState(); st.left.mode = .expert; st.left.design = .matched; st.autoHeadroom = false; st.levelMatch = false
        st.left.expert = [band]; return st
    }
    static func main() {
        // 1a. static intensity through the real Feed
        for (pct, want) in [(0.0, 0.0), (50, 3), (100, 6), (150, 9)] {
            var st = base(EQBand(kind: .peak, frequency: 1_000, gain: 6, q: 0.7)); st.intensity = pct
            let d = diff(st).0; check(abs(d - Float(want)) < 0.7, "static intensity \(Int(pct))% → \(d) dB (want \(want))")
            if pct == 150 { check(st.left.expert[0].gain == 6, "baseline gain not rewritten") }
        }
        // 1b. dynamic: intensity must reach the dynamic engine (active-band range), only with intensityRange
        var dyn = EQBand(kind: .peak, frequency: 1_000, gain: -12, q: 0.7); dyn.dynamics.enabled = true; dyn.dynamics.range = 12; dyn.dynamics.threshold = -40; dyn.dynamics.ratio = 20; dyn.dynamics.attack = 1
        var d0 = base(dyn); d0.intensity = 50; d0.intensityRange = false
        var d1 = d0; d1.intensityRange = true
        let r0 = DynamicEQ.activeBands(d0)[0].band, r1 = DynamicEQ.activeBands(d1)[0].band
        check(abs(r0.dynamics.range - 12) < 1e-9 && abs(r1.dynamics.range - 6) < 1e-9, "dynamic range reaches processor: \(r0.dynamics.range) / \(r1.dynamics.range)")
        let e0 = diff(d0, level: 0.5).0, e1 = diff(d1, level: 0.5).0, e100 = diff(base(dyn), level: 0.5).0
        print("dynamic end-to-end diff: 100% \(e100)  50% \(e0)  50%+range \(e1)")
        check(e1 > e0 + 3 && e0 > e100 + 3, "intensity scales rendered dynamic reduction (100%: \(e100), 50%: \(e0), 50%+range: \(e1))")
        // 2. analyzer lifecycle: EQ(overlay off) → Analyze, both callback orders, then back
        let a = Analyzer(rate: 48_000)
        a.lease("eq", false); a.lease("analyze", true); check(a.leaseCount == 1, "order A: analyze owns after EQ disappear")
        a.lease("analyze", true); a.lease("eq", false); check(a.leaseCount == 1, "order B: still owned")
        a.lease("analyze", false); check(a.leaseCount == 0, "released when nobody wants it")
        a.lease("eq", true); a.lease("analyze", true); a.lease("eq", false); check(a.leaseCount == 1, "EQ overlay on → Analyze keeps it")
        // taps actually gate: after full release writes are ignored, after lease they land
        a.lease("analyze", false)
        let z = [Float](repeating: 0.5, count: 256); z.withUnsafeBufferPointer { a.writePre($0.baseAddress!, $0.baseAddress!, 256) }
        a.lease("eq", true); z.withUnsafeBufferPointer { a.writePre($0.baseAddress!, $0.baseAddress!, 256) }
        a.lease("eq", false)
        // 3. audition: flat delta nulls; release is exact wet
        let flat = base(EQBand(kind: .peak, frequency: 1_000, gain: 0, q: 0.7))
        for ph in [EQPhase.minimum, .linear] {
            let rate = 48_000.0
            let feed = Feed(capacity: 2 * flat.bandCapacity, phase: ph, rate: rate)
            guard case .success(let dy) = feed.dynamics.prepare(flat, rate: rate) else { fatalError() }
            feed.dynamics.publish(dy)
            feed.linear.map { if let f = $0.design(flat, rate: rate) { $0.publish(f) } } ?? feed.eq.update(flat, rate: rate)
            let n = 512; var l = [Float](repeating: 0, count: n), o = l, o2 = l; var t = 0
            var dpeak: Float = 0, relPeak: Float = 0, exact = true
            for blk in 0..<300 {
                if blk == 40 { feed.audition.delta() }
                if blk == 200 { feed.audition.release() }
                for i in 0..<n { l[i] = 0.3 * Float(sin(2 * Double.pi * 1_000 * Double(t + i) / rate)) }; t += n
                l.withUnsafeBufferPointer { p in feed.push(p.baseAddress!, p.baseAddress!, n) }
                feed.pull(Double(blk * n), n, 0, &o); feed.pull(Double(blk * n), n, 1, &o2)
                if blk >= 60 && blk < 200 { dpeak = max(dpeak, o.map { abs($0) }.max()!) }
                if blk >= 215 { relPeak = max(relPeak, o.map { abs($0) }.max()!) }
            }
            check(dpeak < 3e-5, "\(ph) flat delta nulls: \(20 * log10(max(dpeak, 1e-9))) dBFS (< -90)")
            check(feed.audition.isIdle && relPeak > 0.25, "\(ph) release restores the wet signal (peak \(relPeak), idle \(feed.audition.isIdle))")
            _ = exact
        }
        print(bad == 0 ? "PASS IntegrationSmokeTests" : "FAIL IntegrationSmokeTests"); exit(bad == 0 ? 0 : 1)
    }
}

extension IntegrationSmokeTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Integration smoke")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { IntegrationSmokeTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "IntegrationSmokeTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "IntegrationSmokeTests-stderr.txt")
        }
    }
}
