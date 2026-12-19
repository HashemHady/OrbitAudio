import Foundation
import Synchronization

/// Dynamic EQ stage: up to `capacity` level-dependent bells/shelves after the static EQ.
///
/// Each band's coefficients are precomputed on the producer thread over its gain range in 0.25 dB steps (same
/// design law as the static EQ) and interpolated on the render thread, so the shape is exact and rendering never
/// allocates. Sidechain: band-pass (bells) or low/high-pass (shelves) at the band frequency, stereo-linked for
/// stereo bands; peak envelope with attack/release; gain moves (level − threshold)(1 − 1/ratio), clamped to range,
/// smoothed. Topology changes crossfade over 10 ms. Runs in the same L/R or M/S domain as the static EQ.
final class DynamicEQ: @unchecked Sendable {
    // Transient, never serialized. Match on the producer, no dictionary or hashing in render.
    private let listenToken = Atomic<Int>(0)
    private var requested = 0, listenMix = 0.0, heardL = 0.0, heardR = 0.0, heard = false
    private static func token(_ id:UUID,_ side:Int) -> Int { (id.hashValue & ~3) | (side+1) }
    func listen(_ id:UUID?, side:Int = 0) {
        listenToken.store(id.map { Self.token($0,side) } ?? 0,ordering:.releasing)
    }
    static let defaultCapacity = 16, maxCapacity = EQLimits.maxDynamicBands, step = 0.25, tableMax = 2 * Int(24 / 0.25) + 2, tick = 16

    static func activeBands(_ state: EQState, rate: Double? = nil) -> [(band: EQBand, channels: Int, design: EQDesign, side: Int)] { state.activeDynamicBands(rate: rate) }
    static func requiredCapacity(_ state: EQState, rate: Double? = nil) -> Int { state.activeDynamicBands(rate: rate).count }
    static func rejection(_ state: EQState) -> String? { state.dynamicRejection }

    enum UpdateError: Error, Equatable {
        case needsCapacity(required: Int, available: Int)   // caller must prepare a larger DynamicEQ first
        case unsafe(required: Int, limit: Int)
        case invalidDetector(UUID)
    }

    struct Unit {
        var tracking: AutoThreshold?
        var offsetDB = 0.0
        var timing: AdaptiveTiming?
        var token = 0
        var id = UUID()
        var side = 0                      // 0: left/linked band list, 1: right list of a split EQ
        var channels = 3                  // bit 0: chain 0, bit 1: chain 1
        var staticGain = 0.0, threshold = -24.0, knee = 0.0, slope = 2.0 / 3, range = 6.0, sign = -1.0
        var attack = 0.0, release = 0.0, decay = 0.0   // attack/release act on the gain (per tick); decay is the sample-peak detector's exponential decay (~20 ms), not a hold
        var gainMin = 0.0, tableCount = 1
        var detector = EQCoefficients()
    }
    fileprivate struct Config { var count = 0; var ms = false; var fadeFrames = 480 }
    private struct State {
        var z = SIMD4<Double>(repeating: 0)   // filter z1,z2 for chain 0 and 1
        var d = SIMD4<Double>(repeating: 0)   // detector z1,z2 for chain 0 and 1
        var envelope = 0.0, delta = 0.0
        var coeff = EQCoefficients()
    }

    // Producer → render: triple-buffered units/tables/configs.
    let capacity: Int
    private let mailbox = Atomic<Int>(1)
    private static let dirty = 4
    private var back = 2, front = 0
    private let units: UnsafeMutablePointer<Unit>
    private let tables: UnsafeMutablePointer<EQCoefficients>
    private let configs: UnsafeMutablePointer<Config>

    // Render-owned: two banks for crossfades.
    private let bankUnits: UnsafeMutablePointer<Unit>
    private let bankTables: UnsafeMutablePointer<EQCoefficients>
    private let bankStates: UnsafeMutablePointer<State>
    private var bankConfig = (Config(), Config())
    private var current = 0, fadeRemaining = 0, phase = 0

    /// Current dynamic gain change per band (dB), for display. Written by render, read by UI (benign race).
    private let telemetry: DynamicTelemetry
    private var generation: UInt64 = 0   // render-owned; counts published scenes

