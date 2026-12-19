import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum TransientSplitTests {
    static func main() {
        testInitValidation()
        testSilenceAndDenormals()
        testZeroDelayImpulse()
        testSeededPulseOverPadIrregularChunks()
        testCrossPannedStereoRatioPreservation()
        testMultipleSampleRates()
        print("ALL ORBIT TRANSIENT SPLIT TESTS PASSED")
    }

    // MARK: - Deterministic PRNG

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextUnitFloat() -> Float {
            let bits = nextUInt64() >> 11
            let unit = Double(bits) * (1.0 / 9_007_199_254_740_992.0)
            return Float(unit * 2.0 - 1.0)
        }
    }

    // MARK: - Assertions & DSP Helpers

    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            print("FAIL: \(message)")
            exit(1)
        }
    }

    private struct SplitOutput {
        var attackL: [Float]
        var attackR: [Float]
        var sustainL: [Float]
        var sustainR: [Float]
    }

    private static func processChunks(
        splitter: TransientSplit,
        left: [Float],
        right: [Float],
        chunkSizes: [Int]
    ) -> SplitOutput {
        let count = left.count
        check(right.count == count, "left and right input buffers must match")

        var attackL = [Float](repeating: 0.0, count: count)
        var attackR = [Float](repeating: 0.0, count: count)
        var sustainL = [Float](repeating: 0.0, count: count)
        var sustainR = [Float](repeating: 0.0, count: count)

        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                attackL.withUnsafeMutableBufferPointer { aLBuf in
                    attackR.withUnsafeMutableBufferPointer { aRBuf in
                        sustainL.withUnsafeMutableBufferPointer { sLBuf in
                            sustainR.withUnsafeMutableBufferPointer { sRBuf in
                                guard
                                    let lPtr = lBuf.baseAddress,
                                    let rPtr = rBuf.baseAddress,
                                    let aLPtr = aLBuf.baseAddress,
                                    let aRPtr = aRBuf.baseAddress,
                                    let sLPtr = sLBuf.baseAddress,
                                    let sRPtr = sRBuf.baseAddress
                                else {
                                    return
                                }

                                var offset = 0
                                var chunkIdx = 0
                                while offset < count {
                                    let requested = chunkSizes[chunkIdx % chunkSizes.count]
                                    chunkIdx += 1
                                    let n = min(requested, count - offset)
                                    splitter.process(
                                        lPtr.advanced(by: offset),
                                        rPtr.advanced(by: offset),
                                        attackL: aLPtr.advanced(by: offset),
                                        attackR: aRPtr.advanced(by: offset),
                                        sustainL: sLPtr.advanced(by: offset),
                                        sustainR: sRPtr.advanced(by: offset),
                                        count: n
                                    )
                                    if n > 0 {
                                        offset += n
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return SplitOutput(
            attackL: attackL,
            attackR: attackR,
            sustainL: sustainL,
            sustainR: sustainR
        )
    }

    private static func energy(_ samples: [Float], in range: Range<Int>) -> Double {
        var sumSq = 0.0
        for i in range {
            let v = Double(samples[i])
            sumSq += v * v
        }
        return sumSq
    }

    private static func rms(_ samples: [Float], in range: Range<Int>) -> Double {
        guard !range.isEmpty else { return 0.0 }
        return sqrt(energy(samples, in: range) / Double(range.count))
    }

    private static func attackFraction(
        left: [Float],
        right: [Float],
        output: SplitOutput,
        in range: Range<Int>
    ) -> Double {
        let inEnergy = energy(left, in: range) + energy(right, in: range)
        guard inEnergy > 0.0 else { return 0.0 }
        let attEnergy = energy(output.attackL, in: range) + energy(output.attackR, in: range)
        return attEnergy / inEnergy
    }

    private static func recombinationRmsDb(
        original: [Float],
        attack: [Float],
        sustain: [Float]
    ) -> Double {
        var sumSq = 0.0
        for i in 0..<original.count {
            let recombined = attack[i] + sustain[i]
            let err = Double(recombined - original[i])
            sumSq += err * err
        }
        let errRms = sqrt(sumSq / Double(max(original.count, 1)))
        if errRms == 0.0 {
            return -Double.infinity
        }
        return 20.0 * log10(errRms)
    }

    private static func makeSeededPulseOverPad(
        rate: Double,
        seed: UInt64,
        padGainL: Float,
        padGainR: Float,
        burstGainL: Float,
        burstGainR: Float
    ) -> (left: [Float], right: [Float]) {
        let total = Int(rate * 1.2)
        var left = [Float](repeating: 0.0, count: total)
        var right = [Float](repeating: 0.0, count: total)
        var rng = SplitMix64(seed: seed)

        let burst1Start = Int(rate * 0.40)
        let burst2Start = Int(rate * 0.85)
        let burstLength = Int(rate * 0.035)

        for i in 0..<total {
            let t = Double(i) / rate
            let padMono = Float(
                0.10 * sin(2.0 * Double.pi * 220.0 * t)
                + 0.06 * sin(2.0 * Double.pi * 330.0 * t)
                + 0.04 * sin(2.0 * Double.pi * 440.0 * t)
            )

            var burstMono: Float = 0.0
            if i >= burst1Start && i < burst1Start + burstLength {
                let dt = Double(i - burst1Start) / rate
                let env = (1.0 - exp(-dt / 0.0002)) * exp(-dt / 0.010)
                let body = 0.55 * rng.nextUnitFloat() + 0.45 * Float(sin(2.0 * Double.pi * 1100.0 * dt))
                burstMono = Float(0.95 * env) * body
            } else if i >= burst2Start && i < burst2Start + burstLength {
                let dt = Double(i - burst2Start) / rate
                let env = (1.0 - exp(-dt / 0.0002)) * exp(-dt / 0.009)
                let body = 0.55 * rng.nextUnitFloat() + 0.45 * Float(sin(2.0 * Double.pi * 950.0 * dt))
                burstMono = Float(0.85 * env) * body
            }

            left[i] = padMono * padGainL + burstMono * burstGainL
            right[i] = padMono * padGainR + burstMono * burstGainR
        }

        return (left, right)
    }

    // MARK: - Tests

    private static func testInitValidation() {
        check(TransientSplit(rate: 0.0) == nil, "rate 0 must return nil")
        check(TransientSplit(rate: -48_000.0) == nil, "negative rate must return nil")
        check(TransientSplit(rate: .nan) == nil, "NaN rate must return nil")
        check(TransientSplit(rate: .infinity) == nil, "+Inf rate must return nil")
        check(TransientSplit(rate: -.infinity) == nil, "-Inf rate must return nil")

        check(TransientSplit(rate: 44_100.0) != nil, "44.1 kHz must succeed")
        check(TransientSplit(rate: 48_000.0) != nil, "48 kHz must succeed")
        check(TransientSplit(rate: 96_000.0) != nil, "96 kHz must succeed")
        check(TransientSplit(rate: 192_000.0) != nil, "192 kHz must succeed")
    }

    private static func testSilenceAndDenormals() {
        guard let splitter = TransientSplit(rate: 48_000.0) else {
            check(false, "failed to create 48 kHz splitter")
            return
        }

        // Pure silence.
        let silentL = [Float](repeating: 0.0, count: 2048)
        let silentR = [Float](repeating: 0.0, count: 2048)
        let silentOut = processChunks(
            splitter: splitter,
            left: silentL,
            right: silentR,
            chunkSizes: [0, 1, 17, 256, 513]
        )
        for i in 0..<2048 {
            check(silentOut.attackL[i] == 0.0 && silentOut.attackR[i] == 0.0, "silence attack must be 0")
            check(silentOut.sustainL[i] == 0.0 && silentOut.sustainR[i] == 0.0, "silence sustain must be 0")
        }

        // Subnormal/denormal inputs and long decay tail after full-scale impulse.
        let total = 48_000 * 2
        var denormL = [Float](repeating: 0.0, count: total)
        var denormR = [Float](repeating: 0.0, count: total)
        denormL[0] = 1.0
        denormR[0] = -0.5
        for i in 1..<128 {
            denormL[i] = (i % 2 == 0) ? Float.leastNonzeroMagnitude : -1.0e-40
            denormR[i] = (i % 2 == 0) ? -Float.leastNonzeroMagnitude : 1.0e-39
        }

        splitter.reset()
        let out = processChunks(
            splitter: splitter,
            left: denormL,
            right: denormR,
            chunkSizes: [1, 3, 19, 128, 1024]
        )

        for i in 0..<total {
            check(
                out.attackL[i].isFinite && out.attackR[i].isFinite
                    && out.sustainL[i].isFinite && out.sustainR[i].isFinite,
                "all outputs must remain finite on denormal/decay input at sample \(i)"
            )
        }

        let tailStart = total - 1024
        for i in tailStart..<total {
            check(
                out.attackL[i] == 0.0 && out.attackR[i] == 0.0
                    && out.sustainL[i] == 0.0 && out.sustainR[i] == 0.0,
                "decay tail must flush cleanly to zero at sample \(i)"
            )
        }

        // Negative count must be a safe no-op.
        let dummyL: [Float] = [0.25]
        let dummyR: [Float] = [-0.25]
        var outAL: [Float] = [123.0]
        var outAR: [Float] = [123.0]
        var outSL: [Float] = [123.0]
        var outSR: [Float] = [123.0]
        splitter.process(
            dummyL,
            dummyR,
            attackL: &outAL,
            attackR: &outAR,
            sustainL: &outSL,
            sustainR: &outSR,
            count: -4
        )
        check(
            outAL[0] == 123.0 && outAR[0] == 123.0 && outSL[0] == 123.0 && outSR[0] == 123.0,
            "negative count must not modify output buffers"
        )
    }

    private static func testZeroDelayImpulse() {
        guard let splitter = TransientSplit(rate: 48_000.0) else {
            check(false, "failed to create 48 kHz splitter")
            return
        }

        let k = 64
        var left = [Float](repeating: 0.0, count: 256)
        var right = [Float](repeating: 0.0, count: 256)
        left[k] = 0.9
        right[k] = 0.45

        let out = processChunks(splitter: splitter, left: left, right: right, chunkSizes: [256])

        for i in 0..<k {
            check(
                out.attackL[i] == 0.0 && out.attackR[i] == 0.0
                    && out.sustainL[i] == 0.0 && out.sustainR[i] == 0.0,
                "pre-impulse samples must be strictly zero"
            )
        }

        check(out.attackL[k] > 0.0 && out.attackR[k] > 0.0, "zero-delay attack must respond on exact impulse sample")
        check(
            abs((out.attackL[k] + out.sustainL[k]) - left[k]) < 1.0e-6,
            "impulse L recombination must be exact"
        )
        check(
            abs((out.attackR[k] + out.sustainR[k]) - right[k]) < 1.0e-6,
            "impulse R recombination must be exact"
        )
        check(
            abs(out.attackL[k] / out.attackR[k] - 2.0) < 1.0e-5,
            "impulse stereo ratio must be preserved"
        )
    }

    private static func testSeededPulseOverPadIrregularChunks() {
        let rate = 48_000.0
        let panL: Float = 0.85
        let panR: Float = 0.45
        let expectedRatio = Double(panL / panR)

        let signal = makeSeededPulseOverPad(
            rate: rate,
            seed: 0x5432_305F_4F52_4249,
            padGainL: panL,
            padGainR: panR,
            burstGainL: panL,
            burstGainR: panR
        )

        guard let irregularSplitter = TransientSplit(rate: rate),
              let monolithicSplitter = TransientSplit(rate: rate)
        else {
            check(false, "failed to initialize 48 kHz splitters")
            return
        }

        let irregularChunks = [1, 7, 0, 13, 64, 3, 127, 256, 19, 511, 5, 1024, 17, 384, 2, 89]
        let out = processChunks(
            splitter: irregularSplitter,
            left: signal.left,
            right: signal.right,
            chunkSizes: irregularChunks
        )

        // 1. Flat recombination RMS below -90 dBFS.
        let recombDbL = recombinationRmsDb(original: signal.left, attack: out.attackL, sustain: out.sustainL)
        let recombDbR = recombinationRmsDb(original: signal.right, attack: out.attackR, sustain: out.sustainR)
        check(recombDbL < -90.0, "L recombination RMS \(recombDbL) dBFS must be < -90 dBFS")
        check(recombDbR < -90.0, "R recombination RMS \(recombDbR) dBFS must be < -90 dBFS")

        // 2. Mask boundedness and identical L/R mask per sample.
        for i in 0..<signal.left.count {
            let l = signal.left[i]
            let r = signal.right[i]
            let aL = out.attackL[i]
            let aR = out.attackR[i]
            let sL = out.sustainL[i]
            let sR = out.sustainR[i]

            check(
                aL.isFinite && aR.isFinite && sL.isFinite && sR.isFinite,
                "non-finite output at sample \(i)"
            )
            check(abs(aL) <= abs(l) + 1.0e-6, "attackL exceeds input magnitude at sample \(i)")
            check(abs(aR) <= abs(r) + 1.0e-6, "attackR exceeds input magnitude at sample \(i)")
            check(abs(sL) <= abs(l) + 1.0e-6, "sustainL exceeds input magnitude at sample \(i)")
            check(abs(sR) <= abs(r) + 1.0e-6, "sustainR exceeds input magnitude at sample \(i)")

            // Stereo cross-product identity: attackL * R == attackR * L and sustainL * R == sustainR * L.
            let attCross = abs(Double(aL) * Double(r) - Double(aR) * Double(l))
            let susCross = abs(Double(sL) * Double(r) - Double(sR) * Double(l))
            check(attCross < 1.0e-6, "attack stereo cross-product drift \(attCross) at sample \(i)")
            check(susCross < 1.0e-6, "sustain stereo cross-product drift \(susCross) at sample \(i)")

            if abs(l) > 1.0e-3 && abs(r) > 1.0e-3 {
                let maskL = aL / l
                let maskR = aR / r
                check(maskL >= -1.0e-5 && maskL <= 1.0 + 1.0e-5, "maskL out of 0...1 at sample \(i)")
                check(abs(maskL - maskR) < 1.0e-5, "L/R mask mismatch at sample \(i): \(maskL) vs \(maskR)")
            }
        }

        // 3. Attack fraction significantly higher on burst windows than stable pad windows.
        let stablePre = Int(rate * 0.20)..<Int(rate * 0.38)
        let burst1 = Int(rate * 0.400)..<Int(rate * 0.410)
        let stableMid = Int(rate * 0.62)..<Int(rate * 0.80)
        let burst2 = Int(rate * 0.850)..<Int(rate * 0.860)

        let stablePreFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: stablePre)
        let burst1Frac = attackFraction(left: signal.left, right: signal.right, output: out, in: burst1)
        let stableMidFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: stableMid)
        let burst2Frac = attackFraction(left: signal.left, right: signal.right, output: out, in: burst2)

        check(stablePreFrac < 0.05, "pre-burst stable pad attack fraction \(stablePreFrac) too high")
        check(stableMidFrac < 0.05, "mid stable pad attack fraction \(stableMidFrac) too high")
        check(burst1Frac > 0.40, "burst 1 attack fraction \(burst1Frac) too low")
        check(burst2Frac > 0.35, "burst 2 attack fraction \(burst2Frac) too low")
        check(
            burst1Frac > stablePreFrac + 0.35,
            "burst 1 attack fraction (\(burst1Frac)) must exceed stable pad (\(stablePreFrac))"
        )
        check(
            burst2Frac > stableMidFrac + 0.30,
            "burst 2 attack fraction (\(burst2Frac)) must exceed stable pad (\(stableMidFrac))"
        )

        // 4. Preserve RMS stereo ratios on both attack and sustain buses.
        let burstAttackRatio = rms(out.attackL, in: burst1) / rms(out.attackR, in: burst1)
        let burstSustainRatio = rms(out.sustainL, in: burst1) / rms(out.sustainR, in: burst1)
        let padSustainRatio = rms(out.sustainL, in: stablePre) / rms(out.sustainR, in: stablePre)

        check(
            abs(burstAttackRatio - expectedRatio) < 1.0e-4,
            "burst attack RMS stereo ratio \(burstAttackRatio) != \(expectedRatio)"
        )
        check(
            abs(burstSustainRatio - expectedRatio) < 1.0e-4,
            "burst sustain RMS stereo ratio \(burstSustainRatio) != \(expectedRatio)"
        )
        check(
            abs(padSustainRatio - expectedRatio) < 1.0e-4,
            "pad sustain RMS stereo ratio \(padSustainRatio) != \(expectedRatio)"
        )

        // 5. Chunk-size invariance (irregular chunks vs single monolithic call).
        let monoOut = processChunks(
            splitter: monolithicSplitter,
            left: signal.left,
            right: signal.right,
            chunkSizes: [signal.left.count]
        )
        for i in 0..<signal.left.count {
            check(
                out.attackL[i] == monoOut.attackL[i]
                    && out.attackR[i] == monoOut.attackR[i]
                    && out.sustainL[i] == monoOut.sustainL[i]
                    && out.sustainR[i] == monoOut.sustainR[i],
                "chunk-size invariance mismatch at sample \(i)"
            )
        }

        // 6. reset() determinism.
        irregularSplitter.reset()
        let resetOut = processChunks(
            splitter: irregularSplitter,
            left: signal.left,
            right: signal.right,
            chunkSizes: [29, 3, 257, 1, 64]
        )
        for i in 0..<signal.left.count {
            check(
                out.attackL[i] == resetOut.attackL[i]
                    && out.attackR[i] == resetOut.attackR[i]
                    && out.sustainL[i] == resetOut.sustainL[i]
                    && out.sustainR[i] == resetOut.sustainR[i],
                "reset() output mismatch at sample \(i)"
            )
        }
    }

    private static func testCrossPannedStereoRatioPreservation() {
        let rate = 48_000.0
        // Pad panned left, bursts panned strongly right: verifies stereo-linked detector
        // triggers on right-heavy transients and preserves exact sample-wise L/R ratios.
        let signal = makeSeededPulseOverPad(
            rate: rate,
            seed: 0x0B17_A0D1_0000_0020,
            padGainL: 0.90,
            padGainR: 0.30,
            burstGainL: 0.25,
            burstGainR: 0.95
        )

        guard let splitter = TransientSplit(rate: rate) else {
            check(false, "failed to create 48 kHz splitter")
            return
        }

        let out = processChunks(
            splitter: splitter,
            left: signal.left,
            right: signal.right,
            chunkSizes: [5, 37, 128, 11, 512]
        )

        let stablePre = Int(rate * 0.20)..<Int(rate * 0.38)
        let burst1 = Int(rate * 0.400)..<Int(rate * 0.410)
        let stableFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: stablePre)
        let burstFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: burst1)

        check(burstFrac > stableFrac + 0.30, "right-panned burst must still trigger stereo-linked attack mask")

        for i in 0..<signal.left.count {
            let l = Double(signal.left[i])
            let r = Double(signal.right[i])
            let attCross = abs(Double(out.attackL[i]) * r - Double(out.attackR[i]) * l)
            let susCross = abs(Double(out.sustainL[i]) * r - Double(out.sustainR[i]) * l)
            check(attCross < 1.0e-6, "cross-panned attack stereo ratio drift \(attCross) at sample \(i)")
            check(susCross < 1.0e-6, "cross-panned sustain stereo ratio drift \(susCross) at sample \(i)")
        }
    }

    private static func testMultipleSampleRates() {
        for rate in [44_100.0, 96_000.0] {
            let signal = makeSeededPulseOverPad(
                rate: rate,
                seed: 0x1234_5678_9ABC_DEF0,
                padGainL: 0.70,
                padGainR: 0.90,
                burstGainL: 0.70,
                burstGainR: 0.90
            )
            guard let splitter = TransientSplit(rate: rate) else {
                check(false, "failed to create splitter at \(rate) Hz")
                return
            }

            let out = processChunks(
                splitter: splitter,
                left: signal.left,
                right: signal.right,
                chunkSizes: [1, 13, 64, 257, 3, 1024]
            )

            let recombDbL = recombinationRmsDb(original: signal.left, attack: out.attackL, sustain: out.sustainL)
            let recombDbR = recombinationRmsDb(original: signal.right, attack: out.attackR, sustain: out.sustainR)
            check(recombDbL < -90.0 && recombDbR < -90.0, "recombination failed at \(rate) Hz")

            let stablePre = Int(rate * 0.20)..<Int(rate * 0.38)
            let burst1 = Int(rate * 0.400)..<Int(rate * 0.410)
            let stableFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: stablePre)
            let burstFrac = attackFraction(left: signal.left, right: signal.right, output: out, in: burst1)
            check(
                burstFrac > stableFrac + 0.30,
                "burst attack fraction (\(burstFrac)) must exceed stable pad (\(stableFrac)) at \(rate) Hz"
            )
        }
    }
}

extension TransientSplitTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Transient split")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { TransientSplitTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "TransientSplitTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "TransientSplitTests-stderr.txt")
        }
    }
}
