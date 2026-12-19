import Testing
import Foundation

enum ResponseSpectrumTests {
    private static var failures: [String] = []

    static func main() {
        testDelay()
        testNearNull()
        testKnownFIR()

        if failures.isEmpty {
            print("ResponseSpectrumTests: all checks passed.")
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
        if !(diff <= tolerance) {
            failures.append(
                "\(label()): expected \(expected) ± \(tolerance), got \(actual) (diff \(diff))"
            )
        }
    }

    private static func testDelay() {
        let rate = 48_000.0
        let n = 1024
        let latency = 64

        // 1. Pure algorithmic delay is removed completely; unit impulse normalizes to 0 dB.
        var aligned = [Float](repeating: 0.0, count: n)
        aligned[latency] = 1.0

        let alignedPoints = ResponseSpectrum.analyze(
            impulse: aligned,
            rate: rate,
            latencyFrames: latency
        )
        expect(alignedPoints.count == n / 2 - 1, "delay: expected \(n / 2 - 1) positive non-Nyquist bins, got \(alignedPoints.count)")

        if let first = alignedPoints.first, let last = alignedPoints.last {
            expectClose(first.hz, rate / Double(n), tolerance: 1e-9, "delay: first bin hz")
            expectClose(last.hz, Double(n / 2 - 1) * rate / Double(n), tolerance: 1e-9, "delay: last bin hz")
        }

        for (index, point) in alignedPoints.enumerated() {
            let bin = index + 1
            expectClose(point.db, 0.0, tolerance: 1e-6, "delay aligned db[bin \(bin)]")
            guard let phase = point.phaseRadians, let delay = point.groupDelayMS else {
                failures.append("delay aligned: unexpected nil phase/delay at bin \(bin)")
                break
            }
            expectClose(phase, 0.0, tolerance: 1e-6, "delay aligned phase[bin \(bin)]")
            expectClose(delay, 0.0, tolerance: 1e-6, "delay aligned groupDelayMS[bin \(bin)]")
        }

        // 2. Residual delay beyond algorithmic latency unwraps across multiple 2pi cycles.
        let residualFrames = 12
        var delayed = [Float](repeating: 0.0, count: n)
        delayed[latency + residualFrames] = 0.5

        let delayedPoints = ResponseSpectrum.analyze(
            impulse: delayed,
            rate: rate,
            latencyFrames: latency
        )
        let expectedDB = 20.0 * log10(0.5)
        let expectedDelayMS = Double(residualFrames) * 1000.0 / rate

        expect(delayedPoints.count == n / 2 - 1, "delay residual: bin count")
        for (index, point) in delayedPoints.enumerated() {
            let bin = index + 1
            let expectedPhase = -Double(residualFrames) * 2.0 * .pi * Double(bin) / Double(n)
            expectClose(point.db, expectedDB, tolerance: 1e-6, "delay residual db[bin \(bin)]")
            guard let phase = point.phaseRadians, let delay = point.groupDelayMS else {
                failures.append("delay residual: unexpected nil phase/delay at bin \(bin)")
                break
            }
            expectClose(phase, expectedPhase, tolerance: 1e-5, "delay residual phase[bin \(bin)]")
            expectClose(delay, expectedDelayMS, tolerance: 1e-6, "delay residual groupDelayMS[bin \(bin)]")
        }
    }

    private static func testNearNull() {
        let rate = 48_000.0
        let n = 1024
        let nullBinIndex = (n / 4) - 1 // k = 256 -> fs / 4 = 12 kHz

        // 1. Deep near-null comb filter: H(fs/4) = 0.5 - 0.4999 = 1e-4 (-80 dB).
        var nearNull = [Float](repeating: 0.0, count: n)
        nearNull[0] = 0.5
        nearNull[2] = 0.4999

        let nearNullPoints = ResponseSpectrum.analyze(
            impulse: nearNull,
            rate: rate,
            latencyFrames: 0
        )
        let expectedCount = n / 2 - 1
        expect(nearNullPoints.count == expectedCount, "nearNull: bin count")
        guard nearNullPoints.count == expectedCount else { return }

        let dipPoint = nearNullPoints[nullBinIndex]
        expectClose(dipPoint.hz, rate / 4.0, tolerance: 1e-9, "nearNull: dip bin hz")
        expect(dipPoint.db.isFinite, "nearNull: dip db must be finite")
        expectClose(dipPoint.db, -80.0, tolerance: 0.1, "nearNull: dip db")
        expect(dipPoint.phaseRadians == nil, "nearNull: phase must be masked at near-null")
        expect(dipPoint.groupDelayMS == nil, "nearNull: group delay must be masked at near-null")

        // Away from the null, phase and group delay remain populated and accurate.
        let expectedPassbandDelayMS = 1000.0 / rate
        for bin in [16, 496] {
            let point = nearNullPoints[bin - 1]
            expect(point.phaseRadians != nil, "nearNull: expected non-nil phase at bin \(bin)")
            if let delay = point.groupDelayMS {
                expectClose(delay, expectedPassbandDelayMS, tolerance: 1e-4, "nearNull: passband delay[bin \(bin)]")
            } else {
                failures.append("nearNull: expected non-nil group delay at bin \(bin)")
            }
        }

        // 2. Exact null comb filter: H(fs/4) = 0 -> finite floored dB and masked phase/delay.
        var exactNull = [Float](repeating: 0.0, count: n)
        exactNull[0] = 0.5
        exactNull[2] = 0.5

        let exactNullPoints = ResponseSpectrum.analyze(
            impulse: exactNull,
            rate: rate,
            latencyFrames: 0
        )
        expect(exactNullPoints.count == expectedCount, "exactNull: bin count")
        guard exactNullPoints.count == expectedCount else { return }
        let zeroPoint = exactNullPoints[nullBinIndex]
        expect(zeroPoint.db.isFinite && zeroPoint.db < -120.0, "exactNull: expected finite dB < -120, got \(zeroPoint.db)")
        expect(zeroPoint.phaseRadians == nil, "exactNull: phase must be masked")
        expect(zeroPoint.groupDelayMS == nil, "exactNull: group delay must be masked")

        for bin in [64, 384] {
            let point = exactNullPoints[bin - 1]
            if let delay = point.groupDelayMS {
                expectClose(delay, expectedPassbandDelayMS, tolerance: 1e-6, "exactNull: valid delay[bin \(bin)]")
            } else {
                failures.append("exactNull: expected non-nil group delay at bin \(bin)")
            }
        }
    }

    private static func testKnownFIR() {
        let rate = 48_000.0
        let n = 1024

        // 1. Symmetric 3-tap linear-phase FIR [0.25, 0.5, 0.25] with latencyFrames = 1.
        // Aligned response: H(w) = 0.5 + 0.5 * cos(w), zero phase, zero group delay.
        var symmetricFIR = [Float](repeating: 0.0, count: n)
        symmetricFIR[0] = 0.25
        symmetricFIR[1] = 0.5
        symmetricFIR[2] = 0.25

        let symPoints = ResponseSpectrum.analyze(
            impulse: symmetricFIR,
            rate: rate,
            latencyFrames: 1
        )
        let expectedCount = n / 2 - 1
        expect(symPoints.count == expectedCount, "knownFIR symmetric: bin count")
        guard symPoints.count == expectedCount else { return }

        for bin in stride(from: 1, through: 450, by: 7) {
            let point = symPoints[bin - 1]
            let omega = 2.0 * .pi * Double(bin) / Double(n)
            let expectedMag = 0.5 + 0.5 * cos(omega)
            let expectedDB = 20.0 * log10(expectedMag)

            expectClose(point.db, expectedDB, tolerance: 1e-5, "knownFIR symmetric db[bin \(bin)]")
            guard let phase = point.phaseRadians, let delay = point.groupDelayMS else {
                failures.append("knownFIR symmetric: unexpected nil phase/delay at bin \(bin)")
                break
            }
            expectClose(phase, 0.0, tolerance: 1e-6, "knownFIR symmetric phase[bin \(bin)]")
            expectClose(delay, 0.0, tolerance: 1e-6, "knownFIR symmetric delay[bin \(bin)]")
        }

        // Verify -6.0206 dB magnitude at fs/4.
        expectClose(symPoints[n / 4 - 1].db, 20.0 * log10(0.5), tolerance: 1e-5, "knownFIR symmetric fs/4 db")

        // 2. Asymmetric minimum-phase 2-tap FIR [1.0, 0.5] with latencyFrames = 0.
        // H(w) = 1 + 0.5 e^{-jw}, minimum |H| = 0.5 (no nulls).
        var minPhaseFIR = [Float](repeating: 0.0, count: n)
        minPhaseFIR[0] = 1.0
        minPhaseFIR[1] = 0.5

        let minPhasePoints = ResponseSpectrum.analyze(
            impulse: minPhaseFIR,
            rate: rate,
            latencyFrames: 0
        )
        expect(minPhasePoints.count == n / 2 - 1, "knownFIR minPhase: bin count")

        for (index, point) in minPhasePoints.enumerated() {
            let bin = index + 1
            let omega = 2.0 * .pi * Double(bin) / Double(n)
            let expectedMag = sqrt(1.25 + cos(omega))
            let expectedDB = 20.0 * log10(expectedMag)
            let expectedPhase = atan2(-0.5 * sin(omega), 1.0 + 0.5 * cos(omega))
            let expectedDelaySamples = (0.5 * cos(omega) + 0.25) / (1.25 + cos(omega))
            let expectedDelayMS = expectedDelaySamples * 1000.0 / rate

            expectClose(point.db, expectedDB, tolerance: 1e-5, "knownFIR minPhase db[bin \(bin)]")
            guard let phase = point.phaseRadians, let delay = point.groupDelayMS else {
                failures.append("knownFIR minPhase: unexpected nil phase/delay at bin \(bin)")
                break
            }
            expectClose(phase, expectedPhase, tolerance: 1e-6, "knownFIR minPhase phase[bin \(bin)]")
            expectClose(delay, expectedDelayMS, tolerance: 1e-6, "knownFIR minPhase delay[bin \(bin)]")
        }
    }
}

extension ResponseSpectrumTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Response spectrum")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ResponseSpectrumTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ResponseSpectrumTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ResponseSpectrumTests-stderr.txt")
        }
    }
}
