import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum ResonanceMaskTests {
    private static var failureCount = 0

    static func main() {
        testInitValidationAndDefaults()
        testMovingNarrowPeakAndFlatNeighbors()
        testSharpnessNarrowsNeighborhood()
        testProtectedRangeExactAndZeroDisables()
        testOutsideRegionAndDCNyquist()
        testSilenceAndNonFiniteInputs()
        testParameterClamping()

        if failureCount > 0 {
            fputs("ResonanceMaskTests FAILED (\(failureCount) failures)\n", stderr)
            exit(1)
        }
        print("ResonanceMaskTests PASSED")
    }

    private static func expect(
        _ condition: Bool,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        if !condition {
            failureCount += 1
            fputs("FAIL \(file):\(line): \(message)\n", stderr)
        }
    }

    private static func expectNear(
        _ actual: Float,
        _ expected: Float,
        tolerance: Float = 1e-5,
        _ message: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        let diff = abs(actual - expected)
        if !actual.isFinite || diff > tolerance {
            failureCount += 1
            fputs(
                "FAIL \(file):\(line): \(message) (actual=\(actual), expected=\(expected), diff=\(diff))\n",
                stderr
            )
        }
    }

    private static func linearGain(reductionDB: Double) -> Float {
        Float(pow(10.0, -reductionDB / 20.0))
    }

    private static func testInitValidationAndDefaults() {
        expect(ResonanceMask(size: 0, rate: 48000) == nil, "size 0 should fail init")
        expect(ResonanceMask(size: -1024, rate: 48000) == nil, "negative size should fail init")
        expect(ResonanceMask(size: 1, rate: 48000) == nil, "size 1 should fail init")
        expect(ResonanceMask(size: 1023, rate: 48000) == nil, "odd size should fail init")
        expect(ResonanceMask(size: 2048, rate: 0) == nil, "rate 0 should fail init")
        expect(ResonanceMask(size: 2048, rate: -48000) == nil, "negative rate should fail init")
        expect(ResonanceMask(size: 2048, rate: .nan) == nil, "NaN rate should fail init")
        expect(ResonanceMask(size: 2048, rate: .infinity) == nil, "infinite rate should fail init")

        let defaults = ResonanceMask.Settings()
        expect(defaults.lowHz == 100, "default lowHz should be 100")
        expect(defaults.highHz == 16000, "default highHz should be 16000")
        expect(defaults.depthDB == 0, "default depthDB should be 0")
        expect(defaults.sharpness == 0.5, "default sharpness should be 0.5")
        expect(defaults.selectivityDB == 6, "default selectivityDB should be 6")
        expect(defaults.protectLowHz == 0, "default protectLowHz should be 0")
        expect(defaults.protectHighHz == 0, "default protectHighHz should be 0")

        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }
        expect(mask.binCount == 1025, "binCount should equal N/2 + 1")

        var levelDB = [Float](repeating: -40.0, count: mask.binCount)
        levelDB[43] = -10.0
        var gain = [Float](repeating: 0.0, count: mask.binCount)
        mask.apply(levelDB: levelDB, gain: &gain, settings: defaults)

        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "depthDB=0 default should yield exact unity at bin \(k)")
        }
    }

    private static func testMovingNarrowPeakAndFlatNeighbors() {
        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        let settings = ResonanceMask.Settings(
            lowHz: 100,
            highHz: 16000,
            depthDB: 12,
            sharpness: 0.5,
            selectivityDB: 6,
            protectLowHz: 0,
            protectHighHz: 0
        )

        let peakBins = [15, 43, 128, 341, 550]
        let expectedFullReduction = linearGain(reductionDB: 12.0)
        var gain = [Float](repeating: 0.0, count: mask.binCount)
        var previousPeak: Int? = nil

        for peakBin in peakBins {
            var levelDB = [Float](repeating: -40.0, count: mask.binCount)
            levelDB[peakBin] = -20.0 // +20 dB excess -> min(12, 20 - 6) = 12 dB reduction

            mask.apply(levelDB: levelDB, gain: &gain, settings: settings)

            expectNear(
                gain[peakBin],
                expectedFullReduction,
                "moving peak at bin \(peakBin) should attenuate by 12 dB"
            )

            for k in 0..<mask.binCount where k != peakBin {
                expect(
                    gain[k] == 1.0,
                    "flat neighbor/bin \(k) with peak at \(peakBin) must remain exact unity"
                )
            }

            if let prev = previousPeak {
                expect(
                    gain[prev] == 1.0,
                    "previous peak bin \(prev) must return to exact unity after peak moves to \(peakBin)"
                )
            }
            previousPeak = peakBin
        }

        // Partial attenuation below depthDB cap: +10 dB peak, 6 dB selectivity -> 4 dB reduction.
        var partialLevel = [Float](repeating: -40.0, count: mask.binCount)
        partialLevel[128] = -30.0
        mask.apply(levelDB: partialLevel, gain: &gain, settings: settings)
        expectNear(
            gain[128],
            linearGain(reductionDB: 4.0),
            "partial excess peak should attenuate by 4 dB"
        )
        expect(gain[127] == 1.0 && gain[129] == 1.0, "immediate flat neighbors should be exact unity")

        // Peak below selectivityDB threshold: +5 dB peak with 6 dB selectivity -> exact unity.
        var subThreshold = [Float](repeating: -40.0, count: mask.binCount)
        subThreshold[128] = -35.0
        mask.apply(levelDB: subThreshold, gain: &gain, settings: settings)
        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "sub-selectivity peak must remain exact unity at bin \(k)")
        }
    }

    private static func testSharpnessNarrowsNeighborhood() {
        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        // 7-bin broad plateau centered at bin 43 (~1008 Hz).
        var plateau = [Float](repeating: -40.0, count: mask.binCount)
        for k in 40...46 {
            plateau[k] = -20.0
        }

        let wideSettings = ResonanceMask.Settings(
            lowHz: 100,
            highHz: 16000,
            depthDB: 18,
            sharpness: 0.0,
            selectivityDB: 6
        )
        let narrowSettings = ResonanceMask.Settings(
            lowHz: 100,
            highHz: 16000,
            depthDB: 18,
            sharpness: 1.0,
            selectivityDB: 6
        )

        var gainWide = [Float](repeating: 0.0, count: mask.binCount)
        var gainNarrow = [Float](repeating: 0.0, count: mask.binCount)

        mask.apply(levelDB: plateau, gain: &gainWide, settings: wideSettings)
        mask.apply(levelDB: plateau, gain: &gainNarrow, settings: narrowSettings)

        expect(
            gainWide[43] < 0.5,
            "sharpness=0 wide neighborhood should reduce broad plateau center (got \(gainWide[43]))"
        )
        expect(
            gainNarrow[43] == 1.0,
            "sharpness=1 narrow neighborhood should leave broad plateau center at unity (got \(gainNarrow[43]))"
        )
        expect(
            gainNarrow[43] > gainWide[43],
            "higher sharpness must narrow neighborhood and reduce broad plateau less"
        )

        // Single-bin sharp peak must still receive full attenuation at both sharpness extremes.
        var spike = [Float](repeating: -40.0, count: mask.binCount)
        spike[43] = -20.0
        mask.apply(levelDB: spike, gain: &gainWide, settings: wideSettings)
        mask.apply(levelDB: spike, gain: &gainNarrow, settings: narrowSettings)

        let expectedSpikeGain = linearGain(reductionDB: 14.0)
        expectNear(gainWide[43], expectedSpikeGain, "narrow spike should reduce equally at sharpness=0")
        expectNear(gainNarrow[43], expectedSpikeGain, "narrow spike should reduce equally at sharpness=1")
    }

    private static func testProtectedRangeExactAndZeroDisables() {
        let size = 2048
        let rate = 48000.0
        let binHz = rate / Double(size)
        guard let mask = ResonanceMask(size: size, rate: rate) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        let protectLow = 800.0
        let protectHigh = 1500.0
        var settings = ResonanceMask.Settings(
            lowHz: 100,
            highHz: 16000,
            depthDB: 18,
            sharpness: 0.5,
            selectivityDB: 6,
            protectLowHz: protectLow,
            protectHighHz: protectHigh
        )

        var levelDB = [Float](repeating: -40.0, count: mask.binCount)
        levelDB[20] = -16.0  // ~469 Hz (outside protect, below)
        levelDB[35] = -16.0  // ~820 Hz (inside protect)
        levelDB[43] = -16.0  // ~1008 Hz (inside protect)
        levelDB[63] = -16.0  // ~1477 Hz (inside protect)
        levelDB[128] = -16.0 // ~3000 Hz (outside protect, above)

        var gain = [Float](repeating: 0.0, count: mask.binCount)
        mask.apply(levelDB: levelDB, gain: &gain, settings: settings)

        let expectedReduced = linearGain(reductionDB: 18.0)
        expectNear(gain[20], expectedReduced, "peak below protected range should be reduced")
        expectNear(gain[128], expectedReduced, "peak above protected range should be reduced")

        // Every bin inside protected range must be exact 1.0, including peaks.
        for k in 0..<mask.binCount {
            let freq = Double(k) * binHz
            if freq >= protectLow && freq <= protectHigh {
                expect(gain[k] == 1.0, "protected bin \(k) (\(freq) Hz) must be exact 1.0")
            }
        }

        // Single peak at 1008 Hz: verify zero protect disables protection.
        var singlePeak = [Float](repeating: -40.0, count: mask.binCount)
        singlePeak[43] = -16.0

        settings.protectLowHz = 0
        settings.protectHighHz = 0
        mask.apply(levelDB: singlePeak, gain: &gain, settings: settings)
        expectNear(
            gain[43],
            expectedReduced,
            "protectLowHz=0, protectHighHz=0 must disable protection"
        )

        settings.protectLowHz = 0
        settings.protectHighHz = 1500
        mask.apply(levelDB: singlePeak, gain: &gain, settings: settings)
        expectNear(
            gain[43],
            expectedReduced,
            "protectLowHz=0 must disable protection"
        )

        settings.protectLowHz = 800
        settings.protectHighHz = 0
        mask.apply(levelDB: singlePeak, gain: &gain, settings: settings)
        expectNear(
            gain[43],
            expectedReduced,
            "protectHighHz=0 must disable protection"
        )
    }

    private static func testOutsideRegionAndDCNyquist() {
        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        let settings = ResonanceMask.Settings(
            lowHz: 200,
            highHz: 4000,
            depthDB: 24,
            sharpness: 0.5,
            selectivityDB: 0
        )

        var levelDB = [Float](repeating: -40.0, count: mask.binCount)
        levelDB[0] = 0.0                  // DC
        levelDB[4] = -10.0                // ~93.75 Hz (< lowHz)
        levelDB[43] = -10.0               // ~1008 Hz (inside region)
        levelDB[300] = -10.0              // ~7031 Hz (> highHz)
        levelDB[mask.binCount - 1] = 0.0  // Nyquist

        var gain = [Float](repeating: 0.0, count: mask.binCount)
        mask.apply(levelDB: levelDB, gain: &gain, settings: settings)

        expect(gain[0] == 1.0, "DC must be exact unity")
        expect(gain[4] == 1.0, "bin below lowHz must be exact unity")
        expectNear(gain[43], linearGain(reductionDB: 24.0), "in-region peak should attenuate by 24 dB")
        expect(gain[300] == 1.0, "bin above highHz must be exact unity")
        expect(gain[mask.binCount - 1] == 1.0, "Nyquist must be exact unity")

        // Even when lowHz=0 and highHz=Nyquist, DC and Nyquist must remain exact unity.
        let fullBand = ResonanceMask.Settings(
            lowHz: 0,
            highHz: 24000,
            depthDB: 24,
            sharpness: 0.5,
            selectivityDB: 0
        )
        mask.apply(levelDB: levelDB, gain: &gain, settings: fullBand)
        expect(gain[0] == 1.0, "DC must remain exact unity even when lowHz=0")
        expect(gain[mask.binCount - 1] == 1.0, "Nyquist must remain exact unity even when highHz=Nyquist")

        // Inverted region (lowHz > highHz) must produce unity everywhere.
        let inverted = ResonanceMask.Settings(
            lowHz: 5000,
            highHz: 1000,
            depthDB: 24,
            sharpness: 0.5,
            selectivityDB: 0
        )
        mask.apply(levelDB: levelDB, gain: &gain, settings: inverted)
        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "inverted frequency region must produce unity at bin \(k)")
        }
    }

    private static func testSilenceAndNonFiniteInputs() {
        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        let settings = ResonanceMask.Settings(
            lowHz: 100,
            highHz: 16000,
            depthDB: 24,
            sharpness: 0.5,
            selectivityDB: 0
        )
        var gain = [Float](repeating: 0.0, count: mask.binCount)

        // All -infinity silence
        let negInf = [Float](repeating: -.infinity, count: mask.binCount)
        mask.apply(levelDB: negInf, gain: &gain, settings: settings)
        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "-inf silence must produce exact unity at bin \(k)")
        }

        // Deep floor silence (-144 dBFS)
        let deepSilence = [Float](repeating: -144.0, count: mask.binCount)
        mask.apply(levelDB: deepSilence, gain: &gain, settings: settings)
        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "-144 dBFS silence must produce exact unity at bin \(k)")
        }

        // Exact silence floor (-120 dBFS) with sub-floor variation
        var subFloor = [Float](repeating: -140.0, count: mask.binCount)
        subFloor[43] = -125.0
        subFloor[100] = -120.0
        mask.apply(levelDB: subFloor, gain: &gain, settings: settings)
        for k in 0..<mask.binCount {
            expect(gain[k] == 1.0, "sub-floor silence variation must produce exact unity at bin \(k)")
        }

        // Non-finite bins must yield exact unity and never poison valid bins with NaN.
        var mixed = [Float](repeating: -60.0, count: mask.binCount)
        mixed[10] = .nan
        mixed[11] = -.infinity
        mixed[12] = .infinity
        mixed[100] = -30.0 // +30 dB valid peak far from bins 10...12
        mask.apply(levelDB: mixed, gain: &gain, settings: settings)

        expect(gain[10] == 1.0, "NaN input bin must yield exact unity")
        expect(gain[11] == 1.0, "-inf input bin must yield exact unity")
        expect(gain[12] == 1.0, "+inf input bin must yield exact unity")
        expectNear(gain[100], linearGain(reductionDB: 24.0), "valid peak should still reduce cleanly")
        for k in 0..<mask.binCount {
            expect(gain[k].isFinite && gain[k] > 0.0 && gain[k] <= 1.0, "gain[\(k)] must be finite in (0, 1]")
        }
    }

    private static func testParameterClamping() {
        guard let mask = ResonanceMask(size: 2048, rate: 48000) else {
            expect(false, "valid ResonanceMask init failed")
            return
        }

        var levelDB = [Float](repeating: -50.0, count: mask.binCount)
        levelDB[100] = -10.0 // +40 dB excess
        var gain = [Float](repeating: 0.0, count: mask.binCount)

        // depthDB clamped to 24 dB max
        let overDepth = ResonanceMask.Settings(depthDB: 40, sharpness: 0.5, selectivityDB: 0)
        mask.apply(levelDB: levelDB, gain: &gain, settings: overDepth)
        expectNear(gain[100], linearGain(reductionDB: 24.0), "depthDB > 24 must clamp to 24 dB")

        // depthDB clamped to 0 dB min
        let negDepth = ResonanceMask.Settings(depthDB: -6, sharpness: 0.5, selectivityDB: 0)
        mask.apply(levelDB: levelDB, gain: &gain, settings: negDepth)
        expect(gain[100] == 1.0, "negative depthDB must clamp to 0 dB")

        // selectivityDB clamped to 30 dB max: 40 - 30 = 10 dB reduction
        let overSel = ResonanceMask.Settings(depthDB: 24, sharpness: 0.5, selectivityDB: 50)
        mask.apply(levelDB: levelDB, gain: &gain, settings: overSel)
        expectNear(gain[100], linearGain(reductionDB: 10.0), "selectivityDB > 30 must clamp to 30 dB")

        // selectivityDB clamped to 0 dB min: +6 dB peak -> 6 dB reduction
        var smallPeak = [Float](repeating: -50.0, count: mask.binCount)
        smallPeak[100] = -44.0
        let negSel = ResonanceMask.Settings(depthDB: 12, sharpness: 0.5, selectivityDB: -10)
        mask.apply(levelDB: smallPeak, gain: &gain, settings: negSel)
        expectNear(gain[100], linearGain(reductionDB: 6.0), "negative selectivityDB must clamp to 0 dB")
    }
}

extension ResonanceMaskTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Resonance mask")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ResonanceMaskTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ResonanceMaskTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ResonanceMaskTests-stderr.txt")
        }
    }
}
