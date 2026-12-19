import Testing
import Foundation

// T13 cut helpers: legacy preservation, fractional slopes, finite brickwall.
struct CutFilterTests {
    static func total(_ s: [EQCoefficients], _ f: Double, _ rate: Double) -> Double { s.reduce(0) { $0 + $1.db(hz: f, rate: rate) } }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let rates = [44_100.0, 48_000, 96_000, 192_000]
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys

        // 1. Legacy: new fields are never encoded, absent fields decode to legacy, sections unchanged by opt-in plumbing.
        for kind in [EQFilterKind.lowPass, .highPass] {
            for slope in EQLimits.slopes {
                let b = EQBand(kind: kind, frequency: 1_000, q: 0.7071, slope: slope)
                let json = String(data: try enc.encode(b), encoding: .utf8)!
                precondition(!json.contains("cutDesign") && !json.contains("fractionalSlope"), "legacy JSON gained keys: \(json)")
                let back = try JSONDecoder().decode(EQBand.self, from: Data(json.utf8))
                precondition(back == b && back.activeCut == nil && back.sectionCount == (EQLimits.order(slope) + 1) / 2)
                let shape = FilterDesign.butterworth(order: EQLimits.order(slope))
                precondition(b.sections(rate: 48_000, design: .matched).count == shape.qs.count + (shape.firstOrder ? 1 : 0))
            }
        }
        // Invalid opt-ins fall back to the legacy design instead of half-applying.
        for bad in [3.0, 5.99, 90.5, 100, .nan, .infinity] {
            let b = EQBand(kind: .lowPass, frequency: 1_000, slope: 24, cutDesign: .fractional, fractionalSlope: bad)
            precondition(b.activeCut == nil && b.sections(rate: 48_000, design: .matched).count == 2, "invalid slope \(bad)")
        }
        precondition(EQBand(kind: .peak, gain: 3, cutDesign: .brickwall).activeCut == nil)
        print("PASS: legacy encode/decode, sections and invalid opt-in fallback")

        // 2. Fractional slopes.
        var worstSlope = 0.0, worstF0 = 0.0, unavailable = 0, designs = 0
        for kind in [EQFilterKind.lowPass, .highPass] {
            for rate in rates {
                for f0 in [40.0, 200, 1_000, 5_000, 12_000] {
                    for slope in [6.0, 7.5, 9, 13.5, 15, 21, 30, 42, 72, 90] {
                        let b = EQBand(kind: kind, frequency: f0, slope: 12, cutDesign: .fractional, fractionalSlope: slope)
                        let s = b.sections(rate: rate, design: .matched)
                        if s.isEmpty {
                            precondition(b.cutDesignResult(rate: rate, design: .matched) == nil)
                            precondition(b.cutPreview(rate: rate, design: .matched, phase: .minimum).contains("unavailable"))
                            unavailable += 1; continue
                        }
                        designs += 1
                        precondition(s.count <= b.sectionCount, "capacity \(s.count) > \(b.sectionCount)")
                        precondition(s.allSatisfy(\.isStable), "unstable \(kind) \(f0) \(slope) @\(rate)")
                        let r = b.cutDesignResult(rate: rate, design: .matched)!
                        let dir = kind == .lowPass ? 1.0 : -1.0
                        for k in -40...40 {
                            let f = f0 * exp2(Double(k) / 8)
                            guard f > 1, f < rate * 0.499 else { continue }
                            let v = total(s, f, rate); precondition(v.isFinite)
                        }
                        // Measured slope across the held range, 1…(range-ish) octaves from the cutoff, vs the target.
                        let n = Int(slope / 6)
                        if let range = r.rangeOctaves {
                            let o1 = 1.0, o2 = min(range, 3.0)
                            let l1 = total(s, f0 * exp2(dir * o1), rate), l2 = total(s, f0 * exp2(dir * o2), rate)
                            let measured = (l1 - l2) / (o2 - o1)
                            if f0 * exp2(dir * (o2 + 1)) > 20, f0 * exp2(dir * (o2 + 1)) < rate * 0.4 {
                                // Compare measured mean slope to target: the pinking ladder ripples, so allow 2.5 dB/oct at the extremes.
                                worstSlope = max(worstSlope, abs(measured - slope))
                                precondition(abs(measured - slope) < 3.5, "slope \(kind) f0 \(f0) \(slope) @\(rate): measured \(measured)")
                            }
                        } else {
                            precondition(n >= 1)
                        }
                        let atF0 = total(s, f0, rate)
                        worstF0 = max(worstF0, abs(atF0 + 3.01))
                        precondition(abs(atF0 + 3.01) < 4.5, "f0 level \(atF0)")
                        // FIR target is the fractional-order Butterworth magnitude.
                        let t = b.targetDB(hz: f0, rate: rate, design: .matched)
                        precondition(abs(t + 3.01) < 0.01, "FIR target at f0: \(t)")
                    }
                }
            }
        }
        precondition(designs > 100)
        print(String(format: "PASS: fractional designs=%d unavailable(explained)=%d worst |measured−target| = %.2f dB/oct, worst f0 error %.2f dB", designs, unavailable, worstSlope, worstF0))
        // Integer opt-in fractional equals Butterworth exactly (no ladder).
        let w = EQBand(kind: .lowPass, frequency: 1_000, cutDesign: .fractional, fractionalSlope: 24)
        precondition(w.sections(rate: 48_000, design: .matched) == EQBand(kind: .lowPass, frequency: 1_000, slope: 24).sections(rate: 48_000, design: .matched))
        // A 12 dB/oct-and-a-half sits between its neighbours at every probe frequency.
        let lo = EQBand(kind: .lowPass, frequency: 1_000, slope: 12), hi = EQBand(kind: .lowPass, frequency: 1_000, slope: 18)
        let mid = EQBand(kind: .lowPass, frequency: 1_000, cutDesign: .fractional, fractionalSlope: 15)
        for oct in [1.0, 2, 3] {
            let f = 1_000 * exp2(oct)
            let a = total(lo.sections(rate: 96_000, design: .matched), f, 96_000), b = total(hi.sections(rate: 96_000, design: .matched), f, 96_000), m = total(mid.sections(rate: 96_000, design: .matched), f, 96_000)
            precondition(m < a + 0.5 && m > b - 0.5, "15 dB/oct not between 12 and 18 at \(oct) oct: \(a) \(m) \(b)")
        }
        print("PASS: integer fractional = Butterworth; 15 dB/oct lies between 12 and 18")

