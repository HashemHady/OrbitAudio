import Testing
import Foundation

enum AdaptiveTimingTests {
    private static var failures: Int = 0
    private static var checks: Int = 0

    static func main() {
        testPrecomputedCoefficients()
        testManualSelection()
        testSuddenVsSettledAttack()
        testShortVsSustainedRelease()
        testInvalidAndExtremeInputs()

        if failures > 0 {
            fputs("AdaptiveTimingTests FAILED: \(failures) failure(s) out of \(checks) check(s).\n", stderr)
            exit(1)
        }
        print("AdaptiveTimingTests PASSED: \(checks) check(s).")
    }

    private static func expect(_ condition: Bool, _ message: String, line: Int = #line) {
        checks += 1
        if !condition {
            failures += 1
            fputs("FAIL [line \(line)]: \(message)\n", stderr)
        }
    }

    private static func expectClose(
        _ actual: Double,
        _ expected: Double,
        _ message: String,
        tolerance: Double = 1e-12,
        line: Int = #line
    ) {
        let ok = actual.isFinite && expected.isFinite && abs(actual - expected) <= tolerance
        expect(ok, "\(message) (actual=\(actual), expected=\(expected))", line: line)
    }

    private static func expectUnitFinite(_ value: Double, _ message: String, line: Int = #line) {
        expect(
            value.isFinite && value >= 0.0 && value <= 1.0,
            "\(message) must be finite in 0...1 (actual=\(value))",
            line: line
        )
    }

    private static func referenceCoeff(rate: Double, tickFrames: Int, ms: Double) -> Double {
        1.0 - exp(-Double(tickFrames) / (rate * ms * 0.001))
    }

    private static func ticksForDuration(ms: Double, rate: Double, tickFrames: Int) -> Int {
        max(1, Int((rate * ms * 0.001 / Double(tickFrames)).rounded()))
    }

    // MARK: - 1. Precomputed Coefficients

