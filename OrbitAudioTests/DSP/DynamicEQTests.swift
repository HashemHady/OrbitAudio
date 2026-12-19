import Testing
import Foundation

struct DynamicEQTests {
    static let rate = 48_000.0

    static func tone(_ hz: Double, _ amp: Double, _ n: Int) -> [Float] { (0..<n).map { Float(amp * sin(2 * .pi * hz * Double($0) / rate)) } }
    static func level(_ x: ArraySlice<Float>) -> Double { 20 * log10(sqrt(x.reduce(0) { $0 + Double($1) * Double($1) } / Double(x.count)) * sqrt(2)) }

    /// Full EQ path as the engine runs it: static biquads, then the dynamic stage.
    static func render(_ state: EQState, _ l: [Float], _ r: [Float]? = nil, chunk: Int = 256) -> ([Float], [Float], DynamicEQ) {
        let eq = EQProcessor(), dyn = DynamicEQ()
        eq.update(state, rate: rate); dyn.update(state, rate: rate)
        #if ORBIT_EXACT_BUFFERS
        let guardCount = 0 // Address Sanitizer: no padding to conceal invalid reads.
        #else
        let guardCount = 64
        #endif
        let sentinel: Float = 12_345.5
        precondition(chunk > 0 && (r == nil || r?.count == l.count))
        let count = l.count
        var a = l + [Float](repeating: sentinel, count: guardCount), b = (r ?? l) + [Float](repeating: sentinel, count: guardCount), i = 0
        while i < count {
            let n = min(chunk, count - i)
            a.withUnsafeMutableBufferPointer { ap in b.withUnsafeMutableBufferPointer { bp in
                eq.process(ap.baseAddress! + i, bp.baseAddress! + i, n); dyn.process(ap.baseAddress! + i, bp.baseAddress! + i, n)
            } }
            i += n
        }
        precondition(a[count...].allSatisfy { $0 == sentinel } && b[count...].allSatisfy { $0 == sentinel }, "render wrote past the end")
        return (Array(a[..<count]), Array(b[..<count]), dyn)
    }

    static func band(threshold: Double, ratio: Double = 3, range: Double = 6, boost: Bool = false, staticGain: Double = 0, routing: EQRouting = .stereo) -> EQState {
        var s = EQState(); s.autoHeadroom = false; s.left.mode = .expert; s.left.design = .matched
        var b = EQBand(kind: .peak, frequency: 3_000, gain: staticGain, q: 1, routing: routing)
        b.dynamics.enabled = true; b.dynamics.threshold = threshold; b.dynamics.ratio = ratio; b.dynamics.range = range
        b.dynamics.boost = boost; b.dynamics.attack = 5; b.dynamics.release = 80
        s.left.expert = [b]
        return s
    }

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        let n = 96_000, tail = 60_000..<90_000

        // 1. Below threshold the band is exactly its static gain (and is not applied twice).
        let quiet = tone(3_000, 0.01, n)                      // −40 dBFS
        let (q, _, _) = render(band(threshold: -20, staticGain: -2), quiet)
        let quietGain = level(q[tail]) - level(quiet[tail])
        precondition(abs(quietGain + 2) < 0.05, "below threshold \(quietGain)")
        print(String(format: "PASS: below threshold = static gain (%.2f dB, applied once)", quietGain))

        // 2. Ratio law: −12 dBFS at f0, threshold −30, ratio 2 → over 18 dB → −9 dB.
        let loud = tone(3_000, 0.25, n)
        let ratioState = band(threshold: -30, ratio: 2, range: 24)
        let ratioID = ratioState.left.expert[0].id
        let (l2, _, dyn) = render(ratioState, loud)
        let g2 = level(l2[tail]) - level(loud[tail])
        precondition(abs(g2 + 9) < 0.3, "ratio law \(g2)")
        guard let shown = dyn.readout(ratioID) else { fatalError("no readout for enabled band ID") }
        precondition(abs(shown - g2) < 0.3, "ratio readout \(shown) vs measured \(g2)")
        precondition(dyn.readout(UUID()) == nil, "unknown band ID must have no readout")
        print(String(format: "PASS: ratio law: 18 dB over threshold at 2:1 → %.2f dB (expected −9.00)", g2))

        // 3. Range clamps.
        let (l3, _, _) = render(band(threshold: -30, ratio: 20, range: 6), loud)
        let g3 = level(l3[tail]) - level(loud[tail])
        precondition(abs(g3 + 6) < 0.3, "range \(g3)")
        print(String(format: "PASS: range limit: 20:1, 6 dB range → %.2f dB", g3))

        // 4. Frequency selective: a loud 200 Hz tone does not trigger a 3 kHz band.
        let bass = tone(200, 0.5, n)
        let (l4, _, _) = render(band(threshold: -24, ratio: 4, range: 12), bass)
        let g4 = level(l4[tail]) - level(bass[tail])
        precondition(abs(g4) < 0.1, "bass triggered the 3 kHz band: \(g4)")
        print(String(format: "PASS: sidechain is band-limited: loud 200 Hz leaves the 3 kHz band alone (%.2f dB)", g4))

        // 5. Boost direction.
        let (l5, _, _) = render(band(threshold: -30, ratio: 2, range: 4, boost: true), loud)
        let g5 = level(l5[tail]) - level(loud[tail])
        precondition(abs(g5 - 4) < 0.3, "boost \(g5)")
        print(String(format: "PASS: boost-above-threshold mode → +%.2f dB (range 4)", g5))

