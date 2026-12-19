import Foundation

/// Off-audio-thread stereo phase correlation and vectorscope (goniometer) analyzer.
///
/// All measurement routines operate on copied sample arrays and are intended to
/// be called off the real-time audio rendering thread.
public enum StereoMeter: Sendable {
    /// Snapshot of stereo phase correlation, silence detection, and vectorscope coordinates.
    public struct Snapshot: Equatable, Sendable {
        /// Normalized dot product in `[-1.0, 1.0]`, or `nil` when the stereo signal
        /// is silent or either individual channel is silent.
        public let correlation: Double?

        /// `true` when the matching prefix is empty or the stereo RMS is below `-90 dBFS`.
        public let silent: Bool

        /// Uniformly sampled vectorscope coordinates where `x = (L - R) / 2` and
        /// `y = (L + R) / 2`, limited to `maxPoints` clamped to `0...1024`.
        public let points: [CGPoint]

        public init(correlation: Double?, silent: Bool, points: [CGPoint]) {
            self.correlation = correlation
            self.silent = silent
            self.points = points
        }
    }

    private static let maxAllowedPoints: Int = 1024
    /// Linear RMS threshold for `-90 dBFS`: `10^(-90 / 20) = sqrt(10^-9)`.
    private static let silenceRMSThreshold: Double = (1e-9).squareRoot()

    /// Measures stereo correlation and uniformly sampled vectorscope points over
    /// the matching prefix of `left` and `right`.
    ///
    /// - Important: Call off the real-time audio thread.
    /// - Parameters:
    ///   - left: Left channel PCM samples. Non-finite samples are treated as `0`.
    ///   - right: Right channel PCM samples. Non-finite samples are treated as `0`.
    ///   - maxPoints: Maximum number of scope points to emit; clamped to `0...1024`. Defaults to `256`.
    /// - Returns: A ``Snapshot`` containing correlation, silence state, and scope points.
    public static func measure(
        left: [Float],
        right: [Float],
        maxPoints: Int = 256
    ) -> Snapshot {
        let count = min(left.count, right.count)
        guard count > 0 else {
            return Snapshot(correlation: nil, silent: true, points: [])
        }

        var sumL2: Double = 0.0
        var sumR2: Double = 0.0
        var dot: Double = 0.0

        for index in 0..<count {
            let l = sanitized(left[index])
            let r = sanitized(right[index])
            sumL2 += l * l
            sumR2 += r * r
            dot += l * r
        }

        let invCount = 1.0 / Double(count)
        let meanSquareL = sumL2 * invCount
        let meanSquareR = sumR2 * invCount
        let stereoRMS = (0.5 * (meanSquareL + meanSquareR)).squareRoot()

        let isSilent = stereoRMS < silenceRMSThreshold
        let correlation: Double?

        if isSilent {
            correlation = nil
        } else {
            let rmsL = meanSquareL.squareRoot()
            let rmsR = meanSquareR.squareRoot()
            if rmsL < silenceRMSThreshold || rmsR < silenceRMSThreshold {
                correlation = nil
            } else {
                let denominator = sumL2.squareRoot() * sumR2.squareRoot()
                if denominator > 0.0 && denominator.isFinite {
                    let raw = dot / denominator
                    correlation = raw.isFinite ? min(1.0, max(-1.0, raw)) : nil
                } else {
                    correlation = nil
                }
            }
        }

        let clampedMaxPoints = min(max(maxPoints, 0), maxAllowedPoints)
        let points = sampleScopePoints(
            left: left,
            right: right,
            count: count,
            limit: clampedMaxPoints
        )

        return Snapshot(
            correlation: correlation,
            silent: isSilent,
            points: points
        )
    }

    @inline(__always)
    private static func sanitized(_ sample: Float) -> Double {
        sample.isFinite ? Double(sample) : 0.0
    }

    private static func sampleScopePoints(
        left: [Float],
        right: [Float],
        count: Int,
        limit: Int
    ) -> [CGPoint] {
        guard count > 0, limit > 0 else {
            return []
        }

        var points: [CGPoint] = []
        if count <= limit {
            points.reserveCapacity(count)
            for index in 0..<count {
                let l = sanitized(left[index])
                let r = sanitized(right[index])
                let x = (l - r) * 0.5
                let y = (l + r) * 0.5
                points.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
            }
            return points
        }

        points.reserveCapacity(limit)
        for sampleIndex in 0..<limit {
            let sourceIndex = (sampleIndex * count) / limit
            let l = sanitized(left[sourceIndex])
            let r = sanitized(right[sourceIndex])
            let x = (l - r) * 0.5
            let y = (l + r) * 0.5
            points.append(CGPoint(x: CGFloat(x), y: CGFloat(y)))
        }
        return points
    }
}
