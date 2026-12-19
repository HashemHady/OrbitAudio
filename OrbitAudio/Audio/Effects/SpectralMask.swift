import Foundation

/// Standalone stereo spectral mask operating on FFT bin magnitudes in dBFS
/// and producing linear amplitude multipliers for bins `0...(size / 2)` inclusive.
public final class SpectralMask {
    public struct Settings: Equatable, Codable {
        public var enabled: Bool
        public var lowHz: Double
        public var highHz: Double
        public var thresholdDB: Double
        public var ratio: Double
        public var rangeDB: Double
        public var boost: Bool
        public var link: Double
        public var attackMS: Double
        public var releaseMS: Double

        public init(
            enabled: Bool = false,
            lowHz: Double = 100.0,
            highHz: Double = 16000.0,
            thresholdDB: Double = -24.0,
            ratio: Double = 2.0,
            rangeDB: Double = 6.0,
            boost: Bool = false,
            link: Double = 1.0,
            attackMS: Double = 10.0,
            releaseMS: Double = 100.0
        ) {
            self.enabled = enabled
            self.lowHz = lowHz
            self.highHz = highHz
            self.thresholdDB = thresholdDB
            self.ratio = ratio
            self.rangeDB = rangeDB
            self.boost = boost
            self.link = link
            self.attackMS = attackMS
            self.releaseMS = releaseMS
        }
    }

    public let size: Int
    public let rate: Double
    public let hop: Int
    public let binCount: Int

    private let dtMS: Double
    private let sizeDouble: Double
    private let stateL: UnsafeMutablePointer<Double>
    private let stateR: UnsafeMutablePointer<Double>

    private static let dbToNeper: Double = log(10.0) / 20.0

    public init?(size: Int, rate: Double, hop: Int) {
        guard size >= 2, (size & 1) == 0 else { return nil }
        guard rate.isFinite, rate > 0.0 else { return nil }
        guard hop > 0 else { return nil }

        let framePeriodMS = (Double(hop) / rate) * 1000.0
        guard framePeriodMS.isFinite, framePeriodMS > 0.0 else { return nil }

        let bins = (size / 2) + 1
        self.size = size
        self.rate = rate
        self.hop = hop
        self.binCount = bins
        self.dtMS = framePeriodMS
        self.sizeDouble = Double(size)

        let leftBuffer = UnsafeMutablePointer<Double>.allocate(capacity: bins)
        leftBuffer.initialize(repeating: 0.0, count: bins)
        let rightBuffer = UnsafeMutablePointer<Double>.allocate(capacity: bins)
        rightBuffer.initialize(repeating: 0.0, count: bins)

        self.stateL = leftBuffer
        self.stateR = rightBuffer
    }

    deinit {
        stateL.deinitialize(count: binCount)
        stateL.deallocate()
        stateR.deinitialize(count: binCount)
        stateR.deallocate()
    }

    public func reset() {
        for k in 0..<binCount {
            stateL[k] = 0.0
            stateR[k] = 0.0
        }
    }

