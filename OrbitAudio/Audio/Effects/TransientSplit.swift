#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Zero-delay stereo-linked dual-envelope transient splitter.
///
/// Splits an input stereo stream into complementary `attack` and `sustain` outputs
/// using an identical bounded `0...1` onset mask on both channels:
/// - `attack = x * mask`
/// - `sustain = x - attack`
///
/// Real-time render safe: `process(...)` and `reset()` perform no allocations,
/// no locks, no logging, and no array mutations.
public final class TransientSplit {
    // Envelope and mask smoothing time constants (seconds).
    private static let fastAttackSeconds: Double = 0.00025
    private static let fastReleaseSeconds: Double = 0.030
    private static let slowAttackSeconds: Double = 0.035
    private static let slowReleaseSeconds: Double = 0.085
    private static let maskAttackSeconds: Double = 0.00020
    private static let maskReleaseSeconds: Double = 0.018

    // Floors for level-independent detection near silence and denormal prevention.
    private static let detectorFloor: Double = 1.0e-6
    private static let envelopeDenormalFloor: Double = 1.0e-20
    private static let maskDenormalFloor: Double = 1.0e-9

    // Normalized contrast thresholds mapping (fast - slow) / (fast + floor) to 0...1.
    private static let contrastLow: Double = 0.12
    private static let contrastHigh: Double = 0.65
    private static let invContrastSpan: Double = 1.0 / (0.65 - 0.12)

    /// Sample rate in Hz configured at initialization.
    public let sampleRate: Double

    // Precomputed 1-pole exponential smoothing coefficients.
    private let fastAttackCoeff: Double
    private let fastReleaseCoeff: Double
    private let slowAttackCoeff: Double
    private let slowReleaseCoeff: Double
    private let maskAttackCoeff: Double
    private let maskReleaseCoeff: Double

    // Persistent filter states.
    private var fastEnv: Double = 0.0
    private var slowEnv: Double = 0.0
    private var maskState: Double = 0.0

    /// Creates a transient splitter for a positive, finite sample rate in Hz.
    /// Returns `nil` if `rate` is non-positive or non-finite.
    public init?(rate: Double) {
        guard rate.isFinite, rate > 0.0 else {
            return nil
        }
        self.sampleRate = rate
        self.fastAttackCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.fastAttackSeconds
        )
        self.fastReleaseCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.fastReleaseSeconds
        )
        self.slowAttackCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.slowAttackSeconds
        )
        self.slowReleaseCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.slowReleaseSeconds
        )
        self.maskAttackCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.maskAttackSeconds
        )
        self.maskReleaseCoeff = TransientSplit.onePoleCoeff(
            rate: rate,
            timeSeconds: TransientSplit.maskReleaseSeconds
        )
    }

    /// Resets all envelope and mask states to zero.
    public func reset() {
        fastEnv = 0.0
        slowEnv = 0.0
        maskState = 0.0
    }

    /// Processes `count` stereo samples with zero latency into complementary
    /// attack and sustain buffers.
    public func process(
        _ left: UnsafePointer<Float>,
        _ right: UnsafePointer<Float>,
        attackL: UnsafeMutablePointer<Float>,
        attackR: UnsafeMutablePointer<Float>,
        sustainL: UnsafeMutablePointer<Float>,
        sustainR: UnsafeMutablePointer<Float>,
        count: Int
    ) {
        guard count > 0 else {
            return
        }

        let fastAttack = fastAttackCoeff
        let fastRelease = fastReleaseCoeff
        let slowAttack = slowAttackCoeff
        let slowRelease = slowReleaseCoeff
        let maskAttack = maskAttackCoeff
        let maskRelease = maskReleaseCoeff

        let detectorFloor = TransientSplit.detectorFloor
        let envFloor = TransientSplit.envelopeDenormalFloor
        let maskFloor = TransientSplit.maskDenormalFloor
        let contrastLow = TransientSplit.contrastLow
        let invSpan = TransientSplit.invContrastSpan

        var fast = fastEnv
        var slow = slowEnv
        var maskSmooth = maskState

        for i in 0..<count {
            let l = left[i]
            let r = right[i]

            // Stereo-linked absolute maximum; ignore non-finite values in detector state.
            let absL = l.isFinite ? Double(abs(l)) : 0.0
            let absR = r.isFinite ? Double(abs(r)) : 0.0
            let peak = absL >= absR ? absL : absR

            // Fast peak-tracking envelope.
            let fastCoeff = peak > fast ? fastAttack : fastRelease
            fast += fastCoeff * (peak - fast)
            if fast < envFloor {
                fast = 0.0
            }

            // Slow envelope tracks fast envelope so steady periodic signals converge cleanly.
            let slowCoeff = fast > slow ? slowAttack : slowRelease
            slow += slowCoeff * (fast - slow)
            if slow < envFloor {
                slow = 0.0
            }

            // Map positive relative excess to a C1-smooth bounded 0...1 target mask.
            let diff = fast - slow
            let targetMask: Double
            if diff > 0.0 {
                let contrast = diff / (fast + detectorFloor)
                let scaled = (contrast - contrastLow) * invSpan
                if scaled <= 0.0 {
                    targetMask = 0.0
                } else if scaled >= 1.0 {
                    targetMask = 1.0
                } else {
                    targetMask = scaled * scaled * (3.0 - 2.0 * scaled)
                }
            } else {
                targetMask = 0.0
            }

            // Smooth bounded onset mask, identical for left and right channels.
            let maskCoeff = targetMask > maskSmooth ? maskAttack : maskRelease
            maskSmooth += maskCoeff * (targetMask - maskSmooth)
            if maskSmooth < maskFloor {
                maskSmooth = 0.0
            } else if maskSmooth > 1.0 {
                maskSmooth = 1.0
            }

            let mask = Float(maskSmooth)
            let attL = l * mask
            let attR = r * mask
            let susL = l - attL
            let susR = r - attR

            attackL[i] = attL
            attackR[i] = attR
            sustainL[i] = susL
            sustainR[i] = susR
        }

        fastEnv = fast
        slowEnv = slow
        maskState = maskSmooth
    }

    private static func onePoleCoeff(rate: Double, timeSeconds: Double) -> Double {
        let samples = rate * timeSeconds
        if samples <= 0.0 {
            return 1.0
        }
        let coeff = -expm1(-1.0 / samples)
        return min(max(coeff, 0.0), 1.0)
    }
}
