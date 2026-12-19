import Foundation
import Synchronization

// MARK: - Realtime stereo processor

/// Call update on one producer (the main thread), and process on one serial render thread.
/// The stereo buffers must be distinct when count is positive. Retain the processor for the
/// entire stream and stop rendering before releasing its last reference.
final class EQProcessor: @unchecked Sendable {
    let width: Int
    private var stride:Int { 2 * width }
    private static let dirty = 4
    private struct Config: Equatable {
        var counts = SIMD2<Int>(repeating: 0)
        var gains = SIMD2<Double>(repeating: 1)
        var fadeFrames = 480
        /// Chains are Mid/Side: matrix in before, out after.
        var ms = false
        /// T14 ordered matrix engine: bank 0 holds `counts[0]` ops/sections in plan order.
        var ordered = false
    }
    private struct Section {
        var coeff = EQCoefficients()
        var z1 = 0.0, z2 = 0.0
    }

    // Single-producer/single-consumer triple buffer. One slot each is producer-owned,
    // render-owned, and in the atomic mailbox. acq/rel exchanges transfer exclusive
    // slot ownership in both directions. The dirty bit coalesces outstanding edits.
    private let mailbox = Atomic<Int>(1)
    private let published: UnsafeMutablePointer<EQCoefficients>
    private let configs = UnsafeMutablePointer<Config>.allocate(capacity: 3)
    private let publishedOps: UnsafeMutablePointer<UInt8>   // 3 × width, triple-buffered with `published`
    private let opsInUse: UnsafeMutablePointer<UInt8>       // 2 × width, render-owned, parallel to `filters`
    private var back = 2 // producer only
    private var front = 0 // render only

    // Render history and working copies: neither bank is touched by the producer.
    private let filters: UnsafeMutablePointer<Section>
    private var configsInUse = (Config(), Config())
    private var current = 0
    private var fadeRemaining = 0
    private var hasRendered = false

    init(capacity:Int = 64) {
        width = max(capacity,64)
        published = .allocate(capacity: 6 * width)
        filters = .allocate(capacity: 4 * width)
        publishedOps = .allocate(capacity: 3 * width); publishedOps.initialize(repeating: 0, count: 3 * width)
        opsInUse = .allocate(capacity: 2 * width); opsInUse.initialize(repeating: 0, count: 2 * width)
        published.initialize(repeating: EQCoefficients(), count: 3 * stride)
        configs.initialize(repeating: Config(), count: 3)
        filters.initialize(repeating: Section(), count: 2 * stride)
    }

    deinit {
        published.deinitialize(count: 3 * stride)
        configs.deinitialize(count: 3)
        filters.deinitialize(count: 2 * stride)
        published.deallocate()
        configs.deallocate()
        filters.deallocate()
        publishedOps.deallocate(); opsInUse.deallocate()
    }

    func update(_ state: EQState, rate: Double) {
        var config = Config()
        if state.enabled && EQLimits.rateIsValid(rate) {
            config.fadeFrames = Int((rate * 0.010).rounded())
            if state.routingRejection != nil { return }
            if state.orderedRouting {
                let a = state.chains.0, plan = EQRoutePlan.ops(a, rate: rate)
                guard plan.count <= width else { return }
                config.ordered = true
                config.counts = SIMD2(plan.count, 0)
                let g = pow(10, (EQLimits.clamp(a.preamp, EQLimits.preamp) + state.analysis(rate: rate).offset) / 20)
                config.gains = SIMD2(g, g)
                for i in plan.indices { published[back * stride + i] = plan[i].coeff; publishedOps[back * width + i] = plan[i].op }
                configs[back] = config
                back = mailbox.exchange(back | Self.dirty, ordering: .acquiringAndReleasing) & 3
                return
            }
            let (a, b) = state.chains
            let left = a.coefficients(rate: rate)
            let right = state.separated || state.midSide ? b.coefficients(rate: rate) : left
            guard left.count <= width && right.count <= width else { return }
            config.counts = SIMD2(left.count, right.count)
            config.ms = state.midSide
            let offset = state.analysis(rate: rate).offset
            config.gains = SIMD2(pow(10, (EQLimits.clamp(a.preamp, EQLimits.preamp) + offset) / 20),
                                 pow(10, (EQLimits.clamp(b.preamp, EQLimits.preamp) + offset) / 20))
            for i in left.indices { published[back * stride + i] = left[i] }
            for i in right.indices { published[back * stride + width + i] = right[i] }
        }
        configs[back] = config
        back = mailbox.exchange(back | Self.dirty, ordering: .acquiringAndReleasing) & 3
    }