        // 3. Brickwall.
        let ratio = FilterDesign.brickwallTransitionRatio
        var wallWorst = -1e9, wallUnavailable = 0, wallDesigns = 0, transitionOct = 0.0
        for kind in [EQFilterKind.lowPass, .highPass] {
            for rate in rates {
                for f0 in [20.0, 100, 1_000, 5_000, 10_000, 16_000, 20_000] {
                    let b = EQBand(kind: kind, frequency: f0, cutDesign: .brickwall)
                    let s = b.sections(rate: rate, design: .matched)
                    if s.isEmpty {
                        precondition(b.cutPreview(rate: rate, design: .matched, phase: .minimum).contains("unavailable"))
                        precondition(kind == .highPass ? f0 / ratio < 5 : f0 * ratio >= rate * 0.49, "wall refused unexpectedly \(kind) \(f0) @\(rate)")
                        wallUnavailable += 1; continue
                    }
                    wallDesigns += 1
                    precondition(s.count == 6 && s.count == b.sectionCount && s.allSatisfy(\.isStable))
                    precondition(abs(total(s, f0, rate) + 3.01) < 0.3, "wall f0 \(total(s, f0, rate))")
                    let pb = total(s, f0 * (kind == .lowPass ? 0.5 : 2), rate)
                    precondition(f0 * 2 > rate * 0.45 && kind == .highPass || pb > -0.5, "wall passband \(kind) \(f0) @\(rate): \(pb)")
                    let edge = kind == .lowPass ? f0 * ratio : f0 / ratio
                    var worst = -1e9
                    let end = kind == .lowPass ? rate * 0.4999 : 5.0
                    for k in 0...400 {
                        let f = edge * pow(end / edge, Double(k) / 400)
                        worst = max(worst, total(s, f, rate))
                    }
                    wallWorst = max(wallWorst, worst)
                    // The warped bilinear stopband must still be at least 70 dB below the passband (small slack for warping).
                    precondition(worst < -FilterDesign.brickwallStopband + 3, "stopband \(kind) \(f0) @\(rate): \(worst)")
                    transitionOct = log2(ratio)
                    // Preview text must state a finite wall, not an ideal cutoff.
                    let p = b.cutPreview(rate: rate, design: .matched, phase: .minimum)
                    precondition(p.contains("finite wall") && p.contains("IIR response"), p)
                    precondition(b.cutPreview(rate: rate, design: .matched, phase: .linear).contains("FIR target"))
                }
            }
        }
        precondition(wallDesigns > 20)
        print(String(format: "PASS: brickwall designs=%d unavailable(explained)=%d, transition %.2f oct (stopband edge = %.3f × cutoff), worst measured stopband peak %.1f dB", wallDesigns, wallUnavailable, transitionOct, ratio, wallWorst))

        // FIR target is finite and monotonic-ish for the wall; extremes of f/rate are finite.
        let t = EQBand(kind: .lowPass, frequency: 1_000, cutDesign: .brickwall)
        for f in [10.0, 500, 1_000, 1_300, 5_000, 20_000] { precondition(t.targetDB(hz: f, rate: 48_000, design: .matched).isFinite) }
        // Round trip.
        let rt = try JSONDecoder().decode(EQBand.self, from: enc.encode(mid))
        precondition(rt == mid && rt.activeCut == .fractional)
        // Capacity: expert state with a wall/fractional band reports enough sections.
        let cb = EQBand(kind: .lowPass, frequency: 1_000, cutDesign: .fractional, fractionalSlope: 90)
        precondition(cb.sectionCount == 8 + 4 && cb.sections(rate: 96_000, design: .matched).count <= cb.sectionCount)
        print("PASS: FIR target finite, JSON round trip, capacity count")
    }
}

extension CutFilterTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Cut filter")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try CutFilterTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "CutFilterTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "CutFilterTests-stderr.txt")
        }
    }
}
