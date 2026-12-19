import Foundation

/// Real-time adaptive attack/release smoothing coefficient generator for dynamics processing.
///
/// ## Formulas
///
/// ### 1. Precomputed Exponential Smoothing Coefficients
/// For sample rate `rate` (Hz), control tick size `tickFrames` (samples), and time constant
/// `ms` (milliseconds), each first-order one-pole smoothing coefficient is precomputed in `init`:
///
/// ```
/// a(ms) = 1 - exp(-tickFrames / (rate * ms * 0.001))
/// ```
///
/// Six coefficients are precomputed once (no `exp` or `log` calls during ticks):
/// - `manualAttackCoefficient`:  `a(attackMS)`
/// - `manualReleaseCoefficient`: `a(releaseMS)`
/// - `fastAttackCoefficient`:    `a(0.33 * attackMS)`
/// - `fastReleaseCoefficient`:   `a(0.5  * releaseMS)`
/// - `slowReleaseCoefficient`:   `a(1.5  * releaseMS)`
/// - `demandEMACoefficient`:     `a(100.0)` (100 ms EMA of absolute gain demand)
///
/// ### 2. Manual Mode (`adaptive == false`)
/// Selects exact manual timing based on gain demand magnitude:
/// - Attack (`abs(targetDB) > abs(currentDB)`): returns `manualAttackCoefficient`
/// - Release (otherwise): returns `manualReleaseCoefficient`
///
/// ### 3. 100 ms EMA of Absolute Demand
/// On every finite tick, absolute demand is clamped to `[0, maxTrackedDemandDB]` (120 dB) to
/// prevent floating-point overflow under extreme finite inputs, and tracked via a 100 ms EMA:
///
/// ```
/// demand = min(abs(targetDB), maxTrackedDemandDB)
/// previousEMA = demandEMADB
/// demandEMADB = previousEMA + demandEMACoefficient * (demand - previousEMA)
/// ```
///
/// Reading `previousEMA` before applying the current tick ensures the leading tick of a sudden
/// transient observes the full surge above the prior baseline regardless of `tickFrames`.
///
/// ### 4. Adaptive Attack (`adaptive == true`, `abs(targetDB) > abs(currentDB)`)
/// Sudden demand above the 100 ms EMA baseline smoothly accelerates attack toward
/// `fastAttackCoefficient` using a smooth, allocation-free rational knee curve:
///
/// ```
/// surge       = max(0, demand - previousEMA)
/// attackBlend = surge / (surge + attackKneeDB)          // in [0, 1), attackKneeDB = 6 dB
/// a_attack    = manualAttack + attackBlend * (fastAttack - manualAttack)
/// ```
///
/// - When demand is settled near `previousEMA`, `surge -> 0` and `a_attack -> manualAttack`.
/// - On a sudden gain demand spike, `surge` is large and `a_attack` blends smoothly toward
///   `fastAttack`.
///
/// ### 5. Adaptive Release (`adaptive == true`, `abs(targetDB) <= abs(currentDB)`)
/// Sustained load from the 100 ms EMA maps smoothly through a normalized factor `s` in `[0, 1)`
/// and a quadratic Bezier convex combination across `(fastRelease, manualRelease, slowRelease)`:
///
/// ```
/// s         = previousEMA / (previousEMA + releaseKneeDB)   // in [0, 1), releaseKneeDB = 3 dB
/// u         = 1 - s
/// a_release = u*u * fastRelease + 2*u*s * manualRelease + s*s * slowRelease
/// ```
///
/// - After a brief peak (`previousEMA << releaseKneeDB`, `s -> 0`), `a_release` blends toward
///   `fastRelease` for quick recovery without pumping.
/// - After sustained high gain reduction (`previousEMA >> releaseKneeDB`, `s -> 1`), `a_release`
///   blends toward `slowRelease` to hold gain steady smoothly.
/// - Because the Bezier weights are non-negative and sum to 1, `a_release` is monotonically
///   decreasing in `previousEMA` and guaranteed to lie in `[slowRelease, fastRelease] ⊆ [0, 1]`.
///
/// ## Real-Time Safety
/// `coefficient(targetDB:currentDB:adaptive:)` performs only scalar floating-point arithmetic:
/// no locks, no arrays, no logarithms/transcendentals, and no heap allocations.
internal struct AdaptiveTiming {
    internal static let defaultRate: Double = 48_000.0
    internal static let defaultTickFrames: Int = 64
    internal static let defaultAttackMS: Double = 10.0
    internal static let defaultReleaseMS: Double = 100.0

    internal static let fastAttackScale: Double = 0.33
    internal static let fastReleaseScale: Double = 0.5
    internal static let slowReleaseScale: Double = 1.5
    internal static let demandEMAMS: Double = 100.0