    public func apply(
        leftDB: UnsafePointer<Float>,
        rightDB: UnsafePointer<Float>,
        gainL: UnsafeMutablePointer<Float>,
        gainR: UnsafeMutablePointer<Float>,
        settings: Settings
    ) {
        if !settings.enabled
            || settings.lowHz.isNaN
            || settings.highHz.isNaN
            || settings.lowHz > settings.highHz
            || settings.thresholdDB.isNaN
        {
            for k in 0..<binCount {
                stateL[k] = 0.0
                stateR[k] = 0.0
                gainL[k] = 1.0
                gainR[k] = 1.0
            }
            return
        }

        // Per-frame clamped parameters and smoothing coefficients.
        let ratio = Self.clamp(settings.ratio, min: 1.0, max: 20.0, fallback: 1.0)
        let rangeDB = Self.clamp(settings.rangeDB, min: 0.0, max: 24.0, fallback: 0.0)
        let link = Self.clamp(settings.link, min: 0.0, max: 1.0, fallback: 1.0)
        let attackMS = Self.clamp(settings.attackMS, min: 0.1, max: 5000.0, fallback: 10.0)
        let releaseMS = Self.clamp(settings.releaseMS, min: 0.1, max: 5000.0, fallback: 100.0)

        let attackCoeff = exp(-dtMS / attackMS)
        let releaseCoeff = exp(-dtMS / releaseMS)
        let slope = 1.0 - (1.0 / ratio)
        let sign: Double = settings.boost ? 1.0 : -1.0
        let thresholdDB = settings.thresholdDB
        let lowHz = settings.lowHz
        let highHz = settings.highHz
        let oneMinusLink = 1.0 - link

        // DC and Nyquist bins are always unity with cleared state.
        let nyquist = binCount - 1
        stateL[0] = 0.0
        stateR[0] = 0.0
        gainL[0] = 1.0
        gainR[0] = 1.0

        stateL[nyquist] = 0.0
        stateR[nyquist] = 0.0
        gainL[nyquist] = 1.0
        gainR[nyquist] = 1.0

        if nyquist <= 1 {
            return
        }

        for k in 1..<nyquist {
            let freq = (Double(k) * rate) / sizeDouble
            if freq < lowHz || freq > highHz {
                stateL[k] = 0.0
                stateR[k] = 0.0
                gainL[k] = 1.0
                gainR[k] = 1.0
                continue
            }

            // Read both channels before writing outputs to remain safe under in-place aliasing.
            let rawL = leftDB[k]
            let rawR = rightDB[k]
            let lFinite = rawL.isFinite
            let rFinite = rawR.isFinite

            if !lFinite || !rFinite {
                if link > 0.0 || (!lFinite && !rFinite) {
                    stateL[k] = 0.0
                    stateR[k] = 0.0
                    gainL[k] = 1.0
                    gainR[k] = 1.0
                    continue
                }

                if lFinite {
                    let desiredL = Self.desiredGainDB(
                        level: Double(rawL),
                        thresholdDB: thresholdDB,
                        slope: slope,
                        rangeDB: rangeDB,
                        sign: sign
                    )
                    let smoothedL = Self.smooth(
                        previous: stateL[k],
                        desired: desiredL,
                        attackCoeff: attackCoeff,
                        releaseCoeff: releaseCoeff
                    )
                    stateL[k] = smoothedL
                    stateR[k] = 0.0
                    gainL[k] = Self.dbToLinear(smoothedL)
                    gainR[k] = 1.0
                } else {
                    let desiredR = Self.desiredGainDB(
                        level: Double(rawR),
                        thresholdDB: thresholdDB,
                        slope: slope,
                        rangeDB: rangeDB,
                        sign: sign
                    )
                    let smoothedR = Self.smooth(
                        previous: stateR[k],
                        desired: desiredR,
                        attackCoeff: attackCoeff,
                        releaseCoeff: releaseCoeff
                    )
                    stateL[k] = 0.0
                    stateR[k] = smoothedR
                    gainL[k] = 1.0
                    gainR[k] = Self.dbToLinear(smoothedR)
                }
                continue
            }

            let lDB = Double(rawL)
            let rDB = Double(rawR)
            let linkedDB = max(lDB, rDB)
            let levelL = oneMinusLink * lDB + link * linkedDB
            let levelR = oneMinusLink * rDB + link * linkedDB

            let desiredL = Self.desiredGainDB(
                level: levelL,
                thresholdDB: thresholdDB,
                slope: slope,
                rangeDB: rangeDB,
                sign: sign
            )
            let desiredR = Self.desiredGainDB(
                level: levelR,
                thresholdDB: thresholdDB,
                slope: slope,
                rangeDB: rangeDB,
                sign: sign
            )

            let smoothedL = Self.smooth(
                previous: stateL[k],
                desired: desiredL,
                attackCoeff: attackCoeff,
                releaseCoeff: releaseCoeff
            )
            let smoothedR = Self.smooth(
                previous: stateR[k],
                desired: desiredR,
                attackCoeff: attackCoeff,
                releaseCoeff: releaseCoeff
            )

            stateL[k] = smoothedL
            stateR[k] = smoothedR
            gainL[k] = Self.dbToLinear(smoothedL)
            gainR[k] = Self.dbToLinear(smoothedR)
        }
    }

    @inline(__always)
    private static func clamp(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        if value.isNaN {
            return fallback
        }
        return Swift.min(hi, Swift.max(lo, value))
    }

    @inline(__always)
    private static func desiredGainDB(
        level: Double,
        thresholdDB: Double,
        slope: Double,
        rangeDB: Double,
        sign: Double
    ) -> Double {
        let over = level - thresholdDB
        if over <= 0.0 || slope <= 0.0 || rangeDB <= 0.0 {
            return 0.0
        }
        let magnitude = Swift.min(rangeDB, over * slope)
        return sign * magnitude
    }

    @inline(__always)
    private static func smooth(
        previous: Double,
        desired: Double,
        attackCoeff: Double,
        releaseCoeff: Double
    ) -> Double {
        let coeff = abs(desired) > abs(previous) ? attackCoeff : releaseCoeff
        var next = desired + coeff * (previous - desired)
        if desired == 0.0 && abs(next) < 1e-12 {
            next = 0.0
        }
        return next
    }

    @inline(__always)
    private static func dbToLinear(_ db: Double) -> Float {
        if db == 0.0 {
            return 1.0
        }
        return Float(exp(db * dbToNeper))
    }
}
