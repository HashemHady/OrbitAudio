import Foundation

/// T15: theoretical desired magnitude response (dB) at specified positive frequencies for a single
/// channel route (`input`: 0 = L, 1 = R -> `output`: 0 = L, 1 = R).
///
/// Reuses `EQChannelSettings.targetDB` / `EQRoutePlan.linearAmplitudes` rather than measured FFTs,
/// applies `state.intensity` once via `state.chains`, applies the phase-appropriate preamp plus
/// `state.analysis(rate:).offset` once, and evaluates active dynamic bands at their nominal static
/// (intensity-scaled) gain to match `ResponseImpulse`'s dynamic snapshot.
///
/// Returns `nil` when inputs or routing are invalid, or when minimum-phase complex phase
/// interference across M/S or parallel branches prevents an honest magnitude-only `targetDB` model.
enum ResponseTarget {
    private static let nullFloorDB = -200.0

    static func magnitudeDB(
        state: EQState,
        rate: Double,
        input: Int,
        output: Int,
        frequencies: [Double]
    ) -> [Double]? {
        guard (0...1).contains(input), (0...1).contains(output) else { return nil }
        guard EQLimits.rateIsValid(rate) else { return nil }
        let nyquist = rate * 0.5
        guard frequencies.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= nyquist }) else { return nil }
        guard state.dynamicRejection == nil else { return nil }

        if !state.enabled {
            let bypassDB = input == output ? 0.0 : nullFloorDB
            return [Double](repeating: bypassDB, count: frequencies.count)
        }

        let (chainA, chainB) = state.chains

        if state.orderedRouting {
            if state.phase == .minimum {
                guard canModelMinimumPhaseOrdered(chainA, rate: rate) else { return nil }
                if frequencies.isEmpty { return [] }
                guard input == output else {
                    return [Double](repeating: nullFloorDB, count: frequencies.count)
                }
                let channelRouting: EQRouting = input == 0 ? .left : .right
                var channel = chainA
                channel.expert = chainA.expert.filter { $0.routing == .stereo || $0.routing == channelRouting }
                let offset = state.analysis(rate: rate).offset
                let pre = EQLimits.clamp(chainA.preamp, EQLimits.preamp) + offset
                return channel.targetDB(frequencies, rate: rate, includeDynamic: true).map { clampDB(pre + $0) }
            }

            if frequencies.isEmpty { return [] }
            let offset = state.analysis(rate: rate).offset
            let pre = EQLimits.clamp(chainA.preamp, EQLimits.preamp) + offset
            let matrix = EQRoutePlan.linearAmplitudes(chainA, grid: frequencies, rate: rate, includeDynamic: true)
            let matrixIndex: Int
            switch (input, output) {
            case (0, 0): matrixIndex = 0 // L <- L (m.a)
            case (1, 1): matrixIndex = 1 // R <- R (m.d)
            case (1, 0): matrixIndex = 2 // L <- R (m.b)
            case (0, 1): matrixIndex = 3 // R <- L (m.c)
            default: return nil
            }
            return matrix[matrixIndex].map { amplitudeDB($0, offsetDB: pre) }
        }

        if state.midSide {
            let hasActiveMS =
                chainA.expert.contains { $0.routing == .mid && bandHasEffect($0, rate: rate, design: chainA.design) } ||
                chainB.expert.contains { $0.routing == .side && bandHasEffect($0, rate: rate, design: chainB.design) }

            if !hasActiveMS {
                if frequencies.isEmpty { return [] }
                guard input == output else {
                    return [Double](repeating: nullFloorDB, count: frequencies.count)
                }
                let offset = state.analysis(rate: rate).offset
                let pre = EQLimits.clamp(chainA.preamp, EQLimits.preamp) + offset
                return chainA.targetDB(frequencies, rate: rate, includeDynamic: true).map { clampDB(pre + $0) }
            }

            // Minimum-phase M/S chains have distinct phase responses; magnitude-only targetDB cannot
            // honestly model complex (H_M +/- H_S) / 2 interference.
            if state.phase == .minimum {
                return nil
            }

            // In linear-phase mode, DynamicEQ / ResponseImpulse still runs dynamic bands in minimum
            // phase after the zero-phase FIR. Stereo dynamic bands scale M and S identically (scalar
            // factor), but active Mid-only or Side-only dynamic bands introduce differential phase.
            let hasActiveDynamicMS =
                chainA.expert.contains { $0.isDynamic && $0.routing == .mid && bandHasEffect($0, rate: rate, design: chainA.design) } ||
                chainB.expert.contains { $0.isDynamic && $0.routing == .side && bandHasEffect($0, rate: rate, design: chainB.design) }
            if hasActiveDynamicMS {
                return nil
            }

            if frequencies.isEmpty { return [] }
            let offset = state.analysis(rate: rate).offset
            let preM = EQLimits.clamp(chainA.preamp, EQLimits.preamp) + offset
            let preS = EQLimits.clamp(chainB.preamp, EQLimits.preamp) + offset
            let midDB = chainA.targetDB(frequencies, rate: rate, includeDynamic: true)
            let sideDB = chainB.targetDB(frequencies, rate: rate, includeDynamic: true)
            let diagonal = input == output
            return frequencies.indices.map { index in
                midSideDB(midDB: preM + midDB[index], sideDB: preS + sideDB[index], diagonal: diagonal)
            }
        }

        if frequencies.isEmpty { return [] }
        guard input == output else {
            return [Double](repeating: nullFloorDB, count: frequencies.count)
        }
        let channel = (state.separated && input == 1) ? chainB : chainA
        let offset = state.analysis(rate: rate).offset
        let pre = EQLimits.clamp(channel.preamp, EQLimits.preamp) + offset
        return channel.targetDB(frequencies, rate: rate, includeDynamic: true).map { clampDB(pre + $0) }
    }

    private static func bandHasEffect(_ band: EQBand, rate: Double, design: EQDesign) -> Bool {
        guard band.enabled,
              band.frequency.isFinite,
              band.frequency >= EQLimits.frequency.lowerBound,
              band.frequency < rate * 0.5 else {
            return false
        }
        if band.kind.usesGain && EQLimits.clamp(band.gain, EQLimits.gain) == 0 {
            return false
        }
        if band.activeCut != nil && band.cutDesignResult(rate: rate, design: design) == nil {
            return false
        }
        return true
    }

    /// Minimum-phase ordered chains are honestly modelable from `targetDB` only when no active band
    /// introduces M/S mixing and no parallel group sums multiple active branches on the same channel.
    private static func canModelMinimumPhaseOrdered(_ settings: EQChannelSettings, rate: Double) -> Bool {
        let enabledBands = settings.expert.filter(\.enabled)
        var i = 0
        while i < enabledBands.count {
            let band = enabledBands[i]
            guard let group = band.group else {
                if bandHasEffect(band, rate: rate, design: settings.design),
                   band.routing == .mid || band.routing == .side {
                    return false
                }
                i += 1
                continue
            }
            var activeLeft = 0
            var activeRight = 0
            while i < enabledBands.count, enabledBands[i].group == group {
                let member = enabledBands[i]
                if bandHasEffect(member, rate: rate, design: settings.design) {
                    switch member.routing {
                    case .mid, .side:
                        return false
                    case .stereo:
                        activeLeft += 1
                        activeRight += 1
                    case .left:
                        activeLeft += 1
                    case .right:
                        activeRight += 1
                    }
                }
                i += 1
            }
            if activeLeft > 1 || activeRight > 1 {
                return false
            }
        }
        return true
    }

    private static func midSideDB(midDB: Double, sideDB: Double, diagonal: Bool) -> Double {
        guard midDB.isFinite, sideDB.isFinite else { return nullFloorDB }
        let peak = max(midDB, sideDB)
        let m = pow(10.0, (midDB - peak) / 20.0)
        let s = pow(10.0, (sideDB - peak) / 20.0)
        let combined = diagonal ? (m + s) * 0.5 : abs(m - s) * 0.5
        guard combined > 0 else { return nullFloorDB }
        return clampDB(peak + 20.0 * log10(combined))
    }

    private static func amplitudeDB(_ amplitude: Double, offsetDB: Double) -> Double {
        let magnitude = abs(amplitude)
        guard magnitude.isFinite, magnitude > 0, offsetDB.isFinite else { return nullFloorDB }
        return clampDB(offsetDB + 20.0 * log10(magnitude))
    }

    private static func clampDB(_ db: Double) -> Double {
        guard db.isFinite else { return nullFloorDB }
        let clamped = max(nullFloorDB, db)
        return clamped == 0.0 ? 0.0 : clamped
    }
}