    /// Set by `Feed`; while a multi-part scene is being published the previous complete scene keeps running.
    var gate: SceneGate?

    private func receive() {
        guard mailbox.load(ordering: .relaxed) & Self.dirty != 0, gate?.admitted ?? true else { return }
        front = mailbox.exchange(front, ordering: .acquiringAndReleasing) & 3
        let incoming = configs[front]
        let active = current == 0 ? configsInUse.0 : configsInUse.1
        let source = published + front * stride
        let old = filters + current * stride
        var changed = incoming.counts != active.counts || incoming.gains != active.gains || incoming.ms != active.ms || incoming.ordered != active.ordered
        if !changed && incoming.ordered {
            for i in 0..<incoming.counts[0] where publishedOps[front * width + i] != opsInUse[current * width + i] { changed = true }
        }
        if !changed {
            for ch in 0..<2 {
                for i in 0..<incoming.counts[ch] where source[ch * width + i] != old[ch * width + i].coeff {
                    changed = true
                }
            }
        }
        guard changed else { return }
        let next = hasRendered ? 1 - current : current
        if next == 0 { configsInUse.0 = incoming } else { configsInUse.1 = incoming }
        let dest = filters + next * stride
        for ch in 0..<2 {
            var matchingPrefix = hasRendered && incoming.ms == active.ms && incoming.ordered == active.ordered
            let gainRatio = incoming.gains[ch] / active.gains[ch]
            for i in 0..<incoming.counts[ch] {
                let offset = ch * width + i
                let coefficient = source[offset]
                matchingPrefix = matchingPrefix && i < active.counts[ch] && source[offset] == old[offset].coeff
                if incoming.ordered { matchingPrefix = matchingPrefix && publishedOps[front * width + i] == opsInUse[current * width + i] }
                if matchingPrefix {
                    dest[offset] = Section(coeff: coefficient, z1: old[offset].z1 * gainRatio, z2: old[offset].z2 * gainRatio)
                } else {
                    dest[offset] = Section(coeff: coefficient)
                }
            }
        }
        if incoming.ordered { for i in 0..<incoming.counts[0] { opsInUse[next * width + i] = publishedOps[front * width + i] } }
        if hasRendered { fadeRemaining = incoming.fadeFrames }
    }

    @inline(__always) private static func tick(_ s: UnsafeMutablePointer<Section>, _ x: Double) -> Double {
        let c = s.pointee.coeff
        let y = c.b0 * x + s.pointee.z1
        s.pointee.z1 = c.b1 * x - c.a1 * y + s.pointee.z2
        s.pointee.z2 = c.b2 * x - c.a2 * y
        return y
    }

    /// One frame through an ordered plan (see `EQRoutePlan`). No allocation, no locks.
    @inline(__always) private static func ordered(_ l: Float, _ r: Float, _ config: Config, _ bank: UnsafeMutablePointer<Section>, _ ops: UnsafeMutablePointer<UInt8>) -> (Double, Double) {
        var L = Double(l), R = Double(r)
        if !L.isFinite { L = 0 }
        if !R.isFinite { R = 0 }
        L *= config.gains[0]; R *= config.gains[0]
        var bL = 0.0, bR = 0.0, dL = 0.0, dR = 0.0
        for i in 0..<config.counts[0] {
            switch ops[i] {
            case 0: L = tick(bank + i, L)
            case 1: R = tick(bank + i, R)
            case 2: let m = (L + R) * 0.5; let d = tick(bank + i, m) - m; L += d; R += d
            case 3: let s = (L - R) * 0.5; let d = tick(bank + i, s) - s; L += d; R -= d
            case 4: bL = L; bR = R; dL = 0; dR = 0
            case 5: L = bL; R = bR
            case 6: dL += L - bL; dR += R - bR
            default: L = bL + dL; R = bR + dR
            }
        }
        return (L, R)
    }

