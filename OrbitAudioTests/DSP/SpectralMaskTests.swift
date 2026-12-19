import Testing
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct SpectralMaskTests {
    private static var failures = 0

    static func main() {
        testInitAndDefaults()
        testSilentDisabledAndNonFiniteUnity()
        testRegionBoundsDCNyquistAndStaleClear()
        testIndependentAndLinkedStereo()
        testBoostAndParameterClamping()
        testAttackReleaseAndReset()
        testInPlaceAliasing()

        if failures > 0 {
            fputs("SpectralMaskTests FAILED with \(failures) failure(s)\n", stderr)
            exit(1)
        }
        print("SpectralMaskTests PASSED")
    }

    // MARK: - Helpers

    private static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition {
            failures += 1
            fputs("FAIL [line \(line)]: \(message)\n", stderr)
        }
    }

    private static func checkNear(_ actual: Float, _ expected: Float, tol: Float = 1e-5, _ message: String, line: Int = #line) {
        if !actual.isFinite || abs(actual - expected) > tol {
            failures += 1
            fputs("FAIL [line \(line)]: \(message) (actual=\(actual), expected=\(expected), tol=\(tol))\n", stderr)
        }
    }

    private static func dbToLin(_ db: Double) -> Float {
        Float(pow(10.0, db / 20.0))
    }

    private static func runApply(
        _ mask: SpectralMask,
        left: [Float],
        right: [Float],
        settings: SpectralMask.Settings
    ) -> (gainL: [Float], gainR: [Float]) {
        var gainL = [Float](repeating: -1.0, count: mask.binCount)
        var gainR = [Float](repeating: -1.0, count: mask.binCount)
        left.withUnsafeBufferPointer { lPtr in
            right.withUnsafeBufferPointer { rPtr in
                gainL.withUnsafeMutableBufferPointer { glPtr in
                    gainR.withUnsafeMutableBufferPointer { grPtr in
                        mask.apply(
                            leftDB: lPtr.baseAddress!,
                            rightDB: rPtr.baseAddress!,
                            gainL: glPtr.baseAddress!,
                            gainR: grPtr.baseAddress!,
                            settings: settings
                        )
                    }
                }
            }
        }
        return (gainL, gainR)
    }

    // MARK: - Tests

    private static func testInitAndDefaults() {
        check(SpectralMask(size: 0, rate: 48000.0, hop: 256) == nil, "size 0 must fail")
        check(SpectralMask(size: -512, rate: 48000.0, hop: 256) == nil, "negative size must fail")
        check(SpectralMask(size: 1, rate: 48000.0, hop: 256) == nil, "size 1 must fail")
        check(SpectralMask(size: 63, rate: 48000.0, hop: 256) == nil, "odd size must fail")
        check(SpectralMask(size: 512, rate: 0.0, hop: 256) == nil, "rate 0 must fail")
        check(SpectralMask(size: 512, rate: -48000.0, hop: 256) == nil, "negative rate must fail")
        check(SpectralMask(size: 512, rate: .nan, hop: 256) == nil, "NaN rate must fail")
        check(SpectralMask(size: 512, rate: .infinity, hop: 256) == nil, "infinite rate must fail")
        check(SpectralMask(size: 512, rate: 48000.0, hop: 0) == nil, "hop 0 must fail")
        check(SpectralMask(size: 512, rate: 48000.0, hop: -16) == nil, "negative hop must fail")

        let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512)
        check(mask != nil, "valid init must succeed")
        check(mask?.binCount == 257, "binCount must be size/2 + 1")

        let defaults = SpectralMask.Settings()
        check(defaults.enabled == false, "default enabled")
        check(defaults.lowHz == 100.0, "default lowHz")
        check(defaults.highHz == 16000.0, "default highHz")
        check(defaults.thresholdDB == -24.0, "default thresholdDB")
        check(defaults.ratio == 2.0, "default ratio")
        check(defaults.rangeDB == 6.0, "default rangeDB")
        check(defaults.boost == false, "default boost")
        check(defaults.link == 1.0, "default link")
        check(defaults.attackMS == 10.0, "default attackMS")
        check(defaults.releaseMS == 100.0, "default releaseMS")
    }

    private static func testSilentDisabledAndNonFiniteUnity() {
        // binHz = 100.0 Hz, dtMS = 10.0 ms, bins 0...256
        guard let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512) else {
            check(false, "init failed")
            return
        }

        let hot = [Float](repeating: 0.0, count: mask.binCount)
        let silent = [Float](repeating: -120.0, count: mask.binCount)

        // Disabled -> all unity even with hot input.
        var settings = SpectralMask.Settings()
        settings.enabled = false
        let disabledOut = runApply(mask, left: hot, right: hot, settings: settings)
        for k in 0..<mask.binCount {
            check(disabledOut.gainL[k] == 1.0 && disabledOut.gainR[k] == 1.0, "disabled bin \(k) must be unity")
        }

        // Enabled + silent finite input -> all unity.
        settings.enabled = true
        settings.attackMS = 0.1
        let silentOut = runApply(mask, left: silent, right: silent, settings: settings)
        for k in 0..<mask.binCount {
            check(silentOut.gainL[k] == 1.0 && silentOut.gainR[k] == 1.0, "silent bin \(k) must be unity")
        }

        // Enabled + input exactly at threshold -> all unity.
        let atThresh = [Float](repeating: -24.0, count: mask.binCount)
        let threshOut = runApply(mask, left: atThresh, right: atThresh, settings: settings)
        for k in 0..<mask.binCount {
            check(threshOut.gainL[k] == 1.0 && threshOut.gainR[k] == 1.0, "at-threshold bin \(k) must be unity")
        }

        // Active attenuation then disable -> must clear stale state so re-enabling on silence is unity.
        let activeOut = runApply(mask, left: hot, right: hot, settings: settings)
        check(activeOut.gainL[10] < 0.6, "hot active bin should attenuate")

        settings.enabled = false
        let bypassedOut = runApply(mask, left: hot, right: hot, settings: settings)
        check(bypassedOut.gainL[10] == 1.0 && bypassedOut.gainR[10] == 1.0, "bypassed bin must be unity")

        settings.enabled = true
        settings.releaseMS = 5000.0
        let reenabledSilent = runApply(mask, left: silent, right: silent, settings: settings)
        check(reenabledSilent.gainL[10] == 1.0 && reenabledSilent.gainR[10] == 1.0, "stale state must be cleared while disabled")

        // Non-finite bins -> unity and clear stale state.
        var mixedL = hot
        var mixedR = hot
        mixedL[10] = .nan
        mixedR[10] = .nan
        mixedL[11] = .infinity
        mixedR[11] = -10.0
        mixedL[12] = -10.0
        mixedR[12] = -.infinity

        settings.link = 1.0
        settings.attackMS = 0.1
        let nonFiniteOut = runApply(mask, left: mixedL, right: mixedR, settings: settings)
        check(nonFiniteOut.gainL[10] == 1.0 && nonFiniteOut.gainR[10] == 1.0, "NaN bin must be unity")
        check(nonFiniteOut.gainL[11] == 1.0 && nonFiniteOut.gainR[11] == 1.0, "+Inf linked bin must be unity")
        check(nonFiniteOut.gainL[12] == 1.0 && nonFiniteOut.gainR[12] == 1.0, "-Inf linked bin must be unity")
        check(nonFiniteOut.gainL[13] < 0.6 && nonFiniteOut.gainR[13] < 0.6, "neighbor finite bin must still process")

        // Unlinked with one non-finite channel: non-finite side unity, finite side processed.
        mask.reset()
        settings.link = 0.0
        let unlinkedNonFinite = runApply(mask, left: mixedL, right: mixedR, settings: settings)
        check(unlinkedNonFinite.gainL[11] == 1.0, "unlinked +Inf left must be unity")
        check(unlinkedNonFinite.gainR[11] < 1.0, "unlinked finite right must process")
        check(unlinkedNonFinite.gainL[12] < 1.0, "unlinked finite left must process")
        check(unlinkedNonFinite.gainR[12] == 1.0, "unlinked -Inf right must be unity")
    }

    private static func testRegionBoundsDCNyquistAndStaleClear() {
        // binHz = 100.0 Hz, bins 0...256
        guard let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512) else {
            check(false, "init failed")
            return
        }

        let hot = [Float](repeating: 0.0, count: mask.binCount)
        let silent = [Float](repeating: -120.0, count: mask.binCount)

        var settings = SpectralMask.Settings(
            enabled: true,
            lowHz: 1000.0,
            highHz: 2000.0,
            thresholdDB: -24.0,
            ratio: 2.0,
            rangeDB: 6.0,
            boost: false,
            link: 1.0,
            attackMS: 0.1,
            releaseMS: 5000.0
        )

        let expectedCut = dbToLin(-6.0)
        let out = runApply(mask, left: hot, right: hot, settings: settings)
        check(out.gainL[0] == 1.0 && out.gainR[0] == 1.0, "DC must be unity")
        check(out.gainL[256] == 1.0 && out.gainR[256] == 1.0, "Nyquist must be unity")

        for k in 1..<256 {
            if k >= 10 && k <= 20 {
                checkNear(out.gainL[k], expectedCut, "in-region bin \(k) L")
                checkNear(out.gainR[k], expectedCut, "in-region bin \(k) R")
            } else {
                check(out.gainL[k] == 1.0 && out.gainR[k] == 1.0, "out-of-region bin \(k) must be unity")
            }
        }

        // Narrow region so bins 10, 11, 19, 20 fall outside -> cleared immediately.
        settings.lowHz = 1200.0
        settings.highHz = 1800.0
        let narrowed = runApply(mask, left: hot, right: hot, settings: settings)
        for k in [10, 11, 19, 20] {
            check(narrowed.gainL[k] == 1.0 && narrowed.gainR[k] == 1.0, "newly excluded bin \(k) must be unity")
        }

        // Expand region back with silent input -> previously excluded bins must not carry stale state.
        settings.lowHz = 1000.0
        settings.highHz = 2000.0
        let expandedSilent = runApply(mask, left: silent, right: silent, settings: settings)
        for k in [10, 11, 19, 20] {
            check(expandedSilent.gainL[k] == 1.0 && expandedSilent.gainR[k] == 1.0, "stale bin \(k) must stay cleared on re-entry")
        }

        // Full-span bounds still keep DC and Nyquist at unity.
        mask.reset()
        settings.lowHz = 0.0
        settings.highHz = 30000.0
        let fullSpan = runApply(mask, left: hot, right: hot, settings: settings)
        check(fullSpan.gainL[0] == 1.0 && fullSpan.gainR[0] == 1.0, "DC must remain unity even with lowHz=0")
        check(fullSpan.gainL[256] == 1.0 && fullSpan.gainR[256] == 1.0, "Nyquist must remain unity even with highHz>Nyquist")
        checkNear(fullSpan.gainL[1], expectedCut, "bin 1 active under full-span bounds")
        checkNear(fullSpan.gainL[255], expectedCut, "bin 255 active under full-span bounds")

        // Inverted region bounds -> all unity.
        settings.lowHz = 5000.0
        settings.highHz = 1000.0
        let inverted = runApply(mask, left: hot, right: hot, settings: settings)
        for k in 0..<mask.binCount {
            check(inverted.gainL[k] == 1.0 && inverted.gainR[k] == 1.0, "inverted bounds bin \(k) must be unity")
        }
    }

    private static func testIndependentAndLinkedStereo() {
        guard let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512) else {
            check(false, "init failed")
            return
        }

        var left = [Float](repeating: -120.0, count: mask.binCount)
        var right = [Float](repeating: -120.0, count: mask.binCount)
        // Bin 10 (1000 Hz): L = -12 dBFS (12 dB over -24 -> -6 dB at 2:1), R = -20 dBFS (4 dB over -> -2 dB)
        left[10] = -12.0
        right[10] = -20.0
        // Bin 15 (1500 Hz): L = -12 dBFS, R = -36 dBFS (below threshold)
        left[15] = -12.0
        right[15] = -36.0

        var settings = SpectralMask.Settings(
            enabled: true,
            lowHz: 500.0,
            highHz: 5000.0,
            thresholdDB: -24.0,
            ratio: 2.0,
            rangeDB: 12.0,
            boost: false,
            link: 0.0,
            attackMS: 0.1,
            releaseMS: 100.0
        )

        // Independent stereo (link = 0.0)
        let indep = runApply(mask, left: left, right: right, settings: settings)
        checkNear(indep.gainL[10], dbToLin(-6.0), "independent bin 10 L")
        checkNear(indep.gainR[10], dbToLin(-2.0), "independent bin 10 R")
        checkNear(indep.gainL[15], dbToLin(-6.0), "independent bin 15 L")
        check(indep.gainR[15] == 1.0, "independent bin 15 R below threshold must be unity")

        // Linked stereo (link = 1.0)
        mask.reset()
        settings.link = 1.0
        let linked = runApply(mask, left: left, right: right, settings: settings)
        checkNear(linked.gainL[10], dbToLin(-6.0), "linked bin 10 L")
        checkNear(linked.gainR[10], dbToLin(-6.0), "linked bin 10 R")
        checkNear(linked.gainL[15], dbToLin(-6.0), "linked bin 15 L")
        checkNear(linked.gainR[15], dbToLin(-6.0), "linked bin 15 R")

        // Blended stereo (link = 0.5)
        // Bin 10: levelL = -12 -> -6 dB; levelR = 0.5*(-20) + 0.5*(-12) = -16 -> over 8 -> -4 dB
        mask.reset()
        settings.link = 0.5
        let blended = runApply(mask, left: left, right: right, settings: settings)
        checkNear(blended.gainL[10], dbToLin(-6.0), "blended bin 10 L")
        checkNear(blended.gainR[10], dbToLin(-4.0), "blended bin 10 R")
        // Bin 15: levelR = 0.5*(-36) + 0.5*(-12) = -24 -> over 0 -> unity
        checkNear(blended.gainL[15], dbToLin(-6.0), "blended bin 15 L")
        check(blended.gainR[15] == 1.0, "blended bin 15 R at threshold must be unity")
    }

    private static func testBoostAndParameterClamping() {
        guard let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512) else {
            check(false, "init failed")
            return
        }

        var input = [Float](repeating: -120.0, count: mask.binCount)
        input[10] = -20.0 // 4 dB over -24 -> at ratio 4 (slope 0.75) => +3.0 dB
        input[12] = 0.0   // 24 dB over -24 -> 18 dB capped at range 6 => +6.0 dB

        var settings = SpectralMask.Settings(
            enabled: true,
            lowHz: 500.0,
            highHz: 5000.0,
            thresholdDB: -24.0,
            ratio: 4.0,
            rangeDB: 6.0,
            boost: true,
            link: 1.0,
            attackMS: 0.1,
            releaseMS: 100.0
        )

        let boostOut = runApply(mask, left: input, right: input, settings: settings)
        checkNear(boostOut.gainL[10], dbToLin(3.0), "boost +3 dB linear gain")
        checkNear(boostOut.gainR[10], dbToLin(3.0), "boost +3 dB linear gain R")
        checkNear(boostOut.gainL[12], dbToLin(6.0), "boost capped at +6 dB")
        check(boostOut.gainL[10] > 1.0 && boostOut.gainL[12] > boostOut.gainL[10], "boost must be > 1.0")

        // Clamping: ratio < 1 -> clamped to 1 => unity.
        mask.reset()
        settings.ratio = 0.25
        let lowRatioOut = runApply(mask, left: input, right: input, settings: settings)
        check(lowRatioOut.gainL[12] == 1.0, "ratio clamped to 1 must produce unity")

        // Clamping: range < 0 -> clamped to 0 => unity.
        mask.reset()
        settings.ratio = 4.0
        settings.rangeDB = -10.0
        let negRangeOut = runApply(mask, left: input, right: input, settings: settings)
        check(negRangeOut.gainL[12] == 1.0, "negative range clamped to 0 must produce unity")

        // Clamping: ratio > 20 -> 20 (slope 0.95), range > 24 -> 24.
        mask.reset()
        input[10] = -14.0 // 10 dB over -> 10 * 0.95 = +9.5 dB
        input[12] = 10.0  // 34 dB over -> 32.3 dB capped at +24.0 dB
        settings.ratio = 100.0
        settings.rangeDB = 50.0
        let highClampOut = runApply(mask, left: input, right: input, settings: settings)
        checkNear(highClampOut.gainL[10], dbToLin(9.5), tol: 1e-4, "ratio clamped to 20")
        checkNear(highClampOut.gainL[12], dbToLin(24.0), tol: 1e-3, "range clamped to 24 dB")
    }

    private static func testAttackReleaseAndReset() {
        // dtMS = 10.0 ms exact
        guard let mask = SpectralMask(size: 512, rate: 51200.0, hop: 512) else {
            check(false, "init failed")
            return
        }

        let hot = [Float](repeating: 0.0, count: mask.binCount)
        let silent = [Float](repeating: -120.0, count: mask.binCount)

        var settings = SpectralMask.Settings(
            enabled: true,
            lowHz: 500.0,
            highHz: 5000.0,
            thresholdDB: -24.0,
            ratio: 2.0,
            rangeDB: 6.0,
            boost: false,
            link: 1.0,
            attackMS: 10.0,
            releaseMS: 100.0
        )

        // Attack in cut mode: 1st frame -> -6 * (1 - e^-1), 2nd frame -> -6 * (1 - e^-2).
        let atk1 = runApply(mask, left: hot, right: hot, settings: settings)
        let expectedDB1 = -6.0 * (1.0 - exp(-1.0))
        checkNear(atk1.gainL[10], dbToLin(expectedDB1), "cut attack frame 1")

        let atk2 = runApply(mask, left: hot, right: hot, settings: settings)
        let expectedDB2 = -6.0 * (1.0 - exp(-2.0))
        checkNear(atk2.gainL[10], dbToLin(expectedDB2), "cut attack frame 2")
        check(atk2.gainL[10] < atk1.gainL[10], "cut attack gain must decrease monotonically")

        // Settle at -6 dB using minimum attack (0.1 ms -> e^-100), then release over 10 frames (100 ms = 1 tau).
        settings.attackMS = 0.1
        _ = runApply(mask, left: hot, right: hot, settings: settings)

        var prevGain = dbToLin(-6.0)
        var lastGain: Float = prevGain
        for frame in 1...10 {
            let rel = runApply(mask, left: silent, right: silent, settings: settings)
            lastGain = rel.gainL[10]
            let expectedRelDB = -6.0 * exp(-0.1 * Double(frame))
            checkNear(lastGain, dbToLin(expectedRelDB), "cut release frame \(frame)")
            check(lastGain > prevGain, "cut release frame \(frame) must move toward unity")
            prevGain = lastGain
        }

        // Reset clears mid-release state immediately.
        check(lastGain < 0.9, "still mid-release before reset")
        mask.reset()
        let postReset = runApply(mask, left: silent, right: silent, settings: settings)
        check(postReset.gainL[10] == 1.0 && postReset.gainR[10] == 1.0, "reset must immediately restore unity")

        // Boost release: settle at +6 dB, then release over 10 frames (100 ms = 1 tau).
        settings.boost = true
        settings.attackMS = 0.1
        let settledBoost = runApply(mask, left: hot, right: hot, settings: settings)
        checkNear(settledBoost.gainL[10], dbToLin(6.0), "settled boost +6 dB")

        prevGain = settledBoost.gainL[10]
        for frame in 1...10 {
            let rel = runApply(mask, left: silent, right: silent, settings: settings)
            let expectedRelDB = 6.0 * exp(-0.1 * Double(frame))
            checkNear(rel.gainL[10], dbToLin(expectedRelDB), "boost release frame \(frame)")
            check(rel.gainL[10] < prevGain, "boost release frame \(frame) must move toward unity")
            prevGain = rel.gainL[10]
        }
    }

    private static func testInPlaceAliasing() {
        guard let maskA = SpectralMask(size: 512, rate: 51200.0, hop: 512),
              let maskB = SpectralMask(size: 512, rate: 51200.0, hop: 512)
        else {
            check(false, "init failed")
            return
        }

        let settings = SpectralMask.Settings(
            enabled: true,
            lowHz: 500.0,
            highHz: 5000.0,
            thresholdDB: -24.0,
            ratio: 3.0,
            rangeDB: 9.0,
            boost: false,
            link: 0.5,
            attackMS: 10.0,
            releaseMS: 100.0
        )

        var bufL = [Float](repeating: -10.0, count: maskA.binCount)
        var bufR = [Float](repeating: -18.0, count: maskA.binCount)
        let ref = runApply(maskA, left: bufL, right: bufR, settings: settings)

        bufL.withUnsafeMutableBufferPointer { lBuf in
            bufR.withUnsafeMutableBufferPointer { rBuf in
                maskB.apply(
                    leftDB: UnsafePointer(lBuf.baseAddress!),
                    rightDB: UnsafePointer(rBuf.baseAddress!),
                    gainL: lBuf.baseAddress!,
                    gainR: rBuf.baseAddress!,
                    settings: settings
                )
            }
        }

        for k in 0..<maskA.binCount {
            check(bufL[k] == ref.gainL[k] && bufR[k] == ref.gainR[k], "in-place alias bin \(k) must match reference")
        }
    }
}

extension SpectralMaskTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Spectral mask")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { SpectralMaskTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SpectralMaskTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SpectralMaskTests-stderr.txt")
        }
    }
}