    init(capacity requested: Int = DynamicEQ.defaultCapacity) {
        let capacity = max(1, min(Self.maxCapacity, requested))
        self.capacity = capacity
        units = .allocate(capacity: 3 * capacity)
        tables = .allocate(capacity: 3 * capacity * Self.tableMax)
        configs = .allocate(capacity: 3)
        bankUnits = .allocate(capacity: 2 * capacity)
        bankTables = .allocate(capacity: 2 * capacity * Self.tableMax)
        bankStates = .allocate(capacity: 2 * capacity)
        telemetry = DynamicTelemetry(capacity: capacity)
        units.initialize(repeating: Unit(), count: 3 * capacity)
        tables.initialize(repeating: EQCoefficients(), count: 3 * capacity * Self.tableMax)
        configs.initialize(repeating: Config(), count: 3)
        bankUnits.initialize(repeating: Unit(), count: 2 * capacity)
        bankTables.initialize(repeating: EQCoefficients(), count: 2 * capacity * Self.tableMax)
        bankStates.initialize(repeating: State(), count: 2 * capacity)
    }

    deinit {
        units.deallocate(); tables.deallocate(); configs.deallocate()
        bankUnits.deallocate(); bankTables.deallocate(); bankStates.deallocate()
    }

    /// Coherent copy of the latest published meters (any thread except render). Nil only if a publish never settles.
    func telemetrySnapshot() -> DynamicTelemetrySnapshot? { telemetry.snapshot() }

    /// Live gain change (dB) of band `id`. With split channels the same ID can exist on both sides; pass `channel`
    /// to select the list. Without it the first match wins (linked EQ, where IDs are unique).
    func readout(_ id: UUID, channel: EQChannel? = nil) -> Double? {
        guard let s = telemetry.snapshot() else { return nil }
        let side = channel.map { $0 == .left ? 0 : 1 }
        return s.meters.first { $0.id == id && (side == nil || $0.side == side) }?.gain
    }

    // MARK: Producer

    /// A fully computed scene part (coefficient tables included). Pure data: building it touches no shared state.
    struct Prepared {
        fileprivate var config = Config()
        fileprivate var units: [Unit] = []
        fileprivate var tables: [EQCoefficients] = []   // units.count × tableMax, row-major
    }

    /// The slow part of `update` (every band's coefficient table, up to 128 bands × ~194 designs). Pure, so it runs
    /// outside the scene gate's hold; the render thread keeps the previous scene meanwhile.
    func prepare(_ state: EQState, rate: Double) -> Result<Prepared, UpdateError> {
        var out = Prepared()
        out.config.fadeFrames = min(maxFadeFrames, max(1, Int(rate * 0.010)))
        if state.enabled && EQLimits.rateIsValid(rate) {
            out.config.ms = state.midSide
            let list = Self.activeBands(state, rate: rate)
            if list.count > Self.maxCapacity { return .failure(.unsafe(required: list.count, limit: Self.maxCapacity)) }
            if list.count > capacity { return .failure(.needsCapacity(required: list.count, available: capacity)) }
            out.config.count = list.count
            out.tables = [EQCoefficients](repeating: EQCoefficients(), count: list.count * Self.tableMax)
            for (i, item) in list.enumerated() {
                let (band, channels, design, side) = item, d = band.dynamics
                var u = Unit()
                u.token = Self.token(band.id,side); u.id = band.id; u.side = side; u.channels = channels
                u.staticGain = EQLimits.clamp(band.gain, EQLimits.gain)
                u.threshold = EQLimits.clamp(d.threshold, EQDynamics.thresholdRange, fallback: -24)
                u.knee = EQLimits.clamp(d.knee, 0...24)
                u.slope = 1 - 1 / EQLimits.clamp(d.ratio, EQDynamics.ratioRange, fallback: 3)
                u.range = EQLimits.clamp(d.range, EQDynamics.rangeRange, fallback: 6)
                u.sign = d.boost ? 1 : -1
                let tick = Double(Self.tick)
                if d.automaticThreshold {
                    u.tracking = AutoThreshold(rate: rate, tickFrames: Self.tick)
                    u.offsetDB = EQLimits.clamp(d.thresholdOffset, -24...24)
                }
                if d.adaptiveTiming {
                    u.timing = AdaptiveTiming(rate: rate, tickFrames: Self.tick,
                        attackMS: EQLimits.clamp(d.attack, EQDynamics.attackRange, fallback: 10),
                        releaseMS: EQLimits.clamp(d.release, EQDynamics.releaseRange, fallback: 120))
                }
                u.attack = 1 - exp(-tick / (EQLimits.clamp(d.attack, EQDynamics.attackRange, fallback: 10) * 0.001 * rate))
                u.release = 1 - exp(-tick / (EQLimits.clamp(d.release, EQDynamics.releaseRange, fallback: 120) * 0.001 * rate))
                // Sample-peak detector (not true peak): instant attack, exponential ~20 ms decay (bridges cycles down to ~50 Hz).
                u.decay = exp(-1 / (0.020 * rate))
                // Table spans static ± range, clamped to the gain limits.
                u.gainMin = max(EQLimits.gain.lowerBound, u.staticGain - u.range)
                let gainMax = min(EQLimits.gain.upperBound, u.staticGain + u.range)
                u.tableCount = max(1, min(Self.tableMax, Int(((gainMax - u.gainMin) / Self.step).rounded()) + 1))
                for k in 0..<u.tableCount {
                    var b = band
                    b.gain = u.gainMin + Double(k) * Self.step
                    b.dynamics.enabled = false
                    out.tables[i * Self.tableMax + k] = b.sections(rate: rate, design: design).first ?? EQCoefficients()
                }
                let hz = min(band.frequency, rate * 0.45)
                if d.customDetector {
                    guard let filter = DetectorDesign.custom(hz: d.detectorHz, q: d.detectorQ, rate: rate) else { return .failure(.invalidDetector(band.id)) }
                    u.detector = filter
                } else {
                switch band.kind {
                case .lowShelf: u.detector = FilterDesign.rbj(.lowPass, hz: hz, gain: 0, q: 0.7071, rate: rate) ?? EQCoefficients()
                case .highShelf: u.detector = FilterDesign.rbj(.highPass, hz: hz, gain: 0, q: 0.7071, rate: rate) ?? EQCoefficients()
                default: u.detector = FilterDesign.rbj(.bandPass, hz: hz, gain: 0, q: max(0.3, band.q), rate: rate) ?? EQCoefficients()
                }
                }
                out.units.append(u)
            }
        }
        return .success(out)
    }