    @inline(__always) private static func run(_ input: Float, _ gain: Double, _ sections: UnsafeMutablePointer<Section>, _ count: Int) -> Double {
        var x = Double(input) * gain
        if count == 0 { return x }
        if !x.isFinite { x = 0 }
        for i in 0..<count {
            let c = sections[i].coeff
            let y = c.b0 * x + sections[i].z1
            sections[i].z1 = c.b1 * x - c.a1 * y + sections[i].z2
            sections[i].z2 = c.b2 * x - c.a2 * y
            x = y
        }
        return x
    }

    /// One stereo frame through a bank, in L/R or M/S form.
    @inline(__always) private static func frame(_ l: Float, _ r: Float, _ config: Config, _ bank: UnsafeMutablePointer<Section>, _ width: Int, _ ops: UnsafeMutablePointer<UInt8>) -> (Double, Double) {
        if config.ordered { return ordered(l, r, config, bank, ops) }
        if config.ms {
            let m = run(Float((Double(l) + Double(r)) * 0.5), config.gains[0], bank, config.counts[0])
            let s = run(Float((Double(l) - Double(r)) * 0.5), config.gains[1], bank + width, config.counts[1])
            return (m + s, m - s)
        }
        return (run(l, config.gains[0], bank, config.counts[0]), run(r, config.gains[1], bank + width, config.counts[1]))
    }

    private static func flushTiny(_ sections: UnsafeMutablePointer<Section>, _ count: Int) {
        for i in 0..<count {
            if abs(sections[i].z1) < 1e-100 { sections[i].z1 = 0 }
            if abs(sections[i].z2) < 1e-100 { sections[i].z2 = 0 }
        }
    }

    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) {
        guard count > 0 else { return }
        var start = 0
        while start < count {
            if fadeRemaining == 0 { receive() }
            hasRendered = true
            guard fadeRemaining > 0 else { break }
            start += crossfade(left + start, right + start, count - start)
        }
        guard start < count else { return }
        let config = current == 0 ? configsInUse.0 : configsInUse.1
        let ptr = filters + current * stride
        if config.ordered || config.ms {
            let ops = opsInUse + current * width
            for i in start..<count {
                let out = Self.frame(left[i], right[i], config, ptr, width, ops)
                left[i] = Float(out.0); right[i] = Float(out.1)
            }
            Self.flushTiny(ptr, config.counts[0]); Self.flushTiny(ptr + width, config.counts[1])
            return
        }
        if config.counts[0] != 0 || config.gains[0] != 1 {
            for i in start..<count { left[i] = Float(Self.run(left[i], config.gains[0], ptr, config.counts[0])) }
            Self.flushTiny(ptr, config.counts[0])
        }
        if config.counts[1] != 0 || config.gains[1] != 1 {
            let r = ptr + width
            for i in start..<count { right[i] = Float(Self.run(right[i], config.gains[1], r, config.counts[1])) }
            Self.flushTiny(r, config.counts[1])
        }
    }

    private func crossfade(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) -> Int {
        let active = current == 0 ? configsInUse.0 : configsInUse.1
        let incoming = current == 0 ? configsInUse.1 : configsInUse.0
        let old = filters + current * stride
        let new = filters + (1 - current) * stride
        let frames = min(fadeRemaining, count)
        let increment = 1.0 / Double(incoming.fadeFrames)
        for i in 0..<frames {
            let t = Double(incoming.fadeFrames - fadeRemaining + i + 1) * increment
            let (aL, aR) = Self.frame(left[i], right[i], active, old, width, opsInUse + current * width)
            let (bL, bR) = Self.frame(left[i], right[i], incoming, new, width, opsInUse + (1 - current) * width)
            let willFinish = fadeRemaining == i + 1
            left[i] = Float(willFinish ? bL : aL + (bL - aL) * t)
            right[i] = Float(willFinish ? bR : aR + (bR - aR) * t)
        }
        Self.flushTiny(old, active.counts[0]); Self.flushTiny(old + width, active.counts[1])
        Self.flushTiny(new, incoming.counts[0]); Self.flushTiny(new + width, incoming.counts[1])
        fadeRemaining -= frames
        if fadeRemaining == 0 { current = 1 - current }
        return frames
    }
}
