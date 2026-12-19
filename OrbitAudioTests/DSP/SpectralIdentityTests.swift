import Testing
import Darwin

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextSignedUnit() -> Float {
        let bits = nextUInt64() >> 40
        let unit = Float(bits) / Float(1 << 24)
        return unit * 2.0 - 1.0
    }
}

struct SpectralIdentityTests {
    private static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func makeStereoTestSignal(length: Int) -> (left: [Float], right: [Float]) {
        var rngL = SeededRNG(seed: 0x0B17_59EC_71A1_0001)
        var rngR = SeededRNG(seed: 0x0B17_59EC_71A1_0002)

        var left = [Float](repeating: 0, count: length)
        var right = [Float](repeating: 0, count: length)

        for i in 0..<length {
            let alt: Float = (i & 1) == 0 ? 1.0 : -1.0

            // Distinct DC, alternating (Nyquist), and seeded broadband noise per channel
            let dcL: Float = i < (length / 2) ? 0.18 : -0.11
            let dcR: Float = i < (length / 2) ? -0.14 : 0.16

            let nyqL: Float = 0.15 * alt
            let nyqR: Float = -0.12 * alt

            let noiseL: Float = 0.22 * rngL.nextSignedUnit()
            let noiseR: Float = 0.22 * rngR.nextSignedUnit()

            left[i] = dcL + nyqL + noiseL
            right[i] = dcR + nyqR + noiseR
        }

        // Distinct stereo impulses including very first samples
        if length > 0 { left[0] += 0.42 }
        if length > 1 { right[1] -= 0.42 }
        if length > 37 { left[37] -= 0.35 }
        if length > 113 { right[113] += 0.38 }
        if length > 1029 { left[1029] += 0.33 }
        if length > 1541 { right[1541] -= 0.31 }

        return (left, right)
    }

    private static func runChunked(
        ola: SpectralOLA,
        inputL: [Float],
        inputR: [Float],
        zeroTail: Int,
        chunkSchedule: [Int]
    ) -> (left: [Float], right: [Float]) {
        let totalFrames = inputL.count + zeroTail
        var workL = [Float](repeating: 0, count: totalFrames)
        var workR = [Float](repeating: 0, count: totalFrames)
        for i in 0..<inputL.count {
            workL[i] = inputL[i]
            workR[i] = inputR[i]
        }

        workL.withUnsafeMutableBufferPointer { lBuf in
            workR.withUnsafeMutableBufferPointer { rBuf in
                guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else {
                    check(false, "Failed to obtain buffer base addresses")
                    return
                }
                var pos = 0
                var idx = 0
                while pos < totalFrames {
                    let req = chunkSchedule[idx % chunkSchedule.count]
                    idx += 1
                    let chunk = min(req, totalFrames - pos)
                    ola.process(lBase.advanced(by: pos), rBase.advanced(by: pos), chunk)
                    pos += chunk
                }
            }
        }

        return (workL, workR)
    }

    private static func rmsDBFS(_ sumSq: Double, count: Int) -> Double {
        let rms = Darwin.sqrt(sumSq / Double(count))
        if rms == 0.0 {
            return -Double.infinity
        }
        return 20.0 * Darwin.log10(rms)
    }