    /// Fast publication of a prepared scene part (copies and one atomic exchange; no design work).
    func publish(_ p: Prepared) {
        for (i, u) in p.units.enumerated() {
            units[back * capacity + i] = u
            let base = (back * capacity + i) * Self.tableMax
            for k in 0..<u.tableCount { tables[base + k] = p.tables[i * Self.tableMax + k] }
        }
        configs[back] = p.config
        back = mailbox.exchange(back | Self.dirty, ordering: .acquiringAndReleasing) & 3
    }

    /// Prepares and publishes the state. Never truncates: when the active bands do not fit, nothing is published (the
    /// previous complete state keeps running) and the error says what is needed.
    @discardableResult
    func update(_ state: EQState, rate: Double) -> UpdateError? {
        switch prepare(state, rate: rate) {
        case .failure(let e): return e
        case .success(let p): publish(p); return nil
        }
    }

    // MARK: Render

    var gate: SceneGate?
    /// Upper bound on the topology crossfade. With a linear-phase EQ the feed sets this to the FIR block so a fade
    /// always ends before the next adoption boundary (a pending scene is then never held back by a running fade).
    var maxFadeFrames = Int.max

    private func receive() {
        guard mailbox.load(ordering: .relaxed) & Self.dirty != 0, gate?.admitted ?? true else { return }
        front = mailbox.exchange(front, ordering: .acquiringAndReleasing) & 3
        let incoming = configs[front]
        let active = current == 0 ? bankConfig.0 : bankConfig.1
        let src = units + front * capacity
        let old = bankUnits + current * capacity
        // Same bands in the same domain: update parameters in place, keep envelopes and filter memory.
        var sameTopology = incoming.count == active.count && incoming.ms == active.ms
        if sameTopology { for i in 0..<incoming.count where src[i].id != old[i].id || src[i].channels != old[i].channels || src[i].detector != old[i].detector { sameTopology = false } }
        // A change that moves the band's own coefficients (gain, range, frequency, Q, shape) is crossfaded over the same
        // 10 ms as the static EQ instead of being swapped in place; detector and gain-smoother state carry over.
        var carry = false
        if sameTopology {
            for i in 0..<incoming.count {
                let a = src[i], b = old[i]
                let ta = tables + (front * capacity + i) * Self.tableMax, tb = bankTables + (current * capacity + i) * Self.tableMax
                if a.staticGain != b.staticGain || a.tableCount != b.tableCount || a.gainMin != b.gainMin || ta[0] != tb[0] || ta[a.tableCount - 1] != tb[a.tableCount - 1] { carry = true; break }
            }
            if carry { sameTopology = false }
        }
        let target = sameTopology || (active.count == 0 && incoming.count == 0) ? current : 1 - current
        for i in 0..<incoming.count {
            let prior = (sameTopology || carry) ? bankUnits[current * capacity + i].timing : nil
            let tracker = (sameTopology || carry) ? bankUnits[current * capacity + i].tracking : nil
            bankUnits[target * capacity + i] = src[i]
            if src[i].tracking != nil, let tracker { bankUnits[target * capacity + i].tracking = tracker }
            bankUnits[target * capacity + i].timing?.inheritDemand(prior)
            let from = (front * capacity + i) * Self.tableMax, to = (target * capacity + i) * Self.tableMax
            (bankTables + to).update(from: tables + from, count: src[i].tableCount)
            if target != current { bankStates[target * capacity + i] = carry ? bankStates[current * capacity + i] : State() }
        }
        if target == 0 { bankConfig.0 = incoming } else { bankConfig.1 = incoming }
        if target != current { fadeRemaining = incoming.fadeFrames }
        generation &+= 1
        publishTelemetry(bank: target, count: incoming.count)
        if fadeRemaining == 0 { current = target }
        pendingTarget = target
    }
    private var pendingTarget = 0

