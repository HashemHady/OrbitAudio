import Testing
import Foundation

/// T09 smoke: synthetic bin-centered tone through Feed with a +6 dB peak; pre/post analyzer must read −12 dBFS and ~+6 dB,
/// and unity must read ~0 dB difference, for minimum phase and a linear-phase (latency-aligned) feed. No audio devices.
struct AnalyzerPrePostTests {
    static func fail(_ m: String) -> Never { print("FAIL: \(m)"); exit(1) }
    static func run(_ phase: EQPhase, gain: Double) -> (Float, Float, Float, Int) {
        let rate = 48_000.0, tone = 85.0 * 48_000 / 4096
        var st = EQState(); st.left.mode = .expert; st.left.design = .matched; st.phase = phase
        st.autoHeadroom = false; st.levelMatch = false
        st.left.expert = [EQBand(kind: .peak, frequency: tone, gain: gain, q: 0.7)]
        let feed = Feed(capacity: 2 * st.bandCapacity, phase: phase, rate: rate)
        feed.linear.map { if let f = $0.design(st, rate: rate) { $0.publish(f) } } ?? feed.eq.update(st, rate: rate)
        let an = feed.analyzer; var s = an.settings; s.fftSize = 4096; s.smoothing = 0; an.settings = s
        let n = 512; var l = [Float](repeating: 0, count: n), o = l, o2 = l; var t = 0
        for blk in 0..<400 {
            for i in 0..<n { l[i] = 0.25 * Float(sin(2 * Double.pi * tone * Double(t + i) / rate)) }; t += n
            l.withUnsafeBufferPointer { p in feed.push(p.baseAddress!, p.baseAddress!, n) }
            feed.pull(Double(blk * n), n, 0, &o); feed.pull(Double(blk * n), n, 1, &o2)
            if blk % 50 == 49 { an.update(dt: 0.1) }
        }
        let snap = an.snapshot()
        s.freeze = true; an.settings = s
        // Stop consuming spectra for longer than the tap ring; change the actual audio.
        for blk in 400..<720 {
            for i in 0..<n { l[i] = 0.125 * Float(sin(2 * Double.pi * tone * Double(t+i) / rate)) }; t += n
            l.withUnsafeBufferPointer { p in feed.push(p.baseAddress!, p.baseAddress!, n) }
            feed.pull(Double(blk*n), n, 0, &o); feed.pull(Double(blk*n), n, 1, &o2)
            if blk > 500 {
                let expected = 0.125 * pow(10.0, gain / 20)
                for channel in [o,o2] {
                    if abs(Double(channel.max()!) - expected) > 0.005 { fail("audio stopped or stale during freeze") }
                }
            }
        }
        an.update(dt: 0.1)
        let frozen = an.snapshot()
        guard frozen.frozen, frozen.pre == snap.pre, frozen.post == snap.post else { fail("freeze changed display") }
        s.freeze = false; an.settings = s; an.update(dt: 0.1)
        let resumed = an.snapshot()
        guard !resumed.frozen, abs(resumed.pre.max()! - snap.pre.max()! + 6.02) < 0.2 else { fail("stale spectrum after ring wrap") }
        let k = snap.frequencies.enumerated().min { abs($0.element - Float(tone)) < abs($1.element - Float(tone)) }!.offset
        return (snap.pre[k], snap.post[k], snap.difference[k], an.latency)
    }
    static func main() {
        for (phase, name) in [(EQPhase.minimum, "minimum"), (.linear, "linear")] {
            let on = run(phase, gain: 6), off = run(phase, gain: 0)
            print("\(name): latency \(on.3) pre \(on.0) post \(on.1) diff \(on.2) | unity diff \(off.2)")
            if abs(on.0 - (-12)) > 1.5 { fail("\(name) pre level \(on.0) != about -12 dBFS (0.25 sine)") }
            if abs(on.2 - 6) > 0.2 { fail("\(name) +6 dB diff \(on.2)") }
            if abs(off.2) > 0.2 { fail("\(name) unity diff \(off.2)") }
        }
        print("PASS AnalyzerPrePostTests")
    }
}

extension AnalyzerPrePostTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Analyzer pre post")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { AnalyzerPrePostTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AnalyzerPrePostTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AnalyzerPrePostTests-stderr.txt")
        }
    }
}