    private static func testPrecomputedCoefficients() {
        let rate = 48_000.0
        let tickFrames = 64
        let attackMS = 10.0
        let releaseMS = 100.0

        let timing = AdaptiveTiming(
            rate: rate,
            tickFrames: tickFrames,
            attackMS: attackMS,
            releaseMS: releaseMS
        )

        expectClose(
            timing.manualAttackCoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: attackMS),
            "manualAttackCoefficient formula"
        )
        expectClose(
            timing.manualReleaseCoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: releaseMS),
            "manualReleaseCoefficient formula"
        )
        expectClose(
            timing.fastAttackCoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: attackMS * 0.33),
            "fastAttackCoefficient formula (0.33x attack)"
        )
        expectClose(
            timing.fastReleaseCoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: releaseMS * 0.5),
            "fastReleaseCoefficient formula (0.5x release)"
        )
        expectClose(
            timing.slowReleaseCoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: releaseMS * 1.5),
            "slowReleaseCoefficient formula (1.5x release)"
        )
        expectClose(
            timing.demandEMACoefficient,
            referenceCoeff(rate: rate, tickFrames: tickFrames, ms: 100.0),
            "demandEMACoefficient formula (100ms)"
        )

        expect(
            timing.fastAttackCoefficient > timing.manualAttackCoefficient,
            "fastAttackCoefficient should exceed manualAttackCoefficient"
        )
        expect(
            timing.fastReleaseCoefficient > timing.manualReleaseCoefficient
                && timing.manualReleaseCoefficient > timing.slowReleaseCoefficient,
            "release coefficients should satisfy fast > manual > slow"
        )
    }

    // MARK: - 2. Manual Mode

    private static func testManualSelection() {
        var timing = AdaptiveTiming(rate: 48_000.0, tickFrames: 64, attackMS: 12.0, releaseMS: 120.0)

        let attackNeg = timing.coefficient(targetDB: -12.0, currentDB: -3.0, adaptive: false)
        expect(attackNeg == timing.manualAttackCoefficient, "manual attack for |-12| > |-3|")

        let attackPos = timing.coefficient(targetDB: 8.0, currentDB: 2.0, adaptive: false)
        expect(attackPos == timing.manualAttackCoefficient, "manual attack for |8| > |2|")

        let attackMixed = timing.coefficient(targetDB: -9.0, currentDB: 4.0, adaptive: false)
        expect(attackMixed == timing.manualAttackCoefficient, "manual attack for |-9| > |4|")

        let releaseEqual = timing.coefficient(targetDB: -6.0, currentDB: -6.0, adaptive: false)
        expect(releaseEqual == timing.manualReleaseCoefficient, "manual release when abs(target) == abs(current)")

        let releaseOppSign = timing.coefficient(targetDB: 6.0, currentDB: -6.0, adaptive: false)
        expect(releaseOppSign == timing.manualReleaseCoefficient, "manual release when |6| == |-6|")

        let releaseDrop = timing.coefficient(targetDB: -2.0, currentDB: -10.0, adaptive: false)
        expect(releaseDrop == timing.manualReleaseCoefficient, "manual release when |-2| < |-10|")

        let releaseZero = timing.coefficient(targetDB: 0.0, currentDB: 0.0, adaptive: false)
        expect(releaseZero == timing.manualReleaseCoefficient, "manual release at 0 -> 0")
    }

    // MARK: - 3. Sudden vs Settled Attack

    private static func testSuddenVsSettledAttack() {
        let rate = 48_000.0
        let tickFrames = 64

        // Sudden attack from silence (EMA = 0)
        var sudden = AdaptiveTiming(rate: rate, tickFrames: tickFrames, attackMS: 15.0, releaseMS: 100.0)
        let suddenCoeff = sudden.coefficient(targetDB: -12.0, currentDB: 0.0, adaptive: true)
        expectUnitFinite(suddenCoeff, "sudden attack coeff")
        expect(
            suddenCoeff > sudden.manualAttackCoefficient && suddenCoeff <= sudden.fastAttackCoefficient,
            "sudden attack should accelerate past manual toward fast (sudden=\(suddenCoeff), manual=\(sudden.manualAttackCoefficient), fast=\(sudden.fastAttackCoefficient))"
        )

        // Settled attack after 400ms of steady -12 dB demand (EMA ~ 12 dB)
        var settled = AdaptiveTiming(rate: rate, tickFrames: tickFrames, attackMS: 15.0, releaseMS: 100.0)
        let settleTicks = ticksForDuration(ms: 400.0, rate: rate, tickFrames: tickFrames)
        var env = 0.0
        for _ in 0..<settleTicks {
            let c = settled.coefficient(targetDB: -12.0, currentDB: env, adaptive: true)
            expectUnitFinite(c, "settling attack coeff")
            env += c * (-12.0 - env)
        }
        let settledCoeffSameTarget = settled.coefficient(targetDB: -12.0, currentDB: -11.0, adaptive: true)
        let settledCoeffSmallNudge = settled.coefficient(targetDB: -12.5, currentDB: -12.0, adaptive: true)
        expectUnitFinite(settledCoeffSameTarget, "settled attack coeff (same target)")
        expectUnitFinite(settledCoeffSmallNudge, "settled attack coeff (small nudge)")

        expect(
            suddenCoeff > settledCoeffSameTarget,
            "sudden attack (\(suddenCoeff)) should be faster than settled attack (\(settledCoeffSameTarget))"
        )
        expect(
            suddenCoeff > settledCoeffSmallNudge,
            "sudden attack (\(suddenCoeff)) should be faster than settled small nudge (\(settledCoeffSmallNudge))"
        )
        expect(
            settledCoeffSameTarget >= settled.manualAttackCoefficient
                && settledCoeffSameTarget < (settled.manualAttackCoefficient + 0.1 * (settled.fastAttackCoefficient - settled.manualAttackCoefficient)),
            "settled attack should converge near manual attack"
        )

        // A second sudden transient above the settled floor should accelerate again
        let secondTransientCoeff = settled.coefficient(targetDB: -24.0, currentDB: -12.0, adaptive: true)
        expectUnitFinite(secondTransientCoeff, "second transient attack coeff")
        expect(
            secondTransientCoeff > settledCoeffSmallNudge,
            "new sudden jump (-12 -> -24 dB) should re-accelerate attack"
        )
    }

    // MARK: - 4. Short vs Sustained Release

    private static func testShortVsSustainedRelease() {
        let rate = 48_000.0
        let tickFrames = 64
        let peakDB = -12.0

        // Short peak: 10 ms burst then release to 0 dB
        var shortTiming = AdaptiveTiming(rate: rate, tickFrames: tickFrames, attackMS: 5.0, releaseMS: 100.0)
        let shortTicks = ticksForDuration(ms: 10.0, rate: rate, tickFrames: tickFrames)
        var shortEnv = 0.0
        for _ in 0..<shortTicks {
            let c = shortTiming.coefficient(targetDB: peakDB, currentDB: shortEnv, adaptive: true)
            expectUnitFinite(c, "short burst attack coeff")
            shortEnv += c * (peakDB - shortEnv)
        }
        let shortReleaseFirst = shortTiming.coefficient(targetDB: 0.0, currentDB: peakDB, adaptive: true)
        expectUnitFinite(shortReleaseFirst, "short peak first release coeff")

        // Sustained high gain reduction: 350 ms hold then release to 0 dB
        var sustainedTiming = AdaptiveTiming(rate: rate, tickFrames: tickFrames, attackMS: 5.0, releaseMS: 100.0)
        let sustainedTicks = ticksForDuration(ms: 350.0, rate: rate, tickFrames: tickFrames)
        var sustainedEnv = 0.0
        for _ in 0..<sustainedTicks {
            let c = sustainedTiming.coefficient(targetDB: peakDB, currentDB: sustainedEnv, adaptive: true)
            expectUnitFinite(c, "sustained attack coeff")
            sustainedEnv += c * (peakDB - sustainedEnv)
        }
        let sustainedReleaseFirst = sustainedTiming.coefficient(targetDB: 0.0, currentDB: peakDB, adaptive: true)
        expectUnitFinite(sustainedReleaseFirst, "sustained first release coeff")

        expect(
            shortReleaseFirst > shortTiming.manualReleaseCoefficient
                && shortReleaseFirst <= shortTiming.fastReleaseCoefficient,
            "short peak release (\(shortReleaseFirst)) should be faster than manual (\(shortTiming.manualReleaseCoefficient)) and <= fast (\(shortTiming.fastReleaseCoefficient))"
        )
        expect(
            sustainedReleaseFirst < sustainedTiming.manualReleaseCoefficient
                && sustainedReleaseFirst >= sustainedTiming.slowReleaseCoefficient,
            "sustained release (\(sustainedReleaseFirst)) should be slower than manual (\(sustainedTiming.manualReleaseCoefficient)) and >= slow (\(sustainedTiming.slowReleaseCoefficient))"
        )
        expect(
            shortReleaseFirst > sustainedReleaseFirst,
            "short peak release (\(shortReleaseFirst)) must exceed sustained release (\(sustainedReleaseFirst))"
        )

        // Simulate 50 ms of actual release trajectory from identical starting envelope (-12 dB)
        let releaseTicks = ticksForDuration(ms: 50.0, rate: rate, tickFrames: tickFrames)
        var shortReleaseEnv = peakDB
        var sustainedReleaseEnv = peakDB
        for _ in 0..<releaseTicks {
            let cs = shortTiming.coefficient(targetDB: 0.0, currentDB: shortReleaseEnv, adaptive: true)
            let cl = sustainedTiming.coefficient(targetDB: 0.0, currentDB: sustainedReleaseEnv, adaptive: true)
            expectUnitFinite(cs, "short trajectory release coeff")
            expectUnitFinite(cl, "sustained trajectory release coeff")
            shortReleaseEnv += cs * (0.0 - shortReleaseEnv)
            sustainedReleaseEnv += cl * (0.0 - sustainedReleaseEnv)
        }
        expect(
            abs(shortReleaseEnv) < abs(sustainedReleaseEnv),
            "short peak should recover closer to 0 dB (\(shortReleaseEnv)) than sustained GR (\(sustainedReleaseEnv))"
        )
    }

    // MARK: - 5. Invalid & Extreme Inputs

    private static func testInvalidAndExtremeInputs() {
        let referenceDefault = AdaptiveTiming(
            rate: AdaptiveTiming.defaultRate,
            tickFrames: AdaptiveTiming.defaultTickFrames,
            attackMS: AdaptiveTiming.defaultAttackMS,
            releaseMS: AdaptiveTiming.defaultReleaseMS
        )

        // Non-finite and non-positive initializer arguments should fall back cleanly to defaults
        let invalidRates: [Double] = [0.0, -48_000.0, .nan, .infinity, -.infinity]
        let invalidTicks: [Int] = [0, -64, Int.min]
        let invalidTimes: [Double] = [0.0, -10.0, .nan, .infinity, -.infinity]

        for badRate in invalidRates {
            var t = AdaptiveTiming(rate: badRate, tickFrames: 64, attackMS: 10.0, releaseMS: 100.0)
            expectClose(t.manualAttackCoefficient, referenceDefault.manualAttackCoefficient, "fallback for bad rate \(badRate)")
            expectUnitFinite(t.coefficient(targetDB: -6.0, currentDB: 0.0, adaptive: true), "tick with bad rate \(badRate)")
        }

        for badTick in invalidTicks {
            var t = AdaptiveTiming(rate: 48_000.0, tickFrames: badTick, attackMS: 10.0, releaseMS: 100.0)
            expectClose(t.manualReleaseCoefficient, referenceDefault.manualReleaseCoefficient, "fallback for bad tickFrames \(badTick)")
            expectUnitFinite(t.coefficient(targetDB: 0.0, currentDB: -6.0, adaptive: true), "tick with bad tickFrames \(badTick)")
        }

        for badTime in invalidTimes {
            var t = AdaptiveTiming(rate: 48_000.0, tickFrames: 64, attackMS: badTime, releaseMS: badTime)
            expectClose(t.manualAttackCoefficient, referenceDefault.manualAttackCoefficient, "fallback for bad attackMS \(badTime)")
            expectClose(t.manualReleaseCoefficient, referenceDefault.manualReleaseCoefficient, "fallback for bad releaseMS \(badTime)")
            expectUnitFinite(t.coefficient(targetDB: -12.0, currentDB: 0.0, adaptive: true), "attack tick with bad ms \(badTime)")
            expectUnitFinite(t.coefficient(targetDB: 0.0, currentDB: -12.0, adaptive: true), "release tick with bad ms \(badTime)")
        }

        // Extreme finite positive initializer parameters
        var tinyMS = AdaptiveTiming(
            rate: 48_000.0,
            tickFrames: 64,
            attackMS: Double.leastNonzeroMagnitude,
            releaseMS: Double.leastNonzeroMagnitude
        )
        expectUnitFinite(tinyMS.manualAttackCoefficient, "tiny attack coeff")
        expectUnitFinite(tinyMS.fastAttackCoefficient, "tiny fast attack coeff")
        expectUnitFinite(tinyMS.manualReleaseCoefficient, "tiny release coeff")
        expectUnitFinite(tinyMS.fastReleaseCoefficient, "tiny fast release coeff")
        expectUnitFinite(tinyMS.slowReleaseCoefficient, "tiny slow release coeff")
        expect(tinyMS.fastAttackCoefficient >= tinyMS.manualAttackCoefficient, "tiny ms preserves attack ordering")
        expect(
            tinyMS.fastReleaseCoefficient >= tinyMS.manualReleaseCoefficient
                && tinyMS.manualReleaseCoefficient >= tinyMS.slowReleaseCoefficient,
            "tiny ms preserves release ordering"
        )
        expectUnitFinite(tinyMS.coefficient(targetDB: -10.0, currentDB: 0.0, adaptive: true), "tiny ms adaptive attack")
        expectUnitFinite(tinyMS.coefficient(targetDB: 0.0, currentDB: -10.0, adaptive: true), "tiny ms adaptive release")

        var hugeMS = AdaptiveTiming(
            rate: 48_000.0,
            tickFrames: 64,
            attackMS: Double.greatestFiniteMagnitude,
            releaseMS: Double.greatestFiniteMagnitude
        )
        expectUnitFinite(hugeMS.manualAttackCoefficient, "huge attack coeff")
        expectUnitFinite(hugeMS.fastAttackCoefficient, "huge fast attack coeff")
        expectUnitFinite(hugeMS.manualReleaseCoefficient, "huge release coeff")
        expectUnitFinite(hugeMS.fastReleaseCoefficient, "huge fast release coeff")
        expectUnitFinite(hugeMS.slowReleaseCoefficient, "huge slow release coeff")
        expectUnitFinite(hugeMS.coefficient(targetDB: -10.0, currentDB: 0.0, adaptive: true), "huge ms adaptive attack")
        expectUnitFinite(hugeMS.coefficient(targetDB: 0.0, currentDB: -10.0, adaptive: true), "huge ms adaptive release")

        var hugeTick = AdaptiveTiming(rate: 48_000.0, tickFrames: Int.max, attackMS: 10.0, releaseMS: 100.0)
        expectUnitFinite(hugeTick.manualAttackCoefficient, "Int.max tickFrames attack coeff")
        expectUnitFinite(hugeTick.slowReleaseCoefficient, "Int.max tickFrames slow release coeff")
        expectUnitFinite(hugeTick.coefficient(targetDB: -6.0, currentDB: 0.0, adaptive: true), "Int.max tickFrames tick")

        // Non-finite and extreme finite tick arguments must return valid 0...1 and never poison EMA
        var timing = AdaptiveTiming(rate: 48_000.0, tickFrames: 64, attackMS: 10.0, releaseMS: 100.0)
        let badPairs: [(Double, Double)] = [
            (.nan, 0.0),
            (0.0, .nan),
            (.nan, .nan),
            (.infinity, 0.0),
            (-.infinity, 0.0),
            (0.0, .infinity),
            (0.0, -.infinity),
            (.infinity, -.infinity),
            (-0.0, 0.0),
            (-Double.greatestFiniteMagnitude, 0.0),
            (Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude),
            (0.0, -Double.greatestFiniteMagnitude)
        ]

        for (target, current) in badPairs {
            for adaptive in [false, true] {
                let c = timing.coefficient(targetDB: target, currentDB: current, adaptive: adaptive)
                expectUnitFinite(c, "tick(target=\(target), current=\(current), adaptive=\(adaptive))")
                expect(
                    timing.demandEMADB.isFinite && timing.demandEMADB >= 0.0,
                    "demandEMADB remained finite after (target=\(target), current=\(current), adaptive=\(adaptive))"
                )
            }
        }

        // Verify non-finite inputs do not corrupt prior valid EMA state
        timing.reset()
        _ = timing.coefficient(targetDB: -12.0, currentDB: 0.0, adaptive: true)
        let emaBeforePoison = timing.demandEMADB
        _ = timing.coefficient(targetDB: .nan, currentDB: -6.0, adaptive: true)
        _ = timing.coefficient(targetDB: -.infinity, currentDB: -6.0, adaptive: true)
        _ = timing.coefficient(targetDB: -6.0, currentDB: .infinity, adaptive: false)
        expect(
            timing.demandEMADB == emaBeforePoison,
            "non-finite tick inputs must not mutate demandEMADB"
        )
    }
}

extension AdaptiveTimingTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Adaptive timing")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { AdaptiveTimingTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AdaptiveTimingTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AdaptiveTimingTests-stderr.txt")
        }
    }
}
