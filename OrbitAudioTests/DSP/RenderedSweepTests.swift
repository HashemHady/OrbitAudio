import Testing
import Foundation

// T13 final rendered sweeps: EQProcessor (IIR) and LinearPhaseEQ (FIR) impulse renders at gain/rate extremes.
// Failures are collected and printed (not trapped) so one run lists every actionable problem; exit 1 if any.
struct RenderedSweepTests {
    static var failures: [String] = []
    static func fail(_ s: String) { failures.append(s) }

    static func render(_ state: EQState, rate: Double, fir: Bool, length: Int) -> [Float] {
        var l = [Float](repeating: 0, count: length), r = l
        let lead = 4096
        func run(_ f: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int) -> Void) {
            // settle: silence first so the config fade-in finishes, then the impulse.
            var z = [Float](repeating: 0, count: lead), zr = z
            z.withUnsafeMutableBufferPointer { a in zr.withUnsafeMutableBufferPointer { b in f(a.baseAddress!, b.baseAddress!, lead) } }
            l[0] = 1; r[0] = 1
            var pos = 0
            while pos < length {
                let n = min(512, length - pos)
                l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in f(a.baseAddress! + pos, b.baseAddress! + pos, n) } }
                pos += n
            }
        }
        if fir {
            let p = LinearPhaseEQ(phase: .linear, rate: rate); p.update(state, rate: rate)
            run { p.process($0, $1, $2) }
        } else {
            let p = EQProcessor(); p.update(state, rate: rate)
            run { p.process($0, $1, $2) }
        }
        return l
    }

    static func dB(_ h: [Float], _ f: Double, _ rate: Double) -> Double {
        var re = 0.0, im = 0.0; let w = 2 * Double.pi * f / rate
        for (n, v) in h.enumerated() { let x = Double(v); re += x * cos(w * Double(n)); im -= x * sin(w * Double(n)) }
        return 20 * log10(max(1e-12, hypot(re, im)))
    }

    static func state(_ bands: [EQBand], phase: EQPhase) -> EQState {
        var c = EQChannelSettings(); c.mode = .expert; c.design = .matched; c.expert = bands
        var s = EQState(); s.left = c; s.autoHeadroom = false; s.levelMatch = false; s.phase = phase
        return s
    }

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        let rates = [44_100.0, 48_000, 192_000]
        var worst: [String: (Double, String)] = [:]
        func note(_ k: String, _ v: Double, _ ctx: String) { if v > (worst[k]?.0 ?? -1) { worst[k] = (v, ctx) } }

        // Band cases: (label, band, tolerance-dB for IIR vs target where target > -50)
        var cases: [(String, EQBand)] = []
        for g in [-24.0, 24] {
            for f in [10.0, 20, 1000, 20_000, 24_000] {
                for q in [0.05, 1, 30] {
                    cases.append(("peak f\(f) g\(g) q\(q)", EQBand(kind: .peak, frequency: f, gain: g, q: q)))
                    var b = EQBand(kind: .peak, frequency: f, gain: g, q: q); b.proportionalQ = true
                    cases.append(("peakPQ f\(f) g\(g) q\(q)", b))
                }
            }
            for pivot in [10.0, 20, 1000, 20_000, 24_000] {
                var b = EQBand(kind: .tilt, frequency: pivot, gain: g); b.flatTilt = true
                cases.append(("flatTilt pivot\(pivot) g\(g)", b))
            }
        }
        for kind in [EQFilterKind.lowPass, .highPass] {
            for f in [10.0, 20, 1000, 20_000, 24_000] {
                for s in [6.0, 7.5, 9, 15, 21, 90] {
                    cases.append(("\(kind) frac f\(f) s\(s)", EQBand(kind: kind, frequency: f, slope: 12, cutDesign: .fractional, fractionalSlope: s)))
                }
                cases.append(("\(kind) wall f\(f)", EQBand(kind: kind, frequency: f, slope: 12, cutDesign: .brickwall)))
            }
        }

        var unavailable = 0, rendered = 0, maxSections = 0
        let probe = (0...80).map { 10 * pow(2400, Double($0) / 80) }
        for rate in rates {
            for (label, band) in cases {
                let tag = "\(label) @\(Int(rate))"
                let secs = band.sections(rate: rate, design: .matched)
                maxSections = max(maxSections, secs.count)
                // capacity + consistency
                if secs.count > band.sectionCount { fail("capacity \(tag): \(secs.count) > sectionCount \(band.sectionCount)") }
                if band.activeCut != nil {
                    let res = band.cutDesignResult(rate: rate, design: .matched)
                    let prev = band.cutPreview(rate: rate, design: .matched, phase: .minimum)
                    let supp = band.supportsCut(band.activeCut!, slope: band.fractionalSlope, rate: rate, design: .matched)
                    let un = secs.isEmpty
                    if un != (res == nil) || un != !supp || un != prev.lowercased().contains("unavailable") {
                        fail("unavailable-inconsistent \(tag): empty=\(un) result=\(res != nil) supports=\(supp) preview=\(prev)")
                    }
                    if un {
                        unavailable += 1
                        // target must not claim a cut when sections are empty
                        let t = state([band], phase: .minimum).left.targetDB(probe, rate: rate)
                        if !t.allSatisfy({ abs($0) < 1e-9 }) { fail("unavailable \(tag) targetDB not flat: max \(t.map(abs).max()!)") }
                    }
                }
                if !secs.allSatisfy(\.isStable) { fail("unstable \(tag)") }
                let hi = rate * 0.45
                                for fir in [false, true] {
                    // FIR frequency resolution (~rate/taps) cannot resolve content below ~60 Hz; IIR is checked from 15 Hz.
                    let fs = probe.filter { $0 < hi && $0 >= (fir ? 60 : 15) }
                    if fir && rate > 100_000 && !(label.hasPrefix("peak f1000") || label.contains("wall") || label.hasPrefix("flatTilt")) { continue }
                    let st = state([band], phase: fir ? .linear : .minimum)
                    let len = Int(rate * 1.5)
                    let lenFIR = fir ? LinearPhaseEQ(phase: .linear, rate: rate).taps + 2048 : len
                    let h = render(st, rate: rate, fir: fir, length: lenFIR)
                    rendered += 1
                    if !h.allSatisfy(\.isFinite) { fail("non-finite output \(fir ? "FIR" : "IIR") \(tag)"); continue }
                    let peak = h.map { abs($0) }.max()!
                    if peak > 1_000 { fail("huge impulse peak \(peak) \(fir ? "FIR" : "IIR") \(tag)") }
                    note(fir ? "peak impulse FIR" : "peak impulse IIR", Double(peak), tag)
                    let target = st.left.targetDB(fs, rate: rate)
                    var err = 0.0, maxMag = -200.0
                    for (f, t) in zip(fs, target) {
                        let m = dB(h, f, rate)
                        if !m.isFinite { fail("non-finite mag \(tag) f\(f)") }
                        maxMag = max(maxMag, m)
                        if t > -50 { err = max(err, abs(m - t)) }
                    }
                    note(fir ? "mag err dB FIR" : "mag err dB IIR", err, tag)
                    note("max rendered magnitude dB", maxMag, tag)
                    if maxMag > 24.5 + (band.kind == .peak ? 0.5 : 0) { fail("magnitude \(maxMag) dB exceeds ±24 limit \(fir ? "FIR" : "IIR") \(tag)") }
                    // Fractional ladders are refused by the designer above 1.5 dB error, so any that render must meet 1.5 dB.
                    let tol = fir ? 1.5 : (band.activeCut == .fractional ? FilterDesign.fractionalTolerance : 1.0)
                    if err > tol && !(band.kind == .peak && (band.frequency < 20 || band.frequency > 19_000 || band.q >= 30)) { fail(String(format: "magnitude error %.2f dB > %.1f %@ %@", err, tol, fir ? "FIR" : "IIR", tag)) }
                }
            }
        }

        // Chain capacity: EQProcessor width 64 silently drops oversize chains (update returns early).
        for rate in [44_100.0, 192_000] {
            var bands: [EQBand] = []
            for i in 0..<4 { var b = EQBand(kind: .tilt, frequency: 500 * Double(i + 1), gain: 6); b.flatTilt = true; bands.append(b) }
            for _ in 0..<4 { bands.append(EQBand(kind: .lowPass, frequency: 1000, slope: 12, cutDesign: .brickwall)) }
            for _ in 0..<4 { bands.append(EQBand(kind: .highPass, frequency: 1000, slope: 12, cutDesign: .fractional, fractionalSlope: 90)) }
            let c = state(bands, phase: .minimum).left
            let n = c.coefficients(rate: rate).count
            print("chain 12 heavy bands @\(Int(rate)): sectionCount \(c.sectionCount) coefficients \(n) (EQProcessor width 64)")
            if n > c.sectionCount { fail("chain capacity coefficients \(n) > sectionCount \(c.sectionCount) @\(Int(rate))") }
            if n > 64 { print("NOTE: chain of \(n) sections exceeds EQProcessor default width 64; update() drops it silently unless caller sizes capacity") }
        }

        print("rendered \(rendered) impulses, \(unavailable) unavailable cut cases, max sections/band \(maxSections)")
        for k in worst.keys.sorted() { print(String(format: "LIMIT %@: %.4f  (%@)", k, worst[k]!.0, worst[k]!.1)) }
        if failures.isEmpty { print("OrbitT13 OK") } else {
            print("OrbitT13 FAILURES (\(failures.count)):"); failures.forEach { print("  - \($0)") }; exit(1)
        }
    }
}

extension RenderedSweepTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Rendered sweep")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { RenderedSweepTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "RenderedSweepTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "RenderedSweepTests-stderr.txt")
        }
    }
}
