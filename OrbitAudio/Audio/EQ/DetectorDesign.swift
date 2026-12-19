import Foundation

/// Custom bandpass sidechain detector design (T17).
enum DetectorDesign {
    static let frequencyRange: ClosedRange<Double> = 10.0...20_000.0
    static let qRange: ClosedRange<Double> = 0.3...20.0
    static let maxNyquistRatio: Double = 0.49

    static func custom(hz: Double, q: Double, rate: Double) -> EQCoefficients? {
        guard EQLimits.rateIsValid(rate),
              hz.isFinite,
              q.isFinite,
              frequencyRange.contains(hz),
              hz < maxNyquistRatio * rate,
              qRange.contains(q),
              let coefficients = FilterDesign.rbj(.bandPass, hz: hz, gain: 0, q: q, rate: rate),
              coefficients.isStable else {
            return nil
        }
        return coefficients
    }
}