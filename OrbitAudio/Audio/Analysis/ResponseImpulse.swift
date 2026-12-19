import Foundation

/// T15: offline impulse response capture from isolated, fresh `EQProcessor` / `LinearPhaseEQ` instances.
///
/// Accounts for engine adoption and crossfade settling via zero-input warmup aligned to `EQPhase.block`
/// before injecting a unit impulse on `input` (0 = L, 1 = R) and capturing `sampleCount` frames from
/// `output` (0 = L, 1 = R) with algorithmic latency preserved. Active dynamic bands are rendered as
/// static minimum-phase sections at their nominal stored gain (matching the real chain below threshold
/// while preserving `state`'s headroom/level-match offset) and flagged via `dynamicSnapshot`.
enum ResponseImpulse {
    static let sampleCount = 131_072

    struct Result: Equatable, Sendable {
        let samples: [Float]
        let latencyFrames: Int
        let dynamicSnapshot: Bool
    }

    static func render(state: EQState, rate: Double, input: Int, output: Int) -> Result? {
        guard (0...1).contains(input), (0...1).contains(output) else { return nil }
        guard EQLimits.rateIsValid(rate) else { return nil }
        guard state.dynamicRejection == nil else { return nil }

        let block = EQPhase.block
        let dynamicState = dynamicStaticState(from: state, rate: rate)
        let dynamicSnapshot = dynamicState != nil

        let linear: LinearPhaseEQ?
        let staticEQ: EQProcessor?
        let latencyFrames: Int

        if state.phase == .minimum {
            let processor = EQProcessor(capacity: max(64, state.bandCapacity))
            processor.update(state, rate: rate)
            staticEQ = processor
            linear = nil
            latencyFrames = 0
        } else {
            let lp = LinearPhaseEQ(phase: state.phase, rate: rate, impulseCapacity:state.effectiveLength(rate))
            guard let firs = lp.design(state, rate: rate) else { return nil }
            lp.publish(firs)
            linear = lp
            staticEQ = nil
            latencyFrames = lp.latencySamples
        }

        let dynamicEQ: EQProcessor?
        if let dynamicState {
            let processor = EQProcessor(capacity: max(64, dynamicState.bandCapacity))
            processor.update(dynamicState, rate: rate)
            dynamicEQ = processor
        } else {
            dynamicEQ = nil
        }

        func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) {
            if let linear {
                linear.process(left, right, count)
            } else if let staticEQ {
                staticEQ.process(left, right, count)
            }
            if let dynamicEQ {
                dynamicEQ.process(left, right, count)
            }
        }

        // Warm up with zero blocks (an exact multiple of EQPhase.block covering at least the 10 ms EQProcessor
        // crossfade and LinearPhaseEQ's initial adoption / one-block crossfade) so filters are adopted, any
        // crossfade has settled, and LinearPhaseEQ's block boundary is aligned at fill == 0 before the impulse.
        let fadeFrames = Int((rate * 0.010).rounded())
        let warmupBlocks = max(2, (fadeFrames + block - 1) / block + 1)
        var warmL = [Float](repeating: 0, count: block)
        var warmR = [Float](repeating: 0, count: block)
        for _ in 0..<warmupBlocks {
            for i in 0..<block {
                warmL[i] = 0
                warmR[i] = 0
            }
            warmL.withUnsafeMutableBufferPointer { lp in
                warmR.withUnsafeMutableBufferPointer { rp in
                    process(lp.baseAddress!, rp.baseAddress!, block)
                }
            }
        }

        var left = [Float](repeating: 0, count: sampleCount)
        var right = [Float](repeating: 0, count: sampleCount)
        if input == 0 {
            left[0] = 1
        } else {
            right[0] = 1
        }

        var offset = 0
        while offset < sampleCount {
            let count = min(block, sampleCount - offset)
            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    process(lp.baseAddress! + offset, rp.baseAddress! + offset, count)
                }
            }
            offset += count
        }

        return Result(
            samples: output == 0 ? left : right,
            latencyFrames: latencyFrames,
            dynamicSnapshot: dynamicSnapshot
        )
    }

    /// Builds a minimum-phase static `EQState` containing only `state`'s active dynamic bands at their nominal
    /// stored (intensity-scaled) gain with unity preamp/offset, matching `DynamicEQ` below threshold.
    private static func dynamicStaticState(from state: EQState, rate: Double) -> EQState? {
        guard state.enabled else { return nil }
        guard !state.activeDynamicBands(rate: rate).isEmpty else { return nil }

        var dyn = EQState()
        dyn.enabled = true
        dyn.phase = .minimum
        dyn.autoHeadroom = false
        dyn.levelMatch = false
        dyn.intensity = 100
        dyn.intensityRange = false

        let nyquist = rate * 0.5
        func staticBands(from settings: EQChannelSettings, preserveMidSide: Bool) -> EQChannelSettings {
            var out = EQChannelSettings()
            out.mode = .expert
            out.design = settings.design
            out.preamp = 0
            guard settings.mode == .expert else { return out }
            out.expert = settings.expert.compactMap { band -> EQBand? in
                guard band.isDynamic, band.frequency < nyquist else { return nil }
                var copy = band
                copy.dynamics.enabled = false
                copy.group = nil
                if !preserveMidSide {
                    copy.routing = .stereo
                }
                return copy
            }
            return out
        }

        if state.separated {
            dyn.setSeparated(true)
            dyn.left = staticBands(from: state.scaled(state.left), preserveMidSide: false)
            dyn.right = staticBands(from: state.scaled(state[.right]), preserveMidSide: false)
        } else {
            dyn.left = staticBands(from: state.scaled(state.left), preserveMidSide: state.midSide)
        }
        return dyn
    }
}