        // 6. Timing: loud burst then quiet; gain change reaches 90 %% within attack-scale time, recovers after release.
        var burst = tone(3_000, 0.25, n)
        for i in 48_000..<n { burst[i] *= 0.04 }              // −28 dB → below threshold
        let (l6, _, _) = render(band(threshold: -30, ratio: 2, range: 24), burst, chunk: 64)
        func gainAt(_ i: Int) -> Double { level(l6[i..<(i + 480)]) - level(burst[i..<(i + 480)]) }
        let early = gainAt(2_400), settled = gainAt(40_000), recovered = gainAt(48_000 + 24_000)
        precondition(settled < -8.5 && early < -7 && abs(recovered) < 0.3, "timing early \(early) settled \(settled) recovered \(recovered)")
        print(String(format: "PASS: attack 5 ms: %.1f dB after 50 ms; release 80 ms: %.2f dB 500 ms after the burst", early, recovered))

        // 7. Mid-only dynamic band ignores pure side content.
        let side = loud.map { -$0 }
        let (ml, mr, _) = render(band(threshold: -30, ratio: 2, range: 24, routing: .mid), loud, side)
        let gs = level(ml[tail]) - level(loud[tail])
        precondition(abs(gs) < 0.05 && zip(ml[tail], mr[tail]).allSatisfy { abs($0 + $1) < 1e-4 }, "mid band touched side content \(gs)")
        let (mm, _, _) = render(band(threshold: -30, ratio: 2, range: 24, routing: .mid), loud, loud)
        precondition(abs(level(mm[tail]) - level(loud[tail]) + 9) < 0.3)
        print("PASS: mid-only dynamic band compresses mono content and leaves side content untouched")

        // 8. Switching a dynamic band on mid-stream is click-free; readout reports the live gain change.
        let eq = EQProcessor(), dyn8 = DynamicEQ()
        let on = band(threshold: -30, ratio: 2, range: 24)
        var off = on; off.left.expert[0].dynamics.enabled = false   // same band ID, dynamics off
        let liveID = on.left.expert[0].id
        eq.update(off, rate: rate); dyn8.update(off, rate: rate)
        // Guard words after the audio prove the final (short) chunk never writes past n.
        #if ORBIT_EXACT_BUFFERS
        let guardCount = 0 // Address Sanitizer: no padding to conceal invalid reads.
        #else
        let guardCount = 64
        #endif
        let sentinel: Float = 12_345.5
        var x = loud + [Float](repeating: sentinel, count: guardCount), y = x
        x.withUnsafeMutableBufferPointer { a in y.withUnsafeMutableBufferPointer { b in
            eq.process(a.baseAddress!, b.baseAddress!, 30_000); dyn8.process(a.baseAddress!, b.baseAddress!, 30_000)
            precondition(abs(dyn8.readout(liveID) ?? 0) < 0.01, "disabled band should not reduce gain")
            eq.update(on, rate: rate); dyn8.update(on, rate: rate)
            for start in stride(from: 30_000, to: n, by: 512) {
                let m = min(512, n - start)
                eq.process(a.baseAddress! + start, b.baseAddress! + start, m); dyn8.process(a.baseAddress! + start, b.baseAddress! + start, m)
            }
        } }
        precondition(x[n...].allSatisfy { $0 == sentinel } && y[n...].allSatisfy { $0 == sentinel }, "tail corruption past the final chunk")
        let step = (30_001..<32_000).map { abs(x[$0] - x[$0 - 1]) }.max()!, toneStep = (1..<2_000).map { abs(loud[$0] - loud[$0 - 1]) }.max()!
        guard let live = dyn8.readout(liveID) else { fatalError("no live readout for switched-on band ID") }
        let liveMeasured = level(x[tail]) - level(loud[tail])
        precondition(abs(live - liveMeasured) < 0.3, "live readout \(live) vs measured \(liveMeasured)")
        precondition(dyn8.readout(UUID()) == nil, "unknown band ID must have no readout")
        precondition(step <= toneStep * 1.02, "click when enabling: \(step) vs \(toneStep)")
        print(String(format: "PASS: enabling a dynamic band crossfades (max step %.4f vs tone %.4f)", step, toneStep))
        print(String(format: "PASS: live readout %.2f dB matches measured %.2f dB; unknown ID → nil; no tail corruption", live, liveMeasured))

        // 9. CPU: 8 dynamic stereo bands.
        var many = EQState(); many.left.mode = .expert
        many.left.expert = (0..<8).map { i in var b = EQBand(kind: .peak, frequency: 100 * pow(2, Double(i)), gain: 2, q: 1); b.dynamics.enabled = true; return b }
        let d = DynamicEQ(); d.update(many, rate: rate)
        var bl = tone(1_000, 0.3, 512), br = bl
        let t0 = Date()
        for _ in 0..<(48_000 * 10 / 512) { d.process(&bl, &br, 512) }
        print(String(format: "  8 dynamic stereo bands: %.2f%% of one core realtime", Date().timeIntervalSince(t0) / 10 * 100))
    }
}

extension DynamicEQTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Dynamic EQ")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { DynamicEQTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "DynamicEQTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "DynamicEQTests-stderr.txt")
        }
    }
}
