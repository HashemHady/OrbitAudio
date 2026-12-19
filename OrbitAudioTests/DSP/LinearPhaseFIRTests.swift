import Testing
import Accelerate
import Foundation

/// Magnitude (dB) of an FIR at `freqs`, via a zero-padded FFT of 4× its length.
func firResponse(_ h: [Float], rate: Double, at freqs: [Double]) -> [Double] {
    let g = 4 * h.count, log2g = vDSP_Length(log2(Double(g)).rounded())
    let setup = vDSP_create_fftsetup(log2g, FFTRadix(kFFTRadix2))!
    defer { vDSP_destroy_fftsetup(setup) }
    var x = h + [Float](repeating: 0, count: g - h.count)
    var re = [Float](repeating: 0, count: g / 2), im = re
    re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
        var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
        x.withUnsafeMutableBufferPointer { xp in xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: g / 2) { vDSP_ctoz($0, 2, &s, 1, vDSP_Length(g / 2)) } }
        vDSP_fft_zrip(setup, &s, 1, log2g, FFTDirection(FFT_FORWARD))
    } }
    // Forward zrip = 2·DFT. Interpolate magnitude linearly between bins.
    return freqs.map { f in
        let k = f * Double(g) / rate, k0 = Int(k), t = k - Double(k0)
        func mag(_ k: Int) -> Double { k == 0 ? Double(abs(re[0])) / 2 : hypot(Double(re[k]), Double(im[k])) / 2 }
        return 20 * log10(max(1e-12, mag(k0) * (1 - t) + mag(min(k0 + 1, g / 2 - 1)) * t))
    }
}

struct LinearPhaseFIRTests {
    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let rate = 48_000.0
        let check = (0...600).map { 20 * pow(1_000, Double($0) / 600) }
        let grid = FIRDesign.logGrid(rate: rate)

        // 1. Accuracy of the FIR against its target, standard and high resolution.
        let profile = try EQState.parse(String(contentsOfFile: Fixtures.path("Profile.txt"), encoding: .utf8)).left
        var hard = EQChannelSettings(); hard.mode = .expert; hard.design = .matched
        hard.expert = [EQBand(kind: .highPass, frequency: 30, q: 0.7, slope: 24), EQBand(kind: .peak, frequency: 45, gain: 6, q: 4),
                       EQBand(kind: .highShelf, frequency: 15_000, gain: 8, q: 5), EQBand(kind: .peak, frequency: 18_000, gain: -10, q: 1.41)]
        for (name, settings) in [("AutoEq profile", profile), ("hard case (HP 24 dB @30 Hz, Q4 bell @45 Hz, Q5 shelf @15 kHz, bell @18 kHz)", hard)] {
            let target = settings.targetDB(check, rate: rate)
            for phase in [EQPhase.linear, .linearHigh] {
                let taps = phase.taps(rate: rate)
                let h = FIRDesign.make(taps: taps, rate: rate, grid: grid, db: settings.targetDB(grid, rate: rate))
                precondition((1..<(taps / 2)).allSatisfy { h[taps / 2 + $0] == h[taps / 2 - $0] }, "FIR not exactly symmetric")
                let got = firResponse(h, rate: rate, at: check)
                // Compare where the target is above −40 dB (stop-band depth beyond that is not a magnitude spec).
                let errors = zip(got, target).filter { $0.1 > -40 }.map { abs($0.0 - $0.1) }.sorted()
                print(String(format: "  %@, %@ (%d taps, %.0f ms): median %.3f dB, worst %.2f dB",
                             name, phase.label, taps, phase.latency(rate: rate) * 1000, errors[errors.count / 2], errors.last!))
                if phase == .linearHigh { precondition(errors.last! < 0.5) }
            }
            if settings.design == .matched {
                let iir = settings.coefficients(rate: rate)
                let iirErr = zip(check, target).map { f, t in abs(iir.reduce(0) { $0 + $1.db(hz: f, rate: rate) } - t) }.max()!
                print(String(format: "  same curve, minimum-phase biquads: worst %.2f dB", iirErr))
            }
        }
        print("PASS: FIRs exactly symmetric (true linear phase); high resolution within 0.5 dB of target")

