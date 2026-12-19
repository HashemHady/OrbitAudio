import Testing
import Foundation

enum AutoThresholdTests {
    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fail(message)
        }
    }

    private static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ message: String,
        tolerance: Double = 1e-12
    ) {
        expect(
            actual.isFinite && abs(actual - expected) <= tolerance,
            "\(message): expected \(expected), got \(actual)"
        )
    }

    static func main() {
        let rate = 48_000.0
        let tickFrames = 16
        let ticksPerSecond = 3_000 // 48_000 / 16

        // 1. Silence start: before any finite level > -80 dB, return -24 dB and do not seed baseline.
        do {
            var tracker = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(tracker.update(levelDB: -120.0, offsetDB: 6.0), -24.0, "silence -120 dB before signal")
            expectApprox(tracker.update(levelDB: -80.0, offsetDB: 6.0), -24.0, "exact -80 dB boundary ignored before signal")
            expectApprox(tracker.update(levelDB: -80.001, offsetDB: -10.0), -24.0, "below -80 dB before signal")
            expectApprox(tracker.update(levelDB: -.infinity, offsetDB: 12.0), -24.0, "-inf before signal")
            expectApprox(tracker.update(levelDB: .nan, offsetDB: .nan), -24.0, "NaN before signal")
            expectApprox(tracker.update(levelDB: .infinity, offsetDB: 0.0), -24.0, "+inf before signal")
            for _ in 0..<1_000 {
                expectApprox(tracker.update(levelDB: -90.0, offsetDB: 6.0), -24.0, "sustained silence before signal")
            }
            // First finite non-silent level initializes the baseline immediately rather than blending from silence.
            expectApprox(tracker.update(levelDB: -40.0, offsetDB: 0.0), -40.0, "first valid level initializes baseline directly")
        }

        // 2. -30 dB with +6 dB offset yields -24 dB; silence after signal holds; output clamps -60...0 dB.
        do {
            var tracker = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(tracker.update(levelDB: -100.0, offsetDB: 6.0), -24.0, "pre-signal silence")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "-30 dB with +6 dB yields -24 dB")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: 0.0), -30.0, "baseline is -30 dB")
            for _ in 0..<ticksPerSecond {
                expectApprox(tracker.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "steady -30 dB holds -24 dB")
            }
            // Silence (<= -80 dB) after signal holds the baseline.
            for _ in 0..<(2 * ticksPerSecond) {
                expectApprox(tracker.update(levelDB: -80.0, offsetDB: 6.0), -24.0, "exact -80 dB holds baseline")
                expectApprox(tracker.update(levelDB: -120.0, offsetDB: 6.0), -24.0, "-120 dB holds baseline")
            }
            expectApprox(tracker.update(levelDB: -95.0, offsetDB: 0.0), -30.0, "held baseline remains -30 dB")

            // Output clamping to -60...0 dB while preserving unclamped baseline.
            var low = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(low.update(levelDB: -75.0, offsetDB: 0.0), -60.0, "lower clamp -60 dB")
            expectApprox(low.update(levelDB: -75.0, offsetDB: 20.0), -55.0, "baseline tracks below -60 dB before offset")

            var high = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(high.update(levelDB: -4.0, offsetDB: 10.0), 0.0, "upper clamp 0 dB")
            expectApprox(high.update(levelDB: -4.0, offsetDB: -6.0), -10.0, "baseline tracks above clamp boundary with negative offset")
        }

        // 3. One loud burst causes no rapid rise.
        do {
            var singleTick = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(singleTick.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "seed for single-tick burst")
            let afterOneTick = singleTick.update(levelDB: 0.0, offsetDB: 6.0)
            expect(afterOneTick > -24.0 && (afterOneTick - (-24.0)) < 0.02, "single-tick 0 dB burst rose too fast: \(afterOneTick)")

            var shortBurst = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(shortBurst.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "seed for 50 ms burst")
            var after50ms = -24.0
            for _ in 0..<150 { // 50 ms at 3000 ticks/s
                after50ms = shortBurst.update(levelDB: 0.0, offsetDB: 6.0)
            }
            let expected50ms = (-30.0 + 30.0 * (1.0 - exp(-0.05 / 2.0))) + 6.0
            expect(after50ms > -24.0 && after50ms < -22.5, "50 ms loud burst must not cause rapid rise: \(after50ms)")
            expectApprox(after50ms, expected50ms, "50 ms loud burst matches 2 s upward EMA", tolerance: 1e-6)
        }

        // 4. Sustained rise (2 s upward) and sustained recovery (5 s downward).
        do {
            var tracker = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "seed for sustained test")

            // 2 s at -10 dB (+20 dB step): 1 - e^-1 of the step upward.
            var after2sUp = -24.0
            for _ in 0..<(2 * ticksPerSecond) {
                after2sUp = tracker.update(levelDB: -10.0, offsetDB: 6.0)
            }
            let expected2sUp = (-10.0 - 20.0 * exp(-1.0)) + 6.0
            expectApprox(after2sUp, expected2sUp, "2 s upward EMA time constant", tolerance: 1e-6)

            // 8 more seconds (10 s total = 5 * tauUp) approaches -10 dB baseline -> ~ -4 dB threshold.
            var after10sUp = after2sUp
            for _ in 0..<(8 * ticksPerSecond) {
                after10sUp = tracker.update(levelDB: -10.0, offsetDB: 6.0)
            }
            let highBaseline = -10.0 - 20.0 * exp(-5.0)
            expectApprox(after10sUp, highBaseline + 6.0, "10 s sustained loud rise", tolerance: 1e-6)

            // Sustained recovery back to -30 dB: downward EMA has 5 s time constant (slower than 2 s upward).
            let dropSpan = highBaseline - (-30.0)
            var after2sDown = after10sUp
            for _ in 0..<(2 * ticksPerSecond) {
                after2sDown = tracker.update(levelDB: -30.0, offsetDB: 6.0)
            }
            let expected2sDown = (-30.0 + dropSpan * exp(-2.0 / 5.0)) + 6.0
            expectApprox(after2sDown, expected2sDown, "2 s downward recovery follows 5 s EMA", tolerance: 1e-6)

            let upProgress2s = (after2sUp - (-24.0)) / 20.0
            let downProgress2s = (after10sUp - after2sDown) / dropSpan
            expect(upProgress2s > 0.62 && downProgress2s < 0.35, "upward 2 s (\(upProgress2s)) must be faster than downward 5 s (\(downProgress2s))")

            // 3 more seconds (5 s total = 1 * tauDown).
            var after5sDown = after2sDown
            for _ in 0..<(3 * ticksPerSecond) {
                after5sDown = tracker.update(levelDB: -30.0, offsetDB: 6.0)
            }
            let expected5sDown = (-30.0 + dropSpan * exp(-1.0)) + 6.0
            expectApprox(after5sDown, expected5sDown, "5 s downward EMA time constant", tolerance: 1e-6)

            // 20 more seconds (25 s total = 5 * tauDown) recovers close to -24 dB.
            var after25sDown = after5sDown
            for _ in 0..<(20 * ticksPerSecond) {
                after25sDown = tracker.update(levelDB: -30.0, offsetDB: 6.0)
            }
            let expected25sDown = (-30.0 + dropSpan * exp(-5.0)) + 6.0
            expectApprox(after25sDown, expected25sDown, "25 s sustained recovery", tolerance: 1e-6)
            expect(abs(after25sDown - (-24.0)) < 0.2, "sustained recovery should return near -24 dB, got \(after25sDown)")

            // Equivalent tick duration at another sample rate matches identically.
            var altRate = AutoThreshold(rate: 96_000.0, tickFrames: 32)
            expectApprox(altRate.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "96 kHz seed")
            var alt2sUp = -24.0
            for _ in 0..<(2 * ticksPerSecond) {
                alt2sUp = altRate.update(levelDB: -10.0, offsetDB: 6.0)
            }
            expectApprox(alt2sUp, after2sUp, "96 kHz / 32 frames matches 48 kHz / 16 frames", tolerance: 1e-12)
        }

        // 5. Invalid input: bad init parameters fallback to finite coefficients, non-finite level holds, non-finite offset -> 0.
        do {
            let invalidConfigs: [(Double, Int, String)] = [
                (0.0, 16, "zero rate"),
                (-48_000.0, 16, "negative rate"),
                (.nan, 16, "NaN rate"),
                (.infinity, 16, "+inf rate"),
                (-.infinity, 16, "-inf rate"),
                (48_000.0, 0, "zero tickFrames"),
                (48_000.0, -16, "negative tickFrames"),
                (1e-308, 1_000, "overflowing tickSeconds"),
                (1e308, 1, "underflowing tickSeconds")
            ]

            for (badRate, badTick, label) in invalidConfigs {
                var fallback = AutoThreshold(rate: badRate, tickFrames: badTick)
                expectApprox(fallback.update(levelDB: -90.0, offsetDB: 6.0), -24.0, "\(label): silence before signal")
                expectApprox(fallback.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "\(label): seed -30 + 6")
                var prev = -24.0
                for _ in 0..<100 {
                    let next = fallback.update(levelDB: -10.0, offsetDB: 6.0)
                    expect(next.isFinite && next > prev && next <= 0.0, "\(label): finite upward step failed (\(prev) -> \(next))")
                    prev = next
                }
                for _ in 0..<100 {
                    let next = fallback.update(levelDB: -40.0, offsetDB: 6.0)
                    expect(next.isFinite && next < prev && next >= -60.0, "\(label): finite downward step failed (\(prev) -> \(next))")
                    prev = next
                }
            }

            // Non-finite levels hold baseline; non-finite offsets act as 0 dB.
            var tracker = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "seed before invalid inputs")
            expectApprox(tracker.update(levelDB: .nan, offsetDB: 6.0), -24.0, "NaN level holds baseline")
            expectApprox(tracker.update(levelDB: .infinity, offsetDB: 6.0), -24.0, "+inf level holds baseline")
            expectApprox(tracker.update(levelDB: -.infinity, offsetDB: 6.0), -24.0, "-inf level holds baseline")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: .nan), -30.0, "NaN offset treated as 0")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: .infinity), -30.0, "+inf offset treated as 0")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: -.infinity), -30.0, "-inf offset treated as 0")
            expectApprox(tracker.update(levelDB: -90.0, offsetDB: .nan), -30.0, "silence + NaN offset holds baseline with 0 offset")
            expectApprox(tracker.update(levelDB: -30.0, offsetDB: 6.0), -24.0, "baseline uncorrupted after invalid inputs")

            // Extreme finite values stay finite and clamped within -60...0 dB.
            var extreme = AutoThreshold(rate: rate, tickFrames: tickFrames)
            expectApprox(extreme.update(levelDB: -30.0, offsetDB: 1e308), 0.0, "huge positive offset clamps to 0")
            expectApprox(extreme.update(levelDB: -30.0, offsetDB: -1e308), -60.0, "huge negative offset clamps to -60")
            let hugeLevel = extreme.update(levelDB: Double.greatestFiniteMagnitude, offsetDB: 0.0)
            expect(hugeLevel.isFinite && hugeLevel >= -60.0 && hugeLevel <= 0.0, "extreme finite level clamps cleanly: \(hugeLevel)")
        }

        print("AutoThresholdTests: PASS")
    }
}

extension AutoThresholdTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Auto threshold")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { AutoThresholdTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AutoThresholdTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AutoThresholdTests-stderr.txt")
        }
    }
}
