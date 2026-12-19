import Testing
import Foundation

// Measures every design law against its reference over 20 Hz–20 kHz (1/48 octave grid).
struct FilterDesignAccuracyTests {
    static let grid: [Double] = (0...480).map { 20 * pow(1_000, Double($0) / 480) }

    static func maxError(_ c: EQCoefficients, rate: Double, _ reference: (Double) -> Double) -> Double {
        grid.filter { $0 < rate * 0.5 }.reduce(0) { max($0, abs(c.db(hz: $1, rate: rate) - reference($1))) }
    }

    static func analogDB(_ kind: EQFilterKind, f0: Double, gain: Double, q: Double) -> (Double) -> Double {
        let proto = FilterDesign.analog(kind, gain: gain, q: q)!
        return { 10 * log10(max(1e-30, proto.power($0 / f0))) }
    }

    static func main() {
        var bell = try! JSONDecoder().decode(EQBand.self, from: Data(#"{"kind":"PK","gain":12,"q":2}"#.utf8))
        precondition(!bell.proportionalQ && bell.effectiveQ == 2)
        bell.proportionalQ = true
        let restored = try! JSONDecoder().decode(EQBand.self, from: JSONEncoder().encode(bell))
        precondition(restored == bell)
        for db in [-24.0, -12, 0, 6, 12, 24] {
            bell.gain = db
            var reference = bell; reference.proportionalQ = false; reference.q = 2 * (1 + abs(db) / 12)
            precondition(bell.effectiveQ == reference.q && bell.q == 2)
            for design in [EQDesign.classic, .matched, .autoEq] {
                for rate in [44100.0, 48000, 96000, 192000] {
                    precondition(bell.sections(rate: rate, design: design) == reference.sections(rate: rate, design: design))
                    precondition(bell.targetDB(hz: 1200, rate: rate, design: design) == reference.targetDB(hz: 1200, rate: rate, design: design))
                }
            }
        }
        bell.q = 20; precondition(bell.effectiveQ == 30)
        bell.kind = .highShelf; precondition(bell.effectiveQ == 20)
        print("PASS: proportional Q decoding, bounds, sections and FIR target")
        setvbuf(stdout, nil, _IONBF, 0)
        var matchedErrors: [Double] = [], classicErrors: [Double] = [], topMatched: [Double] = [], topClassic: [Double] = []
        var report: [String] = []
        for rate in [44_100.0, 48_000, 96_000] {
            for kind in [EQFilterKind.peak, .lowShelf, .highShelf] {
                for f0 in [100.0, 1_000, 5_000, 10_000, 14_000, 18_000] where f0 < rate * 0.45 {
                    for q in [0.5, 0.707, 1.41, 4] {
                        for gain in [-12.0, -6, 6, 12] {
                            let ref = analogDB(kind, f0: f0, gain: gain, q: q)
                            guard let m = FilterDesign.matched(kind, hz: f0, gain: gain, q: q, rate: rate),
                                  let c = FilterDesign.rbj(kind, hz: f0, gain: gain, q: q, rate: rate) else {
                                preconditionFailure("design failed \(kind) \(f0) \(q) \(gain) @\(rate)")
                            }
                            precondition(m.isStable, "unstable matched \(kind) \(f0)")
                            let em = maxError(m, rate: rate, ref), ec = maxError(c, rate: rate, ref)
                            precondition(em <= ec + 0.05, "matched worse than classic: \(kind) \(f0) q\(q) \(gain) @\(rate): \(em) vs \(ec)")
                            matchedErrors.append(em); classicErrors.append(ec)
                            if f0 >= 10_000 && rate < 50_000 && q <= 1.41 { topMatched.append(em); topClassic.append(ec) }
                            if f0 == 14_000 && q == 1.41 && gain == 6 && kind == .peak {
                                report.append(String(format: "  PK 14 kHz +6 dB Q1.41 @%.1f kHz: matched %.2f dB, classic %.2f dB max error", rate / 1000, em, ec))
                            }
                        }
                    }
                }
            }
        }
        func pct(_ v: [Double], _ p: Double) -> Double { let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }
        report.forEach { print($0) }
        print(String(format: "PASS: %d bell/shelf designs vs analog, max error median/p95/worst: matched %.2f/%.2f/%.2f dB, classic %.2f/%.2f/%.2f dB; matched never worse than classic",
                     matchedErrors.count, pct(matchedErrors, 0.5), pct(matchedErrors, 0.95), matchedErrors.max()!, pct(classicErrors, 0.5), pct(classicErrors, 0.95), classicErrors.max()!))
        print(String(format: "PASS: top octave (f0 10–18 kHz, 44.1/48 kHz, Q ≤ 1.41, %d designs) median error: matched %.2f dB vs classic %.2f dB",
                     topMatched.count, pct(topMatched, 0.5), pct(topClassic, 0.5)))
        precondition(pct(topMatched, 0.5) < pct(topClassic, 0.5) / 2)

        // AutoEq reference: the 44.1 kHz RBJ response must be reproduced at other device rates.
        var autoErrors: [Double] = [], naiveErrors: [Double] = []
        for rate in [48_000.0, 96_000] {
            for kind in [EQFilterKind.peak, .lowShelf, .highShelf] {
                for f0 in [60.0, 1_000, 6_000, 10_000, 15_000] {
                    for q in [0.7, 2, 5] {
                        for gain in [-9.0, 8] {
                            let target = FilterDesign.rbj(kind, hz: f0, gain: gain, q: q, rate: 44_100)!
                            let ref = { (f: Double) in target.db(hz: f, rate: 44_100) }
                            let a = FilterDesign.autoEqReference(kind, hz: f0, gain: gain, q: q, rate: rate)!
                            let naive = FilterDesign.rbj(kind, hz: f0, gain: gain, q: q, rate: rate)!
                            precondition(a.isStable)
                            let ea = maxError(a, rate: rate, ref), en = maxError(naive, rate: rate, ref)
                            precondition(ea <= en + 0.05, "AutoEq reference worse than naive: \(kind) \(f0) q\(q) \(gain) @\(rate): \(ea) vs \(en)")
                            autoErrors.append(ea); naiveErrors.append(en)
                        }
                    }
                }
            }
        }
        print(String(format: "PASS: AutoEq reference at 48/96 kHz vs AutoEq's own 44.1 kHz fit (%d filters), median/p95/worst: %.2f/%.2f/%.2f dB; plain RBJ at device rate %.2f/%.2f/%.2f dB",
                     autoErrors.count, pct(autoErrors, 0.5), pct(autoErrors, 0.95), autoErrors.max()!, pct(naiveErrors, 0.5), pct(naiveErrors, 0.95), naiveErrors.max()!))
        precondition(pct(autoErrors, 0.95) < pct(naiveErrors, 0.95) / 2)

        // Slopes: Butterworth asymptotes and −3 dB point.
        precondition(EQLimits.slopes.contains(96) && EQLimits.order(96) == 16, "96 dB/oct requires order 16")
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000] {
            for kind in [EQFilterKind.highPass, .lowPass] {
                for hz in [20.0, 1000, 18000] {
                    let b = EQBand(kind: kind, frequency: hz, slope: 96)
                    for design in [EQDesign.classic, .matched, .autoEq] {
                        let stages = b.sections(rate: rate, design: design)
                        precondition(stages.count == 8 && stages.allSatisfy(\.isStable))
                        for phase in [EQPhase.minimum, .linear] {
                            let text = b.cutPreview(rate: rate, design: design, phase: phase)
                            precondition(text.contains("dB/oct") && !text.contains("nan") && !text.contains("inf"), text)
                        }
                    }
                }
            }
        }
        for slope in EQLimits.slopes {
            for kind in [EQFilterKind.highPass, .lowPass] {
                let band = EQBand(kind: kind, frequency: 1_000, q: 0.7071, slope: slope)
                let s = band.sections(rate: 48_000, design: .matched)
                precondition(s.count == band.sectionCount && s.allSatisfy(\.isStable))
                func db(_ f: Double) -> Double { s.reduce(0) { $0 + $1.db(hz: f, rate: 48_000) } }
                precondition(abs(db(1_000) + 3.01) < 0.15, "\(kind) \(slope) at f0: \(db(1_000))")
                let (near, far) = kind == .highPass ? (125.0, 62.5) : (4_000.0, 8_000.0)
                let perOctave = db(near) - db(far)
                precondition(abs(perOctave - Double(slope)) < 1.0, "\(kind) \(slope) dB/oct measured \(perOctave)")
            }
        }
        print("PASS: LP/HP 6–96 dB/oct: −3 dB at f0 and measured slope within 1 dB/oct")

        let notch = EQBand(kind: .notch, frequency: 3_000, q: 4).sections(rate: 48_000, design: .matched)[0]
        precondition(notch.db(hz: 3_000, rate: 48_000) < -60 && abs(notch.db(hz: 50, rate: 48_000)) < 0.05)
        let bp = EQBand(kind: .bandPass, frequency: 2_000, q: 2).sections(rate: 48_000, design: .matched)[0]
        precondition(abs(bp.db(hz: 2_000, rate: 48_000)) < 0.05 && bp.db(hz: 100, rate: 48_000) < -25)
        let tilt = EQBand(kind: .tilt, frequency: 1_000, gain: 6).sections(rate: 48_000, design: .matched)[0]
        precondition(abs(tilt.db(hz: 1_000, rate: 48_000)) < 0.1 && tilt.db(hz: 20, rate: 48_000) < -2.7 && tilt.db(hz: 20_000, rate: 48_000) > 2.7)
        print("PASS: notch depth, band-pass peak, tilt pivot and extremes")
    }
}

extension FilterDesignAccuracyTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Filter design accuracy")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { FilterDesignAccuracyTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "FilterDesignAccuracyTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "FilterDesignAccuracyTests-stderr.txt")
        }
    }
}