    /// Render thread: publish IDs, sides and current gains of one bank as one coherent snapshot.
    private func publishTelemetry(bank: Int, count: Int) {
        telemetry.begin()
        for i in 0..<count {
            let u = bankUnits + bank * capacity + i
            telemetry.set(i, id: u.pointee.id, side: u.pointee.side, channels: u.pointee.channels, gain: (bankStates + bank * capacity + i).pointee.delta)
        }
        telemetry.commit(count: count, generation: generation)
    }

    @inline(__always) private static func biquad(_ x: Double, _ c: EQCoefficients, _ z1: inout Double, _ z2: inout Double) -> Double {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }

    /// One frame through one bank, in place on (a, b) in the processing domain.
    @inline(__always) private func run(_ bank: Int, _ a: inout Double, _ b: inout Double, tick: Bool, readout: Bool) {
        let config = bank == 0 ? bankConfig.0 : bankConfig.1
        for i in 0..<config.count {
            let u = bankUnits + bank * capacity + i
            let st = bankStates + bank * capacity + i
            let ch = u.pointee.channels
            let dl = ch & 1 != 0 ? Self.biquad(a,u.pointee.detector,&st.pointee.d[0],&st.pointee.d[1]) : 0
            let dr = ch & 2 != 0 ? Self.biquad(b,u.pointee.detector,&st.pointee.d[2],&st.pointee.d[3]) : 0
            let level = max(abs(dl),abs(dr))
            if readout && requested != 0 && u.pointee.token == requested {
                heard = true; heardL = config.ms ? dl+dr : dl; heardR = config.ms ? dl-dr : dr
            }
            st.pointee.envelope = max(level, st.pointee.envelope * u.pointee.decay)
            if tick {
                let db = 20 * log10(max(1e-9, st.pointee.envelope))
                let offset = u.pointee.offsetDB
                let threshold = u.pointee.tracking?.update(levelDB: db, offsetDB: offset) ?? u.pointee.threshold
                let over = db - threshold
                let shaped = OrbitKnee.overDB(over, width: u.pointee.knee)
                let wanted = u.pointee.sign * min(u.pointee.range, shaped * u.pointee.slope)
                // Attack while the gain change grows, release while it shrinks.
                let coefficient = u.pointee.timing?.coefficient(targetDB: wanted, currentDB: st.pointee.delta, adaptive: true)
                    ?? (abs(wanted) > abs(st.pointee.delta) ? u.pointee.attack : u.pointee.release)
                st.pointee.delta += (wanted - st.pointee.delta) * coefficient
                let pos = min(Double(u.pointee.tableCount - 1), max(0, (u.pointee.staticGain + st.pointee.delta - u.pointee.gainMin) / Self.step))
                let k = Int(pos), t = pos - Double(k), k1 = min(k + 1, u.pointee.tableCount - 1)
                let base = (bank * capacity + i) * Self.tableMax
                let c0 = bankTables[base + k], c1 = bankTables[base + k1]
                st.pointee.coeff = EQCoefficients(b0: c0.b0 + (c1.b0 - c0.b0) * t, b1: c0.b1 + (c1.b1 - c0.b1) * t, b2: c0.b2 + (c1.b2 - c0.b2) * t,
                                                  a1: c0.a1 + (c1.a1 - c0.a1) * t, a2: c0.a2 + (c1.a2 - c0.a2) * t)
                // Denormal guard.
                for j in 0..<4 { if abs(st.pointee.z[j]) < 1e-100 { st.pointee.z[j] = 0 }; if abs(st.pointee.d[j]) < 1e-100 { st.pointee.d[j] = 0 } }
            }
            let c = st.pointee.coeff
            if ch & 1 != 0 { a = Self.biquad(a, c, &st.pointee.z[0], &st.pointee.z[1]) }
            if ch & 2 != 0 { b = Self.biquad(b, c, &st.pointee.z[2], &st.pointee.z[3]) }
        }
    }

