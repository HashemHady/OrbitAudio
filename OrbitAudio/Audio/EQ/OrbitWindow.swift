import Foundation

public enum OrbitWindow: String, Codable, CaseIterable {
    case hann
    case blackman
    case kaiser

    public func weights(count: Int, beta: Double = 8) -> [Double] {
        guard (1...131_073).contains(count) else {
            return []
        }
        if count == 1 {
            return [1.0]
        }

        var result = [Double](repeating: 0.0, count: count)
        let last = count - 1
        let denominator = Double(last)
        let half = (count + 1) / 2

        switch self {
        case .hann:
            for n in 0..<half {
                let x = 2.0 * Double.pi * (Double(n) / denominator)
                let w = 0.5 - 0.5 * cos(x)
                result[n] = w
                result[last - n] = w
            }

        case .blackman:
            for n in 0..<half {
                let x = 2.0 * Double.pi * (Double(n) / denominator)
                let w = max(0.0, (0.42 + 0.08 * cos(2.0 * x)) - 0.5 * cos(x))
                result[n] = w
                result[last - n] = w
            }

        case .kaiser:
            let clampedBeta = beta.isFinite ? min(max(beta, 0.0), 16.0) : 8.0
            let norm = OrbitWindow.besselI0(clampedBeta)
            for n in 0..<half {
                let t = 2.0 * (Double(n) / denominator) - 1.0
                let radicand = max(0.0, 1.0 - t * t)
                let w = OrbitWindow.besselI0(clampedBeta * sqrt(radicand)) / norm
                result[n] = w
                result[last - n] = w
            }
        }

        return result
    }

    private static func besselI0(_ x: Double) -> Double {
        let halfX = 0.5 * x
        let halfXSquared = halfX * halfX
        var sum = 1.0
        var term = 1.0
        for k in 1...64 {
            let kd = Double(k)
            term *= halfXSquared / (kd * kd)
            sum += term
            if term <= sum * 1e-17 {
                break
            }
        }
        return sum
    }
}