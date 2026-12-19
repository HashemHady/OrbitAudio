#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Real-time spectral resonance suppression mask operating on an `N/2 + 1` bin dBFS spectrum.
///
/// Computes local spectral excess over a neighboring smoothed spectrum (excluding the center bin)
/// in `O(N)` time using preallocated prefix sums. The render path performs no allocations, locks,
/// logging, or array growth.
public final class ResonanceMask {
    public struct Settings: Equatable, Sendable, Codable {
        public var lowHz: Double
        public var highHz: Double
        public var depthDB: Double
        public var sharpness: Double
        public var selectivityDB: Double
        public var protectLowHz: Double
        public var protectHighHz: Double

        public init(
            lowHz: Double = 100,
            highHz: Double = 16000,
            depthDB: Double = 0,
            sharpness: Double = 0.5,
            selectivityDB: Double = 6,
            protectLowHz: Double = 0,
            protectHighHz: Double = 0
        ) {
            self.lowHz = lowHz
            self.highHz = highHz
            self.depthDB = depthDB
            self.sharpness = sharpness
            self.selectivityDB = selectivityDB
            self.protectLowHz = protectLowHz
            self.protectHighHz = protectHighHz
        }
    }

    public let size: Int
    public let rate: Double
    public let binCount: Int

    private let binHz: Double
    private let prefixBuffer: UnsafeMutablePointer<Double>

    private static let maxFFTSize: Int = 1 << 24
    private static let minDepthDB: Double = 0.0
    private static let maxDepthDB: Double = 24.0
    private static let minSelectivityDB: Double = 0.0
    private static let maxSelectivityDB: Double = 30.0
    private static let silenceFloorDB: Double = -120.0

    // Neighborhood half-width parameters: sharpness 0 -> wider, sharpness 1 -> narrower.
    private static let wideFraction: Double = 0.30
    private static let narrowFraction: Double = 0.04
    private static let wideMinRadius: Double = 8.0
    private static let narrowMinRadius: Double = 2.0

    public init?(size: Int, rate: Double) {
        guard size >= 2, (size & 1) == 0, size <= Self.maxFFTSize else {
            return nil
        }
        guard rate.isFinite, rate > 0.0 else {
            return nil
        }

        self.size = size
        self.rate = rate
        self.binCount = (size >> 1) + 1
        self.binHz = rate / Double(size)

        let prefixCount = self.binCount + 1
        let buffer = UnsafeMutablePointer<Double>.allocate(capacity: prefixCount)
        buffer.initialize(repeating: 0.0, count: prefixCount)
        self.prefixBuffer = buffer
    }

    deinit {
        prefixBuffer.deinitialize(count: binCount + 1)
        prefixBuffer.deallocate()
    }

    /// Computes linear per-bin suppression gains for `N/2 + 1` spectrum bins in `O(N)` time.
    ///
    /// Safe for real-time audio threads: performs zero heap allocations, locks, logging, or resizing.
    public func apply(
        levelDB: UnsafePointer<Float>,
        gain: UnsafeMutablePointer<Float>,
        settings: Settings
    ) {
        let count = binCount
        let depth = Self.clampFinite(
            settings.depthDB,
            min: Self.minDepthDB,
            max: Self.maxDepthDB,
            fallback: 0.0
        )

        let lowHz = settings.lowHz
        let highHz = settings.highHz
        let regionValid = lowHz.isFinite && highHz.isFinite && lowHz <= highHz

        if depth <= 0.0 || !regionValid || count <= 3 {
            for k in 0..<count {
                gain[k] = 1.0
            }
            return
        }

        let selectivity = Self.clampFinite(
            settings.selectivityDB,
            min: Self.minSelectivityDB,
            max: Self.maxSelectivityDB,
            fallback: 6.0
        )
        let sharpness = Self.clampFinite(
            settings.sharpness,
            min: 0.0,
            max: 1.0,
            fallback: 0.5
        )

        let protectLowHz = settings.protectLowHz
        let protectHighHz = settings.protectHighHz
        let protectEnabled =
            protectLowHz.isFinite
            && protectHighHz.isFinite
            && protectLowHz > 0.0
            && protectHighHz > 0.0
            && protectLowHz <= protectHighHz

        // Pass 1: Build prefix sums of sanitized dBFS values in Double precision.
        let floorDB = Self.silenceFloorDB
        prefixBuffer[0] = 0.0
        var runningSum = 0.0
        for k in 0..<count {
            let raw = levelDB[k]
            let sanitized: Double
            if raw.isFinite {
                let d = Double(raw)
                sanitized = d > floorDB ? d : floorDB
            } else {
                sanitized = floorDB
            }
            runningSum += sanitized
            prefixBuffer[k + 1] = runningSum
        }

        // Sharpness 0...1 narrows neighborhood geometrically in both fractional bandwidth and bin floor.
        let frac = Self.wideFraction * pow(Self.narrowFraction / Self.wideFraction, sharpness)
        let minRadius = Int((Self.wideMinRadius * pow(Self.narrowMinRadius / Self.wideMinRadius, sharpness)).rounded())

        let lastInterior = count - 2
        let stepHz = binHz

        // DC and Nyquist always pass through at exact unity gain.
        gain[0] = 1.0
        gain[count - 1] = 1.0

        // Pass 2: Evaluate local spectral excess over neighboring interior bins excluding center.
        for k in 1...lastInterior {
            let freq = Double(k) * stepHz
            if freq < lowHz || freq > highHz {
                gain[k] = 1.0
                continue
            }

            if protectEnabled && freq >= protectLowHz && freq <= protectHighHz {
                gain[k] = 1.0
                continue
            }

            let raw = levelDB[k]
            if !raw.isFinite {
                gain[k] = 1.0
                continue
            }

            let centerDB = Double(raw)
            if centerDB <= floorDB {
                gain[k] = 1.0
                continue
            }

            let scaledRadius = Int((Double(k) * frac).rounded())
            var radius = scaledRadius > minRadius ? scaledRadius : minRadius
            if radius > lastInterior {
                radius = lastInterior
            }

            let lo = k - radius > 1 ? k - radius : 1
            let hi = k + radius < lastInterior ? k + radius : lastInterior
            let neighborCount = hi - lo

            if neighborCount <= 0 {
                gain[k] = 1.0
                continue
            }

            let neighborSum = (prefixBuffer[hi + 1] - prefixBuffer[lo]) - centerDB
            let neighborMean = neighborSum / Double(neighborCount)
            let excess = centerDB - neighborMean
            let over = excess - selectivity

            if over <= 0.0 {
                gain[k] = 1.0
            } else {
                let reductionDB = over < depth ? over : depth
                gain[k] = Float(pow(10.0, -reductionDB / 20.0))
            }
        }
    }

    @inline(__always)
    private static func clampFinite(
        _ value: Double,
        min minVal: Double,
        max maxVal: Double,
        fallback: Double
    ) -> Double {
        if value.isNaN {
            return fallback
        }
        if value < minVal {
            return minVal
        }
        if value > maxVal {
            return maxVal
        }
        return value
    }
}