    /// When true the feed decides when a pending scene is adopted: it calls `adoptAtBoundary()` at the linear-phase EQ's
    /// actual block boundary (the sample where the FIR itself adopts), whatever the callback sizes are. Only the very
    /// first scene is adopted on its own. When false (minimum phase) a pending scene is adopted at the start of a callback.
    var boundaryDriven = false

    /// Realtime. Call between segments, exactly where the linear-phase EQ has just completed a block (and so has
    /// adopted, or not, a pending filter). Adopts the pending scene under the same gate rule the FIR uses, so both
    /// parts change at the same output sample. No-op while a crossfade is running or nothing is pending.
    func adoptAtBoundary() { if fadeRemaining == 0 { receive() } }

    /// Realtime, in place.
    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) {
        render(left, right, count, receiving: !boundaryDriven || generation == 0)
    }

    private func render(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int, receiving: Bool) {
        if receiving, fadeRemaining == 0 { receive() }
        let active = current == 0 ? bankConfig.0 : bankConfig.1
        let next = pendingTarget == 0 ? bankConfig.0 : bankConfig.1
        if active.count == 0 && fadeRemaining == 0 { listenMix = 0; requested = 0; return }
        let target = listenToken.load(ordering:.acquiring)
        if target != 0 { requested = target }
        for i in 0..<count {
            let tick = phase == 0
            phase = (phase + 1) % Self.tick
            let active = current == 0 ? bankConfig.0 : bankConfig.1
            let l = Double(left[i]), r = Double(right[i])
            func into(_ config: Config) -> (Double, Double) { config.ms ? ((l + r) * 0.5, (l - r) * 0.5) : (l, r) }
            func out(_ config: Config, _ a: Double, _ b: Double) -> (Double, Double) { config.ms ? (a + b, a - b) : (a, b) }
            var (a, b) = into(active)
            heard = false
            run(current, &a, &b, tick: tick, readout: fadeRemaining == 0)
            var (ol, or) = out(active, a, b)
            if fadeRemaining > 0 {
                var (na, nb) = into(next)
                run(pendingTarget, &na, &nb, tick: tick, readout: true)
                let (nl, nr) = out(next, na, nb)
                let t = 1 - Double(fadeRemaining) / Double(next.fadeFrames)
                ol += (nl - ol) * t; or += (nr - or) * t
                fadeRemaining -= 1
                if fadeRemaining == 0 { current = pendingTarget }
            }
            if heard {
                listenMix = min(1,max(0,listenMix+(target == 0 ? -1.0 : 1.0)/128))
                ol += (heardL-ol)*listenMix; or += (heardR-or)*listenMix
                if listenMix == 0 { requested = 0 }
            } else { listenMix = 0 }
            left[i] = Float(ol); right[i] = Float(or)
        }
        publishTelemetry(bank: pendingTarget, count: (pendingTarget == 0 ? bankConfig.0 : bankConfig.1).count)
    }
}

/// Quadratic soft-knee transfer for signed over-threshold level (dB) before slope/ratio and range clamp.
enum OrbitKnee {
    static let maxWidth: Double = 24.0

    @inline(__always)
    static func overDB(_ over: Double, width: Double) -> Double {
        guard over.isFinite else { return 0.0 }
        let w = width.isFinite ? min(max(width, 0.0), maxWidth) : 0.0
        if w <= 0.0 {
            return over > 0.0 ? over : 0.0
        }
        let half = 0.5 * w
        if over <= -half { return 0.0 }
        if over >= half { return over }
        let shifted = over + half
        let shaped = (shifted * shifted) / (2.0 * w)
        return shaped > half ? half : shaped
    }
}