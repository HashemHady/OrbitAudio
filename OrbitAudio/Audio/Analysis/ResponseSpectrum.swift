import Accelerate
import Foundation

public enum ResponseSpectrum {
    public struct Point: Equatable, Sendable {
        public let hz: Double
        public let db: Double
        public let phaseRadians: Double?
        public let groupDelayMS: Double?

        public init(
            hz: Double,
            db: Double,
            phaseRadians: Double?,
            groupDelayMS: Double?
        ) {
            self.hz = hz
            self.db = db
            self.phaseRadians = phaseRadians
            self.groupDelayMS = groupDelayMS
        }
    }

    private static let minimumFFTSize = 8
    private static let relativeNullThreshold = 1e-3 // -60 dB below peak magnitude
    private static let absoluteNullFloor = 1e-9     // -180 dB absolute floor
    private static let magnitudeDBFloor = 1e-10     // -200 dB finite dB floor

    public static func analyze(
        impulse: [Float],
        rate: Double,
        latencyFrames: Int
    ) -> [Point] {
        guard !impulse.isEmpty, rate.isFinite, rate > 0 else {
            return []
        }

        let fftSize = nextPowerOfTwo(max(impulse.count, minimumFFTSize))
        let halfSize = fftSize / 2
        let log2n = vDSP_Length(fftSize.trailingZeroBitCount)

        guard let setup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetupD(setup) }

        // Circularly shift left by algorithmic latency (mod fftSize) so phase
        // unwrapping operates on the delay-aligned response, and form the
        // time-weighted impulse (n - latencyFrames) * h[n] with the same shift
        // for analytic group delay evaluation.
        let shift = ((latencyFrames % fftSize) + fftSize) % fftSize

        var hReal = [Double](repeating: 0.0, count: halfSize)
        var hImag = [Double](repeating: 0.0, count: halfSize)
        var rReal = [Double](repeating: 0.0, count: halfSize)
        var rImag = [Double](repeating: 0.0, count: halfSize)

        let latencyDouble = Double(latencyFrames)
        for n in 0..<impulse.count {
            let sample = Double(impulse[n])
            let weighted = (Double(n) - latencyDouble) * sample
            let shiftedIndex = n >= shift ? (n - shift) : (n - shift + fftSize)
            let pairIndex = shiftedIndex >> 1
            if (shiftedIndex & 1) == 0 {
                hReal[pairIndex] = sample
                rReal[pairIndex] = weighted
            } else {
                hImag[pairIndex] = sample
                rImag[pairIndex] = weighted
            }
        }

        performForwardRealFFT(setup: setup, log2n: log2n, real: &hReal, imag: &hImag)
        performForwardRealFFT(setup: setup, log2n: log2n, real: &rReal, imag: &rImag)

        // vDSP_fft_zripD forward real FFT returns 2x the unscaled DFT
        // H[k] = sum_n h[n] e^{-j 2pi k n / N}.
        let fftScale = 0.5

        // Peak magnitude across DC, positive bins, and Nyquist for relative null masking.
        var peakMagnitude = 0.0
        let dcMag = abs(hReal[0] * fftScale)
        if dcMag.isFinite, dcMag > peakMagnitude {
            peakMagnitude = dcMag
        }
        let nyquistMag = abs(hImag[0] * fftScale)
        if nyquistMag.isFinite, nyquistMag > peakMagnitude {
            peakMagnitude = nyquistMag
        }
        for k in 1..<halfSize {
            let re = hReal[k] * fftScale
            let im = hImag[k] * fftScale
            let mag = hypot(re, im)
            if mag.isFinite, mag > peakMagnitude {
                peakMagnitude = mag
            }
        }

        let maskThreshold = max(peakMagnitude * relativeNullThreshold, absoluteNullFloor)
        let binHz = rate / Double(fftSize)
        let msPerSample = 1000.0 / rate

        var points: [Point] = []
        points.reserveCapacity(halfSize - 1)

        var hasPreviousPhase = false
        var previousWrappedPhase = 0.0
        var previousUnwrappedPhase = 0.0

        for k in 1..<halfSize {
            let hz = Double(k) * binHz
            let re = hReal[k] * fftScale
            let im = hImag[k] * fftScale
            let mag = hypot(re, im)
            let safeMag = mag.isFinite ? max(mag, magnitudeDBFloor) : magnitudeDBFloor
            let rawDB = 20.0 * log10(safeMag)
            let db = rawDB == 0.0 ? 0.0 : rawDB

            guard mag.isFinite, mag > maskThreshold else {
                points.append(
                    Point(hz: hz, db: db, phaseRadians: nil, groupDelayMS: nil)
                )
                continue
            }

            let rawWrapped = atan2(im, re)
            let wrapped = rawWrapped == 0.0 ? 0.0 : rawWrapped
            let unwrapped: Double
            if hasPreviousPhase {
                var delta = wrapped - previousWrappedPhase
                if delta > .pi {
                    delta -= 2.0 * .pi
                } else if delta <= -.pi {
                    delta += 2.0 * .pi
                }
                unwrapped = previousUnwrappedPhase + delta
            } else {
                unwrapped = wrapped
                hasPreviousPhase = true
            }
            previousWrappedPhase = wrapped
            previousUnwrappedPhase = unwrapped

            // Analytic group delay: tau_g(w) = Re(DFT{(n - D) * h[n]} / DFT{h[n]}).
            let rRe = rReal[k] * fftScale
            let rIm = rImag[k] * fftScale
            let magSquared = re * re + im * im
            let rawDelaySamples = (rRe * re + rIm * im) / magSquared
            let rawDelayMS = rawDelaySamples * msPerSample
            let groupDelayMS: Double?
            if rawDelayMS.isFinite {
                groupDelayMS = rawDelayMS == 0.0 ? 0.0 : rawDelayMS
            } else {
                groupDelayMS = nil
            }

            let cleanPhase = unwrapped == 0.0 ? 0.0 : unwrapped
            points.append(
                Point(
                    hz: hz,
                    db: db,
                    phaseRadians: cleanPhase,
                    groupDelayMS: groupDelayMS
                )
            )
        }

        return points
    }

    private static func performForwardRealFFT(
        setup: FFTSetupD,
        log2n: vDSP_Length,
        real: inout [Double],
        imag: inout [Double]
    ) {
        real.withUnsafeMutableBufferPointer { realBuffer in
            imag.withUnsafeMutableBufferPointer { imagBuffer in
                guard let realBase = realBuffer.baseAddress,
                      let imagBase = imagBuffer.baseAddress else {
                    return
                }
                var split = DSPDoubleSplitComplex(realp: realBase, imagp: imagBase)
                vDSP_fft_zripD(
                    setup,
                    &split,
                    1,
                    log2n,
                    FFTDirection(kFFTDirection_Forward)
                )
            }
        }
    }

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var power = 1
        while power < value {
            power <<= 1
        }
        return power
    }
}