    internal static let attackKneeDB: Double = 6.0
    internal static let releaseKneeDB: Double = 3.0
    internal static let maxTrackedDemandDB: Double = 120.0

    internal let manualAttackCoefficient: Double
    internal let manualReleaseCoefficient: Double
    internal let fastAttackCoefficient: Double
    internal let fastReleaseCoefficient: Double
    internal let slowReleaseCoefficient: Double
    internal let demandEMACoefficient: Double

    internal private(set) var demandEMADB: Double

    internal init(rate: Double, tickFrames: Int, attackMS: Double, releaseMS: Double) {
        let safeRate = (rate.isFinite && rate > 0.0) ? rate : Self.defaultRate
        let safeTickFrames = tickFrames > 0 ? tickFrames : Self.defaultTickFrames
        let safeAttackMS = (attackMS.isFinite && attackMS > 0.0) ? attackMS : Self.defaultAttackMS
        let safeReleaseMS = (releaseMS.isFinite && releaseMS > 0.0) ? releaseMS : Self.defaultReleaseMS

        self.manualAttackCoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: safeAttackMS,
            scale: 1.0
        )
        self.manualReleaseCoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: safeReleaseMS,
            scale: 1.0
        )
        self.fastAttackCoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: safeAttackMS,
            scale: Self.fastAttackScale
        )
        self.fastReleaseCoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: safeReleaseMS,
            scale: Self.fastReleaseScale
        )
        self.slowReleaseCoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: safeReleaseMS,
            scale: Self.slowReleaseScale
        )
        self.demandEMACoefficient = Self.smoothingCoefficient(
            rate: safeRate,
            tickFrames: safeTickFrames,
            ms: Self.demandEMAMS,
            scale: 1.0
        )
        self.demandEMADB = 0.0
    }

    mutating func inheritDemand(_ prior: AdaptiveTiming?) { demandEMADB = prior?.demandEMADB ?? 0 }

    internal mutating func reset() {
        demandEMADB = 0.0
    }

    internal mutating func coefficient(
        targetDB: Double,
        currentDB: Double,
        adaptive: Bool
    ) -> Double {
        guard targetDB.isFinite, currentDB.isFinite else {
            return Self.clampUnit(manualReleaseCoefficient)
        }

        let absTarget = abs(targetDB)
        let absCurrent = abs(currentDB)
        let isAttack = absTarget > absCurrent

        let trackedDemand = Self.clampDemand(absTarget)
        let previousEMA = Self.clampDemand(demandEMADB)
        demandEMADB = Self.clampDemand(
            previousEMA + demandEMACoefficient * (trackedDemand - previousEMA)
        )

        if !adaptive {
            return Self.clampUnit(isAttack ? manualAttackCoefficient : manualReleaseCoefficient)
        }

        if isAttack {
            let surge = trackedDemand > previousEMA ? (trackedDemand - previousEMA) : 0.0
            let attackBlend = surge / (surge + Self.attackKneeDB)
            let blended = manualAttackCoefficient
                + attackBlend * (fastAttackCoefficient - manualAttackCoefficient)
            return Self.clampUnit(blended)
        } else {
            let sustained = previousEMA / (previousEMA + Self.releaseKneeDB)
            let inverse = 1.0 - sustained
            let blended = (inverse * inverse) * fastReleaseCoefficient
                + (2.0 * inverse * sustained) * manualReleaseCoefficient
                + (sustained * sustained) * slowReleaseCoefficient
            return Self.clampUnit(blended)
        }
    }

    private static func smoothingCoefficient(
        rate: Double,
        tickFrames: Int,
        ms: Double,
        scale: Double
    ) -> Double {
        guard rate.isFinite, rate > 0.0,
              tickFrames > 0,
              ms.isFinite, ms > 0.0,
              scale.isFinite, scale > 0.0
        else {
            return 0.0
        }

        let scaledMS = ms * scale
        if !scaledMS.isFinite {
            return 0.0
        }
        if scaledMS <= 0.0 {
            return 1.0
        }

        let timeConstantSamples = rate * scaledMS * 0.001
        if !timeConstantSamples.isFinite {
            return 0.0
        }
        if timeConstantSamples <= 0.0 {
            return 1.0
        }

        let exponent = -Double(tickFrames) / timeConstantSamples
        return clampUnit(1.0 - exp(exponent))
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        if value < 0.0 { return 0.0 }
        if value > 1.0 { return 1.0 }
        return value
    }

    private static func clampDemand(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        if value < 0.0 { return 0.0 }
        if value > maxTrackedDemandDB { return maxTrackedDemandDB }
        return value
    }
}