    private static func verifyIdentity(
        ola: SpectralOLA,
        size: Int,
        label: String
    ) -> (left: [Float], right: [Float]) {
        check(
            ola.latencyFrames == size,
            "\(label): expected latencyFrames == \(size), got \(ola.latencyFrames)"
        )

        let signalLength = 8192
        let latency = ola.latencyFrames
        let (inL, inR) = makeStereoTestSignal(length: signalLength)
        let chunks = [1, 7, 257, 1000, 0, 3, 19, 512, 13, 1000, 257, 7, 1]

        let (outL, outR) = runChunked(
            ola: ola,
            inputL: inL,
            inputR: inR,
            zeroTail: latency,
            chunkSchedule: chunks
        )

        // 1. Verify initial zero-padded latency silence
        var leadMaxL: Float = 0
        var leadMaxR: Float = 0
        for i in 0..<latency {
            check(!outL[i].isNaN && !outR[i].isNaN, "\(label): NaN in leading latency region")
            leadMaxL = max(leadMaxL, abs(outL[i]))
            leadMaxR = max(leadMaxR, abs(outR[i]))
        }
        check(
            leadMaxL < 1e-6 && leadMaxR < 1e-6,
            "\(label): non-zero leading latency output (L=\(leadMaxL), R=\(leadMaxR))"
        )

        // 2. Verify delayed null RMS < -90 dBFS from first sample (index 0 ..< signalLength)
        var errSqL = 0.0
        var errSqR = 0.0
        var sigSqL = 0.0
        var sigSqR = 0.0
        var firstSampleErrL: Float = 0
        var firstSampleErrR: Float = 0

        for i in 0..<signalLength {
            let yL = outL[i + latency]
            let yR = outR[i + latency]
            check(!yL.isNaN && !yR.isNaN, "\(label): NaN in output at sample \(i)")

            let dL = Double(yL) - Double(inL[i])
            let dR = Double(yR) - Double(inR[i])
            errSqL += dL * dL
            errSqR += dR * dR
            sigSqL += Double(inL[i]) * Double(inL[i])
            sigSqR += Double(inR[i]) * Double(inR[i])

            if i == 0 {
                firstSampleErrL = abs(yL - inL[0])
                firstSampleErrR = abs(yR - inR[0])
            }
        }

        let dbL = rmsDBFS(errSqL, count: signalLength)
        let dbR = rmsDBFS(errSqR, count: signalLength)
        let sigRmsL = Darwin.sqrt(sigSqL / Double(signalLength))
        let sigRmsR = Darwin.sqrt(sigSqR / Double(signalLength))

        check(sigRmsL > 0.1 && sigRmsR > 0.1, "\(label): test signal energy too low")
        check(
            firstSampleErrL < 1e-4 && firstSampleErrR < 1e-4,
            "\(label): first-sample mismatch (L=\(firstSampleErrL), R=\(firstSampleErrR))"
        )
        check(
            !dbL.isNaN && dbL < -90.0,
            "\(label): Left delayed null RMS \(dbL) dBFS >= -90 dBFS"
        )
        check(
            !dbR.isNaN && dbR < -90.0,
            "\(label): Right delayed null RMS \(dbR) dBFS >= -90 dBFS"
        )

        print("\(label): latency=\(latency) nullRMS_L=\(dbL) dBFS nullRMS_R=\(dbR) dBFS")
        return (outL, outR)
    }

    private static func testInvalidAndValidSizes() {
        // Default initializer (2048)
        guard let defaultOLA = SpectralOLA() else {
            check(false, "Default SpectralOLA() returned nil")
            return
        }
        check(
            defaultOLA.latencyFrames == 2048,
            "Default latencyFrames expected 2048, got \(defaultOLA.latencyFrames)"
        )

        // All valid power-of-two sizes in 512...8192
        for validSize in [512, 1024, 2048, 4096, 8192] {
            guard let ola = SpectralOLA(size: validSize) else {
                check(false, "Valid size \(validSize) returned nil")
                return
            }
            check(
                ola.latencyFrames == validSize,
                "Size \(validSize) latencyFrames mismatch: \(ola.latencyFrames)"
            )
        }

        // Invalid sizes: out of range or non-power-of-two
        let invalidSizes = [
            -2048, -1, 0, 1, 2, 128, 256, 511,
            513, 768, 1000, 1536, 2047, 2049, 3000, 6144, 8191,
            8193, 16384, 32768
        ]
        for badSize in invalidSizes {
            check(
                SpectralOLA(size: badSize) == nil,
                "Invalid size \(badSize) unexpectedly initialized"
            )
        }
        print("Sizes validation: passed")
    }

    private static func testSizeAndReset(_ size: Int) {
        guard let ola = SpectralOLA(size: size) else {
            check(false, "Failed to initialize SpectralOLA(size: \(size))")
            return
        }

        // First clean run
        let firstRun = verifyIdentity(ola: ola, size: size, label: "N=\(size) initial")

        // Dirty internal rings and mid-hop state with a non-hop-aligned chunk
        var dirtyL = [Float](repeating: 0.75, count: 137)
        var dirtyR = [Float](repeating: -0.65, count: 137)
        dirtyL.withUnsafeMutableBufferPointer { lBuf in
            dirtyR.withUnsafeMutableBufferPointer { rBuf in
                if let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress {
                    ola.process(lBase, rBase, 137)
                }
            }
        }

        // Reset and verify identical clean behavior
        ola.reset()
        let resetRun = verifyIdentity(ola: ola, size: size, label: "N=\(size) post-reset")

        check(
            firstRun.left.count == resetRun.left.count && firstRun.right.count == resetRun.right.count,
            "N=\(size) post-reset output length mismatch"
        )
        for i in 0..<firstRun.left.count {
            check(
                firstRun.left[i] == resetRun.left[i] && firstRun.right[i] == resetRun.right[i],
                "N=\(size) post-reset output diverged at sample \(i)"
            )
        }
        print("N=\(size) reset bit-exact match: passed")
    }

    static func main() {
        testInvalidAndValidSizes()
        testSizeAndReset(512)
        testSizeAndReset(2048)
        print("PASS: SpectralIdentityTests")
    }
}

extension SpectralIdentityTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Spectral identity")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { SpectralIdentityTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SpectralIdentityTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SpectralIdentityTests-stderr.txt")
        }
    }
}
