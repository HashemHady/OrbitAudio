import Foundation

/// Slow level-tracking auto-threshold for dynamic EQ bands.
///
/// Tracks a slow asymmetric EMA baseline in dB (2 s upward, 5 s downward) initialized
/// from the first finite level above `-80 dB`. Levels at or below `-80 dB` or non-finite
/// values are ignored so the baseline holds across silence and invalid inputs.
/// EMA coefficients are precomputed at initialization with a finite fallback; `update`
/// performs only scalar arithmetic with no allocations, locks, or transcendental functions.
public struct AutoThreshold: Equatable, Sendable {
    public static let defaultThresholdDB: Double = -24.0
    public static let silenceFloorDB: Double = -80.0
    public static let minThresholdDB: Double = -60.0
    public static let maxThresholdDB: Double = 0.0
    public static let upwardSeconds: Double = 2.0
    public static let downwardSeconds: Double = 5.0

    private static let fallbackRate: Double = 48_000.0
    private static let fallbackTickFrames: Int = 16

    private let upAlpha: Double
    private let downAlpha: Double
    private var baselineDB: Double = 0.0
    private var hasBaseline: Bool = false

    public init(rate: Double, tickFrames: Int) {
        let coeffs = Self.computeCoefficients(rate: rate, tickFrames: tickFrames)
        self.upAlpha = coeffs.up
        self.downAlpha = coeffs.down
    }

    private static func computeCoefficients(rate: Double, tickFrames: Int) -> (up: Double, down: Double) {
        let fallbackDT = Double(fallbackTickFrames) / fallbackRate
        let fallbackUp = -expm1(-fallbackDT / upwardSeconds)
        let fallbackDown = -expm1(-fallbackDT / downwardSeconds)

        guard rate.isFinite, rate > 0.0, tickFrames > 0 else {
            return (fallbackUp, fallbackDown)
        }
        let dt = Double(tickFrames) / rate
        guard dt.isFinite, dt > 0.0 else {
            return (fallbackUp, fallbackDown)
        }
        let upRatio = dt / upwardSeconds
        let downRatio = dt / downwardSeconds
        guard upRatio.isFinite, upRatio > 0.0, downRatio.isFinite, downRatio > 0.0 else {
            return (fallbackUp, fallbackDown)
        }
        let up = -expm1(-upRatio)
        let down = -expm1(-downRatio)
        guard up.isFinite, up > 0.0, down.isFinite, down > 0.0, (1.0 - up) < 1.0, (1.0 - down) < 1.0 else {
            return (fallbackUp, fallbackDown)
        }
        return (up > 1.0 ? 1.0 : up, down > 1.0 ? 1.0 : down)
    }

    /// Advances the slow baseline by one tick and returns the clamped threshold in dB.
    ///
    /// - Parameters:
    ///   - levelDB: Current detector level in dB. Non-finite values and levels `<= -80 dB`
    ///     are ignored (baseline holds).
    ///   - offsetDB: Offset added to the baseline in dB. Non-finite offsets are treated as `0`.
    /// - Returns: `baseline + offset` clamped to `-60...0 dB`, or `-24 dB` before any finite
    ///   non-silent signal has been observed.
    @inline(__always)
    public mutating func update(levelDB: Double, offsetDB: Double) -> Double {
        if levelDB.isFinite && levelDB > Self.silenceFloorDB {
            if !hasBaseline {
                baselineDB = levelDB
                hasBaseline = true
            } else {
                let alpha = levelDB > baselineDB ? upAlpha : downAlpha
                let delta = levelDB - baselineDB
                let next: Double
                if delta.isFinite {
                    next = baselineDB + delta * alpha
                } else {
                    next = baselineDB * (1.0 - alpha) + levelDB * alpha
                }
                if next.isFinite {
                    baselineDB = next
                }
            }
        }

        guard hasBaseline else {
            return Self.defaultThresholdDB
        }

        let safeOffset = offsetDB.isFinite ? offsetDB : 0.0
        let raw = baselineDB + safeOffset
        if raw.isNaN {
            return Self.defaultThresholdDB
        }
        if raw <= Self.minThresholdDB {
            return Self.minThresholdDB
        }
        if raw >= Self.maxThresholdDB {
            return Self.maxThresholdDB
        }
        return raw
    }
}