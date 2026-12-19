import Foundation

enum PhaseMetrics {
    static func labSupported(length: Int, window: String?, rate: Double) -> Bool {
        EQState.labSupported(length: length, window: window, rate: rate)
    }

    struct Result {
        let latencyMS: Double
        let peakIndex: Int
        let preEnergyDB: Double
        let postEnergyDB: Double
    }

    static func measure(impulse: [Float], rate: Double, latencyFrames: Int) -> Result? {
        guard !impulse.isEmpty,
              rate.isFinite,
              rate > 0.0,
              latencyFrames >= 0,
              latencyFrames < impulse.count else {
            return nil
        }

        let latencyMS = (Double(latencyFrames) * 1000.0) / rate
        guard latencyMS.isFinite else {
            return nil
        }

        var peakIndex = 0
        var peakMagnitude = -1.0

        for index in impulse.indices {
            let sample = impulse[index]
            guard sample.isFinite else {
                return nil
            }
            let magnitude = abs(Double(sample))
            if magnitude > peakMagnitude {
                peakMagnitude = magnitude
                peakIndex = index
            }
        }

        guard peakMagnitude > 0.0 else {
            return nil
        }

        var preEnergy = 0.0
        for index in 0..<peakIndex {
            let sample = Double(impulse[index])
            preEnergy += sample * sample
        }

        let peakSample = Double(impulse[peakIndex])
        let peakEnergy = peakSample * peakSample

        var postEnergy = 0.0
        for index in (peakIndex + 1)..<impulse.count {
            let sample = Double(impulse[index])
            postEnergy += sample * sample
        }

        let totalEnergy = preEnergy + peakEnergy + postEnergy
        guard totalEnergy > 0.0, totalEnergy.isFinite else {
            return nil
        }

        func decibels(_ energy: Double, relativeTo total: Double) -> Double {
            guard energy > 0.0 else {
                return -180.0
            }
            let ratio = energy / total
            guard ratio > 0.0 else {
                return -180.0
            }
            let db = 10.0 * log10(ratio)
            return db < -180.0 ? -180.0 : db
        }

        return Result(
            latencyMS: latencyMS,
            peakIndex: peakIndex,
            preEnergyDB: decibels(preEnergy, relativeTo: totalEnergy),
            postEnergyDB: decibels(postEnergy, relativeTo: totalEnergy)
        )
    }
}