        // 2. Streaming equals direct convolution, delayed by one block, for any chunk size.
        let eq = LinearPhaseEQ(phase: .linear, rate: rate)
        var seed: UInt64 = 42
        func rnd() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 11) % 1_000_000) / 2_000_000 }
        var h = (0..<eq.taps).map { _ in rnd() * 0.01 }; h[100] = 0.8
        let h2 = (0..<eq.taps).map { i in i == 300 ? Float(-0.5) : Float(0) }
        eq.publish([h, h2])
        let n = 48_000
        let x = (0..<n).map { _ in rnd() }, y = (0..<n).map { _ in rnd() }
        var l = x, r = y, i = 0, call = 0
        while i < n {
            let c = min([1, 31, 512, 777, 64, 2_048][call % 6], n - i); call += 1
            l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in eq.process(lp.baseAddress! + i, rp.baseAddress! + i, c) } }
            i += c
        }
        var worst: Float = 0
        for t in stride(from: eq.block + eq.taps, to: n, by: 97) {
            var direct: Float = 0
            for k in 0..<eq.taps { direct += h[k] * x[t - eq.block - k] }
            worst = max(worst, abs(direct - l[t]), abs(-0.5 * y[t - eq.block - 300] - r[t]))
        }
        precondition(worst < 2e-4, "streaming mismatch \(worst)")
        print(String(format: "PASS: partitioned convolution = direct convolution (max error %.1e), any block size", worst))

        // 3. Latency and bypass: a flat EQ is an exact delay of block + taps/2.
        var flat = EQState(); flat.phase = .linear
        let delay = LinearPhaseEQ(phase: .linear, rate: rate); delay.update(flat, rate: rate)
        var imp = [Float](repeating: 0, count: 16_384); imp[0] = 1; var imp2 = imp
        delay.process(&imp, &imp2, imp.count)
        let peakAt = imp.indices.max { abs(imp[$0]) < abs(imp[$1]) }!
        precondition(peakAt == delay.latencySamples && abs(imp[peakAt] - 1) < 1e-4)
        print(String(format: "PASS: latency %d samples (%.1f ms) = block + taps/2, flat response is unity", delay.latencySamples, Double(delay.latencySamples) / rate * 1000))

        // 4. Filter change crossfades: no step larger than the signal itself, then settles to the new filter.
        let change = LinearPhaseEQ(phase: .linear, rate: rate)
        var a = EQState(); a.phase = .linear; a.autoHeadroom = false
        change.update(a, rate: rate)
        let tone = (0..<96_000).map { Float(0.5 * sin(2 * .pi * 1_000 * Double($0) / rate)) }
        var out = tone, out2 = tone
        out.withUnsafeMutableBufferPointer { o in out2.withUnsafeMutableBufferPointer { o2 in
            change.process(o.baseAddress!, o2.baseAddress!, 30_000)
            var b = a; b.left.mode = .expert; b.left.expert = [EQBand(kind: .peak, frequency: 1_000, gain: -6, q: 1)]
            change.update(b, rate: rate)
            change.process(o.baseAddress! + 30_000, o2.baseAddress! + 30_000, 66_000)
        } }
        let maxStep = (30_001..<40_000).map { abs(out[$0] - out[$0 - 1]) }.max()!
        let toneStep = (1..<1_000).map { abs(tone[$0] - tone[$0 - 1]) }.max()!
        let settled = out[80_000..<90_000].map { abs($0) }.max()!
        precondition(maxStep <= toneStep * 1.05 && abs(20 * log10(Double(settled) / 0.5) + 6) < 0.1)
        print(String(format: "PASS: filter change crossfades (max step %.4f vs tone %.4f), settles to −6.0 dB", maxStep, toneStep))

        // 5. Mid/side: a mid band leaves pure side content alone and vice versa, in both engines.
        var ms = EQState(); ms.autoHeadroom = false; ms.left.mode = .expert
        ms.left.expert = [EQBand(kind: .peak, frequency: 1_000, gain: 6, q: 1, routing: .mid),
                          EQBand(kind: .peak, frequency: 1_000, gain: -9, q: 1, routing: .side)]
        precondition(ms.midSide)
        func level(_ x: ArraySlice<Float>) -> Double { 20 * log10(sqrt(x.reduce(0) { $0 + Double($1) * Double($1) } / Double(x.count))) }
        let probe = (0..<96_000).map { Float(0.1 * sin(2 * .pi * 1_000 * Double($0) / rate)) }
        for engine in ["minimum", "linear"] {
            var results: [String: Double] = [:]
            for (name, sign) in [("mono", Float(1)), ("side", Float(-1))] {
                var l = probe, r = probe.map { $0 * sign }
                if engine == "minimum" {
                    let p = EQProcessor(); p.update(ms, rate: rate); p.process(&l, &r, l.count)
                } else {
                    var lin = ms; lin.phase = .linear
                    let p = LinearPhaseEQ(phase: .linear, rate: rate); p.update(lin, rate: rate); p.process(&l, &r, l.count)
                }
                let gain = level(l[60_000..<90_000]) - level(probe[60_000..<90_000])
                // Mono stays mono (L = R), side stays side (L = −R).
                let symmetry = zip(l[60_000..<90_000], r[60_000..<90_000]).map { abs(Double($0) - Double(sign) * Double($1)) }.max()!
                precondition(symmetry < 1e-4, "\(engine) \(name) image changed: \(symmetry)")
                results[name] = gain
            }
            precondition(abs(results["mono"]! - 6) < 0.1 && abs(results["side"]! + 9) < 0.1, "\(engine): \(results)")
            print(String(format: "PASS: %@-phase M/S: mono content +%.2f dB (mid band), side content %.2f dB (side band), image preserved", engine, results["mono"]!, results["side"]!))
        }

        // 6. CPU.
        for phase in [EQPhase.linear, .linearHigh] {
            let bench = LinearPhaseEQ(phase: phase, rate: rate); bench.update(EQState(), rate: rate)
            var bl = [Float](repeating: 0.1, count: 512), br = bl
            let start = Date()
            for _ in 0..<(48_000 * 10 / 512) { bench.process(&bl, &br, 512) }
            let t = Date().timeIntervalSince(start)
            let designStart = Date(); bench.update(try EQState.parse(String(contentsOfFile: Fixtures.path("Profile.txt"), encoding: .utf8)), rate: rate)
            print(String(format: "  %@: %.2f%% of one core realtime, redesign %.1f ms", phase.label, t / 10 * 100, Date().timeIntervalSince(designStart) * 1000))
        }
    }
}

extension LinearPhaseFIRTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Linear phase FIR")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try LinearPhaseFIRTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "LinearPhaseFIRTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "LinearPhaseFIRTests-stderr.txt")
        }
    }
}
