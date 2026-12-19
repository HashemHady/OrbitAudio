import Testing
import Foundation

enum SoftKneeTests {
    private static var failures: [String] = []

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)

        var state = EQState(); state.enabled = true; state.autoHeadroom = false; state.levelMatch = false; state.left.mode = .expert
        var b = EQBand(kind: .peak, frequency: 3000, gain: 0, q: 1)
        b.dynamics = try! JSONDecoder().decode(EQDynamics.self, from: Data("{}".utf8))
        precondition(b.dynamics.knee == 0)
        b.dynamics.enabled = true; b.dynamics.knee = 12; b.dynamics.threshold = -20; b.dynamics.ratio = 2
        state.left.expert = [b]
        let dyn = DynamicEQ(); dyn.update(state, rate: 48000)
        var x = (0..<48000).map { Float(0.1*sin(Double($0)*Double.pi/8)) }; var y = x
        x.withUnsafeMutableBufferPointer { a in y.withUnsafeMutableBufferPointer { b in
            for i in stride(from: 0, to: 48000, by: 256) { dyn.process(a.baseAddress!+i,b.baseAddress!+i,min(256,48000-i)) }
        } }
        let attenuation = 20*log10(Double(x.suffix(4800).max()!)/0.1)
        precondition(abs(attenuation + 0.75) < 0.15)
        print("Soft knee at threshold:",attenuation,"dB")
        testKnownValuesWidth12()
        testBoundaryContinuityAndDerivative()
        testMonotonicity()
        testInvalidInputs()
        testWidthLimit()

        if failures.isEmpty {
            print("SoftKneeTests: PASS")
        } else {
            for failure in failures {
                fputs("FAIL: \(failure)\n", stderr)
            }
            exit(1)
        }
    }

    private static func expect(
        _ condition: Bool,
        _ message: @autoclosure () -> String
    ) {
        if !condition {
            failures.append(message())
        }
    }

    private static func expectClose(
        _ actual: Double,
        _ expected: Double,
        tolerance: Double,
        _ label: @autoclosure () -> String
    ) {
        let diff = abs(actual - expected)
        if !(actual.isFinite && diff <= tolerance) {
            failures.append(
                "\(label()): expected \(expected) +/- \(tolerance), got \(actual) (diff \(diff))"
            )
        }
    }

    private static func testKnownValuesWidth12() {
        let w = 12.0
        expectClose(OrbitKnee.overDB(-6.0, width: w), 0.0, tolerance: 1e-12, "width 12 at -6 dB")
        expectClose(OrbitKnee.overDB(0.0, width: w), 1.5, tolerance: 1e-12, "width 12 at 0 dB")
        expectClose(OrbitKnee.overDB(6.0, width: w), 6.0, tolerance: 1e-12, "width 12 at +6 dB")

        expect(OrbitKnee.overDB(-6.0, width: w) == 0.0, "width 12 exact 0 at -W/2")
        expect(OrbitKnee.overDB(6.0, width: w) == 6.0, "width 12 exact over at +W/2")
        expect(OrbitKnee.overDB(-12.0, width: w) == 0.0, "width 12 below -W/2 returns 0")
        expect(OrbitKnee.overDB(18.0, width: w) == 18.0, "width 12 above +W/2 returns over unscaled")
        expectClose(OrbitKnee.overDB(-3.0, width: w), 0.375, tolerance: 1e-12, "width 12 at -3 dB")
        expectClose(OrbitKnee.overDB(3.0, width: w), 3.375, tolerance: 1e-12, "width 12 at +3 dB")

        // Hard knee (width 0): max(0, over), with no ratio or range clamp.
        expect(OrbitKnee.overDB(-6.0, width: 0.0) == 0.0, "width 0 at -6 dB")
        expect(OrbitKnee.overDB(0.0, width: 0.0) == 0.0, "width 0 at 0 dB")
        expect(OrbitKnee.overDB(6.0, width: 0.0) == 6.0, "width 0 at +6 dB")
        expect(OrbitKnee.overDB(30.0, width: 0.0) == 30.0, "width 0 at +30 dB")
    }

    private static func testBoundaryContinuityAndDerivative() {
        let eps = 1e-5
        for width in [1.0, 6.0, 12.0, 24.0] {
            let half = 0.5 * width

            // Lower boundary: over = -W/2 (value 0, slope 0).
            let lo = -half
            let loMinus = OrbitKnee.overDB(lo - eps, width: width)
            let loAt = OrbitKnee.overDB(lo, width: width)
            let loPlus = OrbitKnee.overDB(lo + eps, width: width)
            expect(loMinus == 0.0 && loAt == 0.0, "width \(width) lower boundary exact zero")
            expectClose(loPlus, loAt, tolerance: eps, "width \(width) lower boundary continuity")

            let loLeftSlope = (loAt - loMinus) / eps
            let loRightSlope = (loPlus - loAt) / eps
            expectClose(loLeftSlope, 0.0, tolerance: 1e-9, "width \(width) lower left derivative")
            expectClose(loRightSlope, 0.0, tolerance: eps, "width \(width) lower right derivative")
            expectClose(loRightSlope, loLeftSlope, tolerance: eps, "width \(width) lower derivative match")

            // Upper boundary: over = +W/2 (value W/2, slope 1).
            let hi = half
            let hiMinus = OrbitKnee.overDB(hi - eps, width: width)
            let hiAt = OrbitKnee.overDB(hi, width: width)
            let hiPlus = OrbitKnee.overDB(hi + eps, width: width)
            expect(hiAt == hi, "width \(width) upper boundary exact over")
            expectClose(hiMinus, hiAt, tolerance: 1.01 * eps, "width \(width) upper left continuity")
            expectClose(hiPlus, hiAt, tolerance: 1.01 * eps, "width \(width) upper right continuity")
            expectClose(hiMinus, hi - eps, tolerance: 1e-9, "width \(width) upper quadratic tangency")

            let hiLeftSlope = (hiAt - hiMinus) / eps
            let hiRightSlope = (hiPlus - hiAt) / eps
            expectClose(hiLeftSlope, 1.0, tolerance: eps, "width \(width) upper left derivative")
            expectClose(hiRightSlope, 1.0, tolerance: 1e-8, "width \(width) upper right derivative")
            expectClose(hiRightSlope, hiLeftSlope, tolerance: eps, "width \(width) upper derivative match")
        }
    }

    private static func testMonotonicity() {
        for width in [0.0, 0.5, 1.0, 6.0, 12.0, 24.0] {
            let half = 0.5 * width
            var prev = -Double.infinity
            var prevOver = -Double.infinity
            for step in -600...600 {
                let over = Double(step) * 0.05
                let y = OrbitKnee.overDB(over, width: width)
                expect(y.isFinite && y >= 0.0, "width \(width) over \(over) must be finite and >= 0, got \(y)")
                expect(y >= prev, "width \(width) non-monotonic: f(\(over))=\(y) < f(\(prevOver))=\(prev)")
                if over > -half && prevOver >= -half {
                    expect(y > prev, "width \(width) not strictly increasing above -W/2: f(\(over))=\(y) <= f(\(prevOver))=\(prev)")
                }
                prev = y
                prevOver = over
            }
        }

        // ULP-level monotonicity right across both knee boundaries.
        for width in [1.0, 3.0, 7.0, 12.0, 17.3, 24.0] {
            let half = 0.5 * width
            let lo = -half
            let hi = half
            let loSeq = [lo.nextDown, lo, lo.nextUp].map { OrbitKnee.overDB($0, width: width) }
            expect(loSeq[0] <= loSeq[1] && loSeq[1] <= loSeq[2], "width \(width) ULP monotonicity at -W/2: \(loSeq)")
            let hiSeq = [hi.nextDown, hi, hi.nextUp].map { OrbitKnee.overDB($0, width: width) }
            expect(hiSeq[0] <= hiSeq[1] && hiSeq[1] <= hiSeq[2], "width \(width) ULP monotonicity at +W/2: \(hiSeq)")
        }

        // Non-decreasing in width for fixed over-threshold level.
        for over in [-10.0, -3.0, 0.0, 3.0, 10.0] {
            var prev = -Double.infinity
            for step in 0...48 {
                let width = Double(step) * 0.5
                let y = OrbitKnee.overDB(over, width: width)
                expect(y >= prev, "over \(over) non-monotonic in width \(width): \(y) < \(prev)")
                prev = y
            }
        }
    }

    private static func testInvalidInputs() {
        let nonFiniteOvers: [Double] = [.nan, .infinity, -.infinity]
        let sampleWidths: [Double] = [.nan, -.infinity, -12.0, 0.0, 12.0, 24.0, 48.0, .infinity]
        for over in nonFiniteOvers {
            for width in sampleWidths {
                let y = OrbitKnee.overDB(over, width: width)
                expect(y == 0.0 && y.isFinite, "nonfinite over \(over) width \(width) expected 0, got \(y)")
            }
        }

        // Invalid widths (non-finite or negative) fall back to 0 (hard knee).
        let invalidWidths: [Double] = [.nan, .infinity, -.infinity, -1e9, -12.0, -0.5, -0.0]
        let probeOvers: [Double] = [-24.0, -6.0, -0.0, 0.0, 0.25, 6.0, 30.0]
        for width in invalidWidths {
            for over in probeOvers {
                let expected = over > 0.0 ? over : 0.0
                let actual = OrbitKnee.overDB(over, width: width)
                expect(
                    actual.isFinite && actual == expected,
                    "invalid width \(width) over \(over) expected \(expected), got \(actual)"
                )
            }
        }

        // Subnormal positive width stays finite, non-negative, and monotonic.
        let tiny = Double.leastNonzeroMagnitude
        let tinyNeg = OrbitKnee.overDB(-1.0, width: tiny)
        let tinyZero = OrbitKnee.overDB(0.0, width: tiny)
        let tinyPos = OrbitKnee.overDB(1.0, width: tiny)
        expect(tinyNeg == 0.0 && tinyZero == 0.0 && tinyPos == 1.0, "subnormal width values: \(tinyNeg), \(tinyZero), \(tinyPos)")
    }

    private static func testWidthLimit() {
        expectClose(OrbitKnee.overDB(-12.0, width: 24.0), 0.0, tolerance: 1e-12, "width 24 at -12 dB")
        expectClose(OrbitKnee.overDB(0.0, width: 24.0), 3.0, tolerance: 1e-12, "width 24 at 0 dB")
        expectClose(OrbitKnee.overDB(12.0, width: 24.0), 12.0, tolerance: 1e-12, "width 24 at +12 dB")

        let overLimitWidths: [Double] = [24.0001, 25.0, 36.0, 100.0, 1e9, .greatestFiniteMagnitude]
        let probeOvers: [Double] = [-20.0, -12.0, -6.0, 0.0, 6.0, 12.0, 20.0]
        for width in overLimitWidths {
            for over in probeOvers {
                let capped = OrbitKnee.overDB(over, width: width)
                let limit = OrbitKnee.overDB(over, width: 24.0)
                expect(
                    capped.bitPattern == limit.bitPattern,
                    "width \(width) at over \(over) expected clamped 24 dB result \(limit), got \(capped)"
                )
            }
        }

        // Positive infinity is invalid (uses 0), distinct from the 24 dB clamp.
        expect(OrbitKnee.overDB(0.0, width: .infinity) == 0.0, "+inf width at 0 dB must use 0, not 24")
        expect(OrbitKnee.overDB(6.0, width: .infinity) == 6.0, "+inf width at 6 dB must use 0, not 24")
    }
}

extension SoftKneeTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Soft knee")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { SoftKneeTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SoftKneeTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SoftKneeTests-stderr.txt")
        }
    }
}
