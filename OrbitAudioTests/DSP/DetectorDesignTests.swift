import Testing
import Foundation

enum DetectorDesignTests {
    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition {
            fail(message())
        }
    }

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        var band = EQBand(kind: .peak, frequency: 500, gain: 0, q: 4)
        band.dynamics.enabled = true; band.dynamics.customDetector = true
        band.dynamics.detectorHz = 6000; band.dynamics.detectorQ = 4
        band.dynamics.threshold = -24; band.dynamics.range = 6
        var state = EQState(); state.enabled = true; state.left.mode = .expert; state.left.expert = [band]
        let engine = DynamicEQ(); engine.update(state, rate: 48000)
        func probe(_ trigger: Double) -> Double {
            var sum = 0.0
            for block in 0..<100 {
                var left = [Float](repeating: 0, count: 480)
                for i in left.indices {
                    let t = 2 * Double.pi * Double(i) / 48000
                    left[i] = Float(0.125 * sin(500*t) + trigger * sin(6000*t))
                }
                var right = left
                left.withUnsafeMutableBufferPointer { a in right.withUnsafeMutableBufferPointer { b in engine.process(a.baseAddress!, b.baseAddress!, 480) } }
                if block >= 90 { for i in left.indices { sum += Double(left[i])*sin(2 * Double.pi * Double(i)/96) } }
            }
            return 20*log10(abs(sum)/300)
        }
        let quiet = probe(0), active = probe(0.5)
        print("500 Hz gain, 6 kHz trigger off/on:",quiet,active)
        expect(abs(quiet)<0.1 && abs(active+6)<0.2, "independent sidechain failed")

        // 1. Reference response: 6000 Hz, Q 4 @ 48000 Hz.
        guard let ref = DetectorDesign.custom(hz: 6_000, q: 4, rate: 48_000) else {
            fail("6000 Hz Q4 @48000 returned nil")
        }
        expect(ref.isStable, "6000 Hz Q4 @48000 must be stable")
        if let rbj = FilterDesign.rbj(.bandPass, hz: 6_000, gain: 0, q: 4, rate: 48_000) {
            expect(ref == rbj, "custom detector must match FilterDesign.rbj(.bandPass, gain: 0)")
        } else {
            fail("FilterDesign.rbj reference unexpectedly returned nil")
        }

        let centerDB = ref.db(hz: 6_000, rate: 48_000)
        expect(
            centerDB.isFinite && abs(centerDB) <= 0.1,
            "6000 Hz center response expected 0 +/- 0.1 dB, got \(centerDB) dB"
        )

        let lowDB = ref.db(hz: 500, rate: 48_000)
        expect(
            lowDB.isFinite && lowDB < -25.0,
            "500 Hz response expected below -25 dB, got \(lowDB) dB"
        )

        let highDB = ref.db(hz: 18_000, rate: 48_000)
        expect(
            highDB.isFinite && highDB < -20.0,
            "18000 Hz response expected below -20 dB, got \(highDB) dB"
        )

        // 2. Valid boundary inputs across rates, frequencies, and Q.
        let validCases: [(hz: Double, q: Double, rate: Double)] = [
            (10.0, 0.3, 48_000.0),
            (20_000.0, 20.0, 48_000.0),
            (20_000.0, 4.0, 44_100.0),
            (1_000.0, 0.3, 96_000.0),
            (1_000.0, 20.0, 192_000.0),
            (10.0, 1.0, 1_000.0),
            (489.0, 1.0, 1_000.0),
            (9_799.0, 2.0, 20_000.0),
            (10.0, 20.0, 1_000_000.0),
            (20_000.0, 0.3, 1_000_000.0)
        ]
        for c in validCases {
            guard let coeffs = DetectorDesign.custom(hz: c.hz, q: c.q, rate: c.rate) else {
                fail("valid case returned nil: hz=\(c.hz) q=\(c.q) rate=\(c.rate)")
            }
            expect(coeffs.isStable, "valid case unstable: hz=\(c.hz) q=\(c.q) rate=\(c.rate)")
            let peakDB = coeffs.db(hz: c.hz, rate: c.rate)
            expect(
                peakDB.isFinite && abs(peakDB) <= 0.1,
                "center gain out of 0 +/- 0.1 dB for hz=\(c.hz) q=\(c.q) rate=\(c.rate): got \(peakDB)"
            )
        }

        // 3. Invalid and non-finite inputs must return nil.
        let invalidCases: [(label: String, hz: Double, q: Double, rate: Double)] = [
            ("hz below 10", 9.999, 4.0, 48_000.0),
            ("hz zero", 0.0, 4.0, 48_000.0),
            ("hz negative", -100.0, 4.0, 48_000.0),
            ("hz above 20000", 20_000.001, 4.0, 96_000.0),
            ("hz at 0.49*rate (1k)", 490.0, 1.0, 1_000.0),
            ("hz above 0.49*rate (1k)", 495.0, 1.0, 1_000.0),
            ("hz at 0.49*rate (20k)", 9_800.0, 2.0, 20_000.0),
            ("hz at 0.49*rate (40k)", 19_600.0, 2.0, 40_000.0),
            ("hz <= 20k but > 0.49*rate (40k)", 20_000.0, 2.0, 40_000.0),
            ("hz NaN", .nan, 4.0, 48_000.0),
            ("hz +inf", .infinity, 4.0, 48_000.0),
            ("hz -inf", -.infinity, 4.0, 48_000.0),
            ("q below 0.3", 6_000.0, 0.2999, 48_000.0),
            ("q zero", 6_000.0, 0.0, 48_000.0),
            ("q negative", 6_000.0, -1.0, 48_000.0),
            ("q above 20", 6_000.0, 20.0001, 48_000.0),
            ("q NaN", 6_000.0, .nan, 48_000.0),
            ("q +inf", 6_000.0, .infinity, 48_000.0),
            ("q -inf", 6_000.0, -.infinity, 48_000.0),
            ("rate below valid", 100.0, 1.0, 999.999),
            ("rate zero", 100.0, 1.0, 0.0),
            ("rate negative", 100.0, 1.0, -48_000.0),
            ("rate above valid", 6_000.0, 4.0, 1_000_000.001),
            ("rate NaN", 6_000.0, 4.0, .nan),
            ("rate +inf", 6_000.0, 4.0, .infinity),
            ("rate -inf", 6_000.0, 4.0, -.infinity),
            ("all NaN", .nan, .nan, .nan)
        ]
        for c in invalidCases {
            expect(
                DetectorDesign.custom(hz: c.hz, q: c.q, rate: c.rate) == nil,
                "invalid case '\(c.label)' must return nil (hz=\(c.hz) q=\(c.q) rate=\(c.rate))"
            )
        }

        print(String(
            format: "PASS: DetectorDesignTests (6000 Hz Q4 @48000: center %.4f dB, 500 Hz %.2f dB, 18000 Hz %.2f dB; %d valid, %d invalid)",
            centerDB, lowDB, highDB, validCases.count, invalidCases.count
        ))
    }
}

extension DetectorDesignTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Detector design")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { DetectorDesignTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "DetectorDesignTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "DetectorDesignTests-stderr.txt")
        }
    }
}
