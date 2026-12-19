import Foundation

// MARK: - State and AutoEQ

enum EQMode: String, Codable, CaseIterable {
    case basic = "Basic", tenBand = "10-Band", expert = "Expert"
}

enum EQChannel: String, CaseIterable {
    case left = "L", right = "R"
}

/// Level-dependent gain for a bell or shelf. Above `threshold` (band-limited sidechain level), the band's gain moves
/// by (level − threshold)·(1 − 1/ratio), at most `range` dB: down (`boost == false`) or up.
struct EQDynamics: Codable, Equatable {
    var enabled = false
    var threshold = -24.0
    var knee = 0.0
    var adaptiveTiming = false
    var automaticThreshold = false
    var thresholdOffset = 0.0
    var customDetector = false
    var detectorHz = 1000.0
    var detectorQ = 4.0
    var ratio = 3.0
    var range = 6.0
    var attack = 10.0
    var release = 120.0
    var boost = false

    static let thresholdRange = -60.0...0.0
    static let ratioRange = 1.0...20.0
    static let rangeRange = 0.0...24.0
    static let attackRange = 0.1...200.0
    static let releaseRange = 5.0...2_000.0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? -24
        knee = try c.decodeIfPresent(Double.self, forKey: .knee) ?? 0
        adaptiveTiming = try c.decodeIfPresent(Bool.self, forKey: .adaptiveTiming) ?? false
        automaticThreshold = try c.decodeIfPresent(Bool.self, forKey: .automaticThreshold) ?? false
        thresholdOffset = try c.decodeIfPresent(Double.self, forKey: .thresholdOffset) ?? 0
        customDetector = try c.decodeIfPresent(Bool.self, forKey: .customDetector) ?? false
        detectorHz = try c.decodeIfPresent(Double.self, forKey: .detectorHz) ?? 1000
        detectorQ = try c.decodeIfPresent(Double.self, forKey: .detectorQ) ?? 4
        ratio = try c.decodeIfPresent(Double.self, forKey: .ratio) ?? 3
        range = try c.decodeIfPresent(Double.self, forKey: .range) ?? 6
        attack = try c.decodeIfPresent(Double.self, forKey: .attack) ?? 10
        release = try c.decodeIfPresent(Double.self, forKey: .release) ?? 120
        boost = try c.decodeIfPresent(Bool.self, forKey: .boost) ?? false
    }
}

/// Which part of a linked stereo signal a band processes. Mid = (L+R)/2, Side = (L−R)/2.
enum EQRouting: String, Codable, CaseIterable {
    case stereo, mid, side
    /// T14 ordered-routing targets. Using one (or a parallel `group`) switches the linked chain to the ordered
    /// matrix engine; plain stereo/mid/side keeps the legacy M/S path.
    case left, right
    var label: String { switch self { case .stereo: return "Stereo"; case .mid: return "Mid"; case .side: return "Side"; case .left: return "Left"; case .right: return "Right" } }
    var short: String { switch self { case .stereo: return ""; case .mid: return "M"; case .side: return "S"; case .left: return "L"; case .right: return "R" } }
}

/// Minimum phase runs the biquad cascade (zero latency). Linear phase renders the whole response as one
/// symmetric FIR (exact magnitude, no phase shift) at the cost of latency.
enum EQPhase: String, Codable, CaseIterable {
    case minimum, linear, linearHigh

    var label: String {
        switch self {
        case .minimum: return "Minimum phase"
        case .linear: return "Linear phase"
        case .linearHigh: return "Linear phase (high resolution)"
        }
    }

    /// FIR length: ~170 ms of taps (standard) or 4× that, rounded to a power of two.
    func taps(rate: Double) -> Int {
        guard self != .minimum else { return 0 }
        var n = 1024
        while Double(n) < rate * 0.17 { n *= 2 }
        return self == .linearHigh ? n * 4 : n
    }

    static let block = 512

    func latency(rate: Double) -> Double {
        self == .minimum ? 0 : Double(Self.block + taps(rate: rate) / 2) / rate
    }
}

enum EQFilterKind: String, Codable, CaseIterable {
    case peak = "PK", lowShelf = "LSC", highShelf = "HSC", lowPass = "LP", highPass = "HP", bandPass = "BP", notch = "NO", tilt = "TILT"

    var label: String {
        switch self {
        case .peak: return "Bell"
        case .lowShelf: return "Low shelf"
        case .highShelf: return "High shelf"
        case .lowPass: return "Low-pass"
        case .highPass: return "High-pass"
        case .bandPass: return "Band-pass"
        case .notch: return "Notch"
        case .tilt: return "Tilt"
        }
    }

    var usesGain: Bool { [.peak, .lowShelf, .highShelf, .tilt].contains(self) }
    var usesSlope: Bool { self == .lowPass || self == .highPass }
}

enum EQCutKind: String, Codable { case fractional, brickwall }

struct EQBand: Identifiable, Codable, Equatable {
    var id = UUID()
    var kind: EQFilterKind = .peak
    var frequency: Double = 1_000
    var gain: Double = 0
    var q: Double = 1
    var enabled = true
    /// Low/high-pass slope in dB/octave (6…96). 12 dB uses `q`; other slopes are Butterworth.
    var slope = 12
    /// Opt-in cut designs. nil (the default, never encoded) keeps the legacy Butterworth ladder driven by `slope`.
    var cutDesign: EQCutKind?
    /// dB/octave for `.fractional` (6…90); ignored otherwise.
    var fractionalSlope: Double?
    /// Stereo, mid-only or side-only (linked channels only).
    var routing: EQRouting = .stereo
    /// T14: bands that are adjacent in the list and share a group id run in parallel from one shared input:
    /// output = dry + Σ(branch − dry). nil (never encoded) = serial, the legacy behaviour.
    var group: Int?
    var dynamics = EQDynamics()
    var flatTilt = false
    var proportionalQ = false

    /// Base Q stays editable. Each dynamic table entry uses its own gain.
    var effectiveQ: Double {
        let base = EQLimits.clamp(q, EQLimits.q, fallback: 1)
        guard proportionalQ, kind == .peak else { return base }
        return min(EQLimits.q.upperBound, base * (1 + abs(EQLimits.clamp(gain, EQLimits.gain)) / 12))
    }

    /// Processed by the dynamic stage instead of the static EQ.
    var isDynamic: Bool { enabled && dynamics.enabled && [.peak, .lowShelf, .highShelf].contains(kind) }

    init(id: UUID = UUID(), kind: EQFilterKind = .peak, frequency: Double = 1_000, gain: Double = 0, q: Double = 1, enabled: Bool = true, slope: Int = 12, routing: EQRouting = .stereo, cutDesign: EQCutKind? = nil, fractionalSlope: Double? = nil) {
        self.cutDesign = cutDesign; self.fractionalSlope = fractionalSlope
        self.id = id; self.kind = kind; self.frequency = frequency; self.gain = gain; self.q = q; self.enabled = enabled; self.slope = slope; self.routing = routing
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decodeIfPresent(EQFilterKind.self, forKey: .kind) ?? .peak
        frequency = try c.decodeIfPresent(Double.self, forKey: .frequency) ?? 1_000
        gain = try c.decodeIfPresent(Double.self, forKey: .gain) ?? 0
        q = try c.decodeIfPresent(Double.self, forKey: .q) ?? 1
        flatTilt = try c.decodeIfPresent(Bool.self, forKey: .flatTilt) ?? false
        proportionalQ = try c.decodeIfPresent(Bool.self, forKey: .proportionalQ) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        slope = try c.decodeIfPresent(Int.self, forKey: .slope) ?? 12
        routing = try c.decodeIfPresent(EQRouting.self, forKey: .routing) ?? .stereo
        group = try c.decodeIfPresent(Int.self, forKey: .group)
        cutDesign = try c.decodeIfPresent(EQCutKind.self, forKey: .cutDesign)
        fractionalSlope = try c.decodeIfPresent(Double.self, forKey: .fractionalSlope)
        dynamics = try c.decodeIfPresent(EQDynamics.self, forKey: .dynamics) ?? EQDynamics()
    }

    /// Magnitude this band is meant to have at `hz` under `design`, in dB. Minimum-phase sections approximate it;
    /// the linear-phase FIR reproduces it.
    func targetDB(hz: Double, rate: Double, design: EQDesign) -> Double {
        guard enabled, frequency.isFinite, frequency >= EQLimits.frequency.lowerBound, frequency < rate * 0.5, hz > 0 else { return 0 }
        let f0 = min(frequency, EQLimits.frequency.upperBound), g = EQLimits.clamp(gain, EQLimits.gain), qq = effectiveQ
        if kind.usesGain && g == 0 { return 0 }
        if kind == .tilt && flatTilt {
            return sections(rate: rate, design: design).reduce(0) { $0 + $1.db(hz: hz, rate: rate) }
        }
        switch design {
        case .classic where activeCut == nil:
            return sections(rate: rate, design: .classic).reduce(0) { $0 + $1.db(hz: min(hz, rate * 0.4999), rate: rate) }
        case .autoEq where [.peak, .lowShelf, .highShelf].contains(kind) && f0 < FilterDesign.autoEqRate * 0.5:
            guard let c = FilterDesign.rbj(kind, hz: f0, gain: g, q: qq, rate: FilterDesign.autoEqRate) else { return 0 }
            return c.db(hz: min(hz, FilterDesign.autoEqRate * 0.4999), rate: FilterDesign.autoEqRate)
        default:
            let o = hz / f0
            func db(_ power: Double) -> Double { 10 * log10(max(1e-30, power)) }
            switch kind {
            case .peak, .lowShelf, .highShelf: return db(FilterDesign.analog(kind, gain: g, q: qq)!.power(o))
            case .bandPass, .notch: return db(FilterDesign.analog(kind, gain: 0, q: qq)!.power(o))
            case .tilt:
                let G = pow(10, g / 20)
                return db(G * (o * o + 1 / G) / (o * o + G))
            case .lowPass, .highPass:
                if activeCut == .brickwall {
                    // FIR target: the analog finite-transition magnitude, not the bilinear-warped IIR.
                    return sections(rate: rate, design: design).reduce(0) { $0 + $1.db(hz: min(hz, rate * 0.4999), rate: rate) }
                }
                if activeCut == .fractional, let fs = fractionalSlope, FilterDesign.fractionalSlopeRange.contains(fs) {
                    let p = pow(o, 2 * fs / 6)               // fractional-order Butterworth magnitude
                    return db(kind == .lowPass ? 1 / (1 + p) : p / (1 + p))
                }
                let order = EQLimits.order(slope)
                if order == 2 { return db(FilterDesign.analog(kind, gain: 0, q: qq)!.power(o)) }
                let p = pow(o, Double(2 * order))
                return db(kind == .lowPass ? 1 / (1 + p) : p / (1 + p))
            }
        }
    }

    /// Per-band preview, not a measurement of the downstream effects or windowed FIR.
    func cutPreview(rate: Double, design: EQDesign, phase: EQPhase) -> String {
        guard enabled else { return "Band bypassed" }
        let stages = sections(rate: rate, design: design)
        if activeCut != nil, cutDesignResult(rate: rate, design: design) == nil {
            return activeCut == .brickwall ? "Brickwall unavailable here: its stopband would pass Nyquist or 5 Hz" : "Fractional slope unavailable here: it would stray over 1.5 dB from the ideal slope at this frequency and rate; use FIR or an integer slope"
        }
        guard kind.usesSlope, activeCut != nil || stages.count == sectionCount, stages.allSatisfy(\.isStable) else {
            return "Cut unavailable at this sample rate"
        }
        let direction = kind == .lowPass ? 1.0 : -1.0
        let limit = kind == .lowPass ? rate * 0.499 : 1.0
        let span = min(6, direction * log2(limit / frequency))
        guard span > 0.01 else { return "Not enough bandwidth to measure this transition" }
        func level(_ oct: Double) -> Double {
            let f = frequency * exp2(direction * oct)
            if phase != .minimum { return targetDB(hz: f, rate: rate, design: design) }
            return stages.reduce(0) { $0 + $1.db(hz: f, rate: rate) }
        }
        let end = min(2, span), start = end / 2
        let slopeDB = (level(start) - level(end)) / (end - start)
        var lo = 0.0, hi = span
        let reaches = level(hi) <= -60
        if reaches {
            for _ in 0..<14 {
                let mid = (lo + hi) / 2
                if level(mid) <= -60 { hi = mid } else { lo = mid }
            }
        }
        let transition = reaches ? String(format: "−60 dB at %.1f Hz", frequency * exp2(direction * hi)) : "−60 dB not reached in scan"
        var tag = ""
        if let r = cutDesignResult(rate: rate, design: design) {
            if let range = r.rangeOctaves { tag = String(format: " · fractional %.1f dB/oct target, holds ≈%.0f oct", fractionalSlope ?? 0, range) }
            if let edge = r.stopbandHz { tag = String(format: " · finite wall: stopband ≥%.0f dB beyond %.1f Hz", FilterDesign.brickwallStopband, edge) }
        }
        return (phase == .minimum ? "IIR response" : "FIR target") + tag + String(format: " · %.1f dB/oct (%.2f–%.2f oct) · %.1f dB at %.1f Hz · ", slopeDB, start, end, level(end), frequency * exp2(direction * end)) + transition
    }

    /// Second-order (or first-order) sections this band contributes.
    func supportsCut(_ type: EQCutKind, slope: Double?, rate: Double, design: EQDesign) -> Bool {
        guard frequency.isFinite, frequency >= EQLimits.frequency.lowerBound, frequency < rate / 2 else { return false }
        var candidate = self
        candidate.enabled = true; candidate.cutDesign = type; candidate.fractionalSlope = slope
        return candidate.cutDesignResult(rate: rate, design: design) != nil
    }

    var sectionCount: Int {
        if kind == .tilt && flatTilt { return FilterDesign.flatTiltCount }
        guard kind.usesSlope else { return 1 }
        switch activeCut {
        case .fractional?: return FilterDesign.fractionalSectionBound(slope: fractionalSlope ?? 0)
        case .brickwall?: return FilterDesign.brickwallSections
        case nil: return (EQLimits.order(slope) + 1) / 2
        }
    }

    /// The opt-in cut that applies (only on LP/HP, and only when its parameters are valid).
    var activeCut: EQCutKind? {
        guard kind.usesSlope, let cut = cutDesign else { return nil }
        if cut == .fractional { return fractionalSlope.map { FilterDesign.fractionalSlopeRange.contains($0) } == true ? cut : nil }
        return cut
    }

    /// Cut design at `rate`, or nil when unsupported there (never a partial cascade).
    func cutDesignResult(rate: Double, design: EQDesign) -> EQCutDesign? {
        guard enabled, frequency.isFinite, frequency >= EQLimits.frequency.lowerBound, frequency < rate * 0.5 else { return nil }
        let hz = min(frequency, EQLimits.frequency.upperBound)
        switch activeCut {
        case .fractional?: return FilterDesign.fractionalCut(kind, hz: hz, slope: fractionalSlope ?? 0, rate: rate, design: design)
        case .brickwall?: return FilterDesign.brickwall(kind, hz: hz, rate: rate)
        case nil: return nil
        }
    }

    func sections(rate: Double, design: EQDesign) -> [EQCoefficients] {
        guard enabled, frequency.isFinite, frequency >= EQLimits.frequency.lowerBound, frequency < rate * 0.5 else { return [] }
        let hz = min(frequency, EQLimits.frequency.upperBound), g = EQLimits.clamp(gain, EQLimits.gain), qq = effectiveQ
        switch kind {
        case .peak, .lowShelf, .highShelf:
            guard g != 0 else { return [] }
            return FilterDesign.section(kind, hz: hz, gain: g, q: qq, rate: rate, design: design).map { [$0] } ?? []
        case .bandPass, .notch:
            return FilterDesign.section(kind, hz: hz, gain: 0, q: qq, rate: rate, design: design).map { [$0] } ?? []
        case .tilt:
            if flatTilt { return FilterDesign.flatTilt(pivot: hz, gain: g, rate: rate) }
            return FilterDesign.tilt(pivot: hz, gain: g, rate: rate).map { [$0] } ?? []
        case .lowPass, .highPass:
            if activeCut != nil { return cutDesignResult(rate: rate, design: design)?.stages ?? [] }
            let order = EQLimits.order(slope)
            if order == 2 { return FilterDesign.section(kind, hz: hz, gain: 0, q: qq, rate: rate, design: design).map { [$0] } ?? [] }
            let shape = FilterDesign.butterworth(order: order)
            var out = shape.qs.compactMap { FilterDesign.section(kind, hz: hz, gain: 0, q: $0, rate: rate, design: design) }
            if shape.firstOrder, let first = kind == .lowPass ? FilterDesign.firstOrderLowPass(hz: hz, rate: rate) : FilterDesign.firstOrderHighPass(hz: hz, rate: rate) {
                out.append(first)
            }
            return out
        }
    }
}

enum EQLimits {
    static let frequency = 10.0...24_000.0
    static let gain = -24.0...24.0
    static let preamp = -60.0...24.0
    static let q = 0.05...30.0
    static let slopes = [6, 12, 18, 24, 36, 48, 96]
    /// Opt-in fractional LP/HP slopes offered in the picker (dB/oct); distinct from `slopes`.
    static let fractionalSlopes: [Double] = [9, 15, 21, 30, 42, 72]
    /// Most simultaneously active dynamic bands (all channels) the engine will prepare.
    static let maxDynamicBands = 128

    static func order(_ slope: Int) -> Int { slope == 96 ? 16 : max(1, min(8, slope / 6)) }

    static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double = 0) -> Double {
        min(range.upperBound, max(range.lowerBound, value.isFinite ? value : fallback))
    }

    static func rateIsValid(_ rate: Double) -> Bool {
        rate.isFinite && (1_000...1_000_000).contains(rate)
    }
}

struct EQChannelSettings: Codable, Equatable {
    static let basicFrequencies: [Double] = [120, 1_000, 6_000]
    static let tenFrequencies: [Double] = [31.25, 62.5, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
    var mode: EQMode = .basic
    var preamp: Double = 0
    var basic = [Double](repeating: 0, count: 3)
    var customCenters: [Double]?
    var centers: [Double] { customCenters ?? Self.tenFrequencies }
    var sliderOrder: [Int] { centers.indices.sorted { centers[$0] < centers[$1] } }
    var tenBand = [Double](repeating: 0, count: 10)
    var expert: [EQBand] = []
    var design: EQDesign = .matched

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(EQMode.self, forKey: .mode) ?? .basic
        preamp = try c.decodeIfPresent(Double.self, forKey: .preamp) ?? 0
        basic = try c.decodeIfPresent([Double].self, forKey: .basic) ?? [0, 0, 0]
        if let values = try c.decodeIfPresent([Double].self, forKey:.customCenters), values.count == 10,
           values.allSatisfy({ EQLimits.frequency.contains($0) }) { customCenters = values }
        tenBand = try c.decodeIfPresent([Double].self, forKey: .tenBand) ?? [Double](repeating: 0, count: 10)
        expert = try c.decodeIfPresent([EQBand].self, forKey: .expert) ?? []
        // Settings saved before design modes existed keep their exact (bilinear) sound.
        design = try c.decodeIfPresent(EQDesign.self, forKey: .design) ?? .classic
    }

    func fixedGain(_ index: Int, mode: EQMode) -> Double {
        let values = mode == .basic ? basic : tenBand
        return values.indices.contains(index) ? EQLimits.clamp(values[index], EQLimits.gain) : 0
    }

    mutating func setFixedGain(_ value: Double, at index: Int, mode: EQMode) {
        if mode == .basic {
            if basic.count != 3 { basic = (0..<3).map { fixedGain($0, mode: mode) } }
            basic[index] = value
        } else {
            if tenBand.count != 10 { tenBand = (0..<10).map { fixedGain($0, mode: mode) } }
            tenBand[index] = value
        }
    }

    /// This channel's settings restricted to one side of the M/S matrix (stereo bands apply to both).
    func routed(_ part: EQRouting) -> EQChannelSettings {
        guard mode == .expert else { return self }
        var copy = self
        copy.expert = expert.filter { $0.routing == .stereo || $0.routing == part }
        return copy
    }

    /// Left/right targets or parallel groups: the ordered matrix engine. Wins over the legacy M/S path.
    var usesOrderedRouting: Bool { mode == .expert && expert.contains { $0.enabled && ($0.routing == .left || $0.routing == .right || $0.group != nil) } }
    var usesMidSide: Bool { mode == .expert && !usesOrderedRouting && expert.contains { $0.enabled && $0.routing != .stereo } }

    /// Every mode expressed as parametric bands.
    var effectiveBands: [EQBand] {
        switch mode {
        case .basic:
            let kinds: [EQFilterKind] = [.lowShelf, .peak, .highShelf]
            return Self.basicFrequencies.indices.map { EQBand(kind: kinds[$0], frequency: Self.basicFrequencies[$0], gain: fixedGain($0, mode: .basic), q: $0 == 1 ? 0.9 : 0.707) }
        case .tenBand:
            return Self.tenFrequencies.indices.map { EQBand(kind: .peak, frequency: centers[$0], gain: fixedGain($0, mode: .tenBand), q: 1.414) }
        case .expert: return expert
        }
    }

    /// The same bands with every boost-mode dynamic band at the top of its range (cut-mode bands never exceed their
    /// static gain). Used to size headroom: bands that overlap or share a routed chain add up in the response.
    var worstCaseDynamic: EQChannelSettings {
        var copy = self
        guard mode == .expert else { return copy }
        for i in copy.expert.indices where copy.expert[i].isDynamic && copy.expert[i].dynamics.boost {
            let d = copy.expert[i].dynamics
            copy.expert[i].gain = EQLimits.clamp(copy.expert[i].gain + EQLimits.clamp(d.range, EQDynamics.rangeRange, fallback: 0), EQLimits.gain)
        }
        return copy
    }

    /// Target magnitude (dB, preamp excluded) on the given frequencies.
    func targetDB(_ frequencies: [Double], rate: Double, includeDynamic: Bool = false) -> [Double] {
        let bands = effectiveBands.filter { $0.enabled && (includeDynamic || !$0.isDynamic) }
        // Prepare multi-section responses once per grid, never once per FFT bin.
        var values = Array(repeating: 0.0, count: frequencies.count)
        for b in bands {
            if (b.kind == .tilt && b.flatTilt) || b.activeCut == .brickwall {
                let stages = b.sections(rate: rate, design: design)
                for i in frequencies.indices where frequencies[i] > 0 {
                    let hz = b.kind == .tilt ? frequencies[i] : min(frequencies[i], rate * 0.4999)
                    values[i] += stages.reduce(0) { $0 + $1.db(hz: hz, rate: rate) }
                }
            } else {
                if b.activeCut == .fractional && b.cutDesignResult(rate: rate, design: design) == nil { continue }
                for i in frequencies.indices { values[i] += b.targetDB(hz: frequencies[i], rate: rate, design: design) }
            }
        }
        return values
    }

    var sectionCount: Int {
        switch mode {
        case .basic: return 3
        case .tenBand: return 10
        case .expert: return expert.reduce(0) { $0 + $1.sectionCount }
        }
    }

    func coefficients(rate: Double, includeDynamic: Bool = false) -> [EQCoefficients] {
        switch mode {
        case .basic:
            let kinds: [EQFilterKind] = [.lowShelf, .peak, .highShelf]
            return Self.basicFrequencies.enumerated().flatMap { i, hz in
                EQBand(kind: kinds[i], frequency: hz, gain: fixedGain(i, mode: .basic), q: i == 1 ? 0.9 : 0.707).sections(rate: rate, design: design)
            }
        case .tenBand:
            return centers.enumerated().flatMap { i, hz in
                EQBand(kind: .peak, frequency: hz, gain: fixedGain(i, mode: .tenBand), q: 1.414).sections(rate: rate, design: design)
            }
        case .expert:
            return expert.filter { includeDynamic || !$0.isDynamic }.flatMap { $0.sections(rate: rate, design: design) }
        }
    }

    /// Equalizer APO / AutoEq parametric text for this channel.
    func apoText() -> String {
        var lines = ["Preamp: \(Self.number(preamp)) dB"]
        let bands: [EQBand]
        switch mode {
        case .basic:
            let kinds: [EQFilterKind] = [.lowShelf, .peak, .highShelf]
            bands = Self.basicFrequencies.indices.map { EQBand(kind: kinds[$0], frequency: Self.basicFrequencies[$0], gain: fixedGain($0, mode: .basic), q: $0 == 1 ? 0.9 : 0.707) }
        case .tenBand:
            bands = Self.tenFrequencies.indices.map { EQBand(kind: .peak, frequency: centers[$0], gain: fixedGain($0, mode: .tenBand), q: 1.414) }
        case .expert: bands = expert
        }
        var n = 0
        for b in bands {
            if b.routing != .stereo {
                lines.append("# \(b.routing.label)-only \(b.kind.label) at \(Self.number(b.frequency)) Hz has no Equalizer APO equivalent")
                continue
            }
            let state = b.enabled ? "ON" : "OFF"
            let fc = "Fc \(Self.number(b.frequency)) Hz"
            switch b.kind {
            case .peak, .lowShelf, .highShelf:
                n += 1; lines.append("Filter \(n): \(state) \(b.kind.rawValue) \(fc) Gain \(Self.number(b.gain)) dB Q \(Self.number(b.effectiveQ))")
            case .bandPass, .notch:
                n += 1; lines.append("Filter \(n): \(state) \(b.kind.rawValue) \(fc) Q \(Self.number(b.q))")
            case .lowPass, .highPass:
                if b.activeCut != nil {
                    lines.append("# Advanced cut at \(Self.number(b.frequency)) Hz has no Equalizer APO equivalent")
                } else if b.slope == 12 {
                    n += 1; lines.append("Filter \(n): \(state) \(b.kind.rawValue)Q \(fc) Q \(Self.number(b.q))")
                } else {
                    lines.append("# \(b.kind.label) \(b.slope) dB/oct at \(Self.number(b.frequency)) Hz has no Equalizer APO equivalent")
                }
            case .tilt:
                lines.append("# Tilt \(Self.number(b.gain)) dB around \(Self.number(b.frequency)) Hz has no Equalizer APO equivalent")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func number(_ v: Double) -> String { v.formatted(.number.grouping(.never).precision(.fractionLength(0...3)).locale(Locale(identifier: "en_US_POSIX"))) }
}

struct EQAnalysis: Equatable {
    /// Highest point of the response (preamp included), dB.
    var peak = 0.0
    /// Pink-weighted (equal energy per octave, 20 Hz–20 kHz) average gain, dB.
    var average = 0.0
    /// Gain the processor adds on top of the preamp (auto headroom or level match), dB.
    var offset = 0.0
    /// Part of `peak` that only exists when dynamic boost bands are fully open (worst case, all bands at once), dB.
    var dynamicReserve = 0.0
}

struct EQState: Codable, Equatable {
    var enabled = true
    private(set) var separated = false
    var left = EQChannelSettings()
    var right: EQChannelSettings?
    /// Lower the output so the highest EQ boost never exceeds 0 dBFS.
    var autoHeadroom = true
    /// Compensate the EQ's average loudness so A/B and bypass compare at equal level.
    var levelMatch = false
    var phase: EQPhase = .minimum
    var labLength: Int?
    var labWindow: String?
    static let labLengths = [1024,2048,4096,8192,16384,32768]
    /// Shortest lab FIR (seconds of impulse) per window that keeps the reference EQ (100 Hz +6 dB Q1, 3 kHz −6 dB Q4,
    /// 30 Hz 24 dB/oct HP) within 0.5 dB above 40 Hz. Measured by Tests/DSP/PhaseLabTests.swift at 48 and 96 kHz: the error
    /// depends only on duration, and all windows cross 0.5 dB between 85 ms (0.52–0.75 dB) and 171 ms (0.11–0.20 dB).
    static let labMinimumSeconds: [String: Double] = ["original": 0.17, "hann": 0.17, "blackman": 0.17, "kaiser": 0.17]
    /// Reference pre-ringing (energy before the main peak, dB of total) measured with the reference EQ at 48 kHz.
    static let labPreRingDB = -22.7
    static func labSupported(length: Int, window: String?, rate: Double) -> Bool {
        guard rate > 0, let minimum = labMinimumSeconds[window ?? "original"] else { return false }
        return Double(length) / rate >= minimum
    }
    func effectiveLength(_ rate:Double) -> Int {
        guard phase != .minimum, let n = labLength, Self.labLengths.contains(n),
              Double(n/2+EQPhase.block)<=rate*0.5, Self.labSupported(length:n, window:labWindow, rate:rate) else { return phase.taps(rate:rate) }
        return n
    }
    /// Profile intensity in percent (0…150). 100 = the saved curve exactly. Stored gains are never rewritten: the scale is
    /// applied to a copy when the processing chains are computed, so it cannot compound.
    var intensity: Double = 100
    /// Also scale dynamic-band range with the intensity.
    var intensityRange = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intensity = (try c.decodeIfPresent(Double.self, forKey: .intensity)).map { $0.isFinite ? min(150, max(0, $0)) : 100 } ?? 100
        intensityRange = try c.decodeIfPresent(Bool.self, forKey: .intensityRange) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        separated = try c.decodeIfPresent(Bool.self, forKey: .separated) ?? false
        left = try c.decodeIfPresent(EQChannelSettings.self, forKey: .left) ?? EQChannelSettings()
        right = try c.decodeIfPresent(EQChannelSettings.self, forKey: .right)
        autoHeadroom = try c.decodeIfPresent(Bool.self, forKey: .autoHeadroom) ?? true
        levelMatch = try c.decodeIfPresent(Bool.self, forKey: .levelMatch) ?? false
        phase = try c.decodeIfPresent(EQPhase.self, forKey: .phase) ?? .minimum
        labLength = try c.decodeIfPresent(Int.self,forKey:.labLength)
        labWindow = try c.decodeIfPresent(String.self,forKey:.labWindow)
    }

    /// First split mirrors the linked settings. Relinking uses L and retains R for later.


    mutating func setSeparated(_ value: Bool) {
        if value && right == nil { right = left }
        separated = value
    }

    subscript(channel: EQChannel) -> EQChannelSettings {
        get { separated && channel == .right ? (right ?? left) : left }
        set {
            if separated && channel == .right { right = newValue }
            else { left = newValue }
        }
    }

    /// Linked channels with at least one mid- or side-only band: processing runs in the M/S domain.
    var midSide: Bool { !separated && left.usesMidSide }
    /// T14: linked chain run as an ordered L/R/M/S sequence with optional parallel groups.
    var orderedRouting: Bool { !separated && left.usesOrderedRouting }

    /// Visible reason the routing cannot be rendered faithfully, or nil. Unsupported mixes are rejected, never
    /// silently routed: separated channels, dynamic bands that are routed to L/R/M/S inside the ordered engine or
    /// grouped, and group ids that are not adjacent.
    var routingRejection: String? {
        guard enabled else { return nil }
        let chans = [left] + (separated ? [self[.right]] : [])
        if separated, chans.contains(where: { $0.usesOrderedRouting }) {
            return "Left/Right routing and parallel groups need linked channels. The previous settings were kept."
        }
        guard orderedRouting else { return nil }
        let bands = left.expert.filter { $0.enabled }
        if bands.contains(where: { $0.isDynamic && ($0.group != nil || $0.routing != .stereo) }) {
            return "Dynamic bands cannot be routed or grouped alongside Left/Right routing or parallel groups. The previous settings were kept."
        }
        var seen = Set<Int>(), last: Int?
        for g in bands.map(\.group) {
            if let g, g != last, !seen.insert(g).inserted { return "Parallel group \(g) is not contiguous: its bands must be adjacent. The previous settings were kept." }
            last = g
        }
        if EQRoutePlan.opCount(bands.filter { !$0.isDynamic }) > EQRoutePlan.maxOps { return "Routing chain too long. The previous settings were kept." }
        return nil
    }

    /// The two processing chains: (L, R), or (Mid, Side) when `midSide`.
    var chains: (EQChannelSettings, EQChannelSettings) {
        let l = scaled(left)
        if midSide { return (l.routed(.mid), l.routed(.side)) }
        // Routing only applies to linked channels; separated L/R treats every band as stereo.
        return (l, separated ? scaled(self[.right]) : l)
    }

    /// `settings` with `intensity` applied (identity at 100%). Saved settings are the baseline; this never mutates them.
    func scaled(_ settings: EQChannelSettings) -> EQChannelSettings {
        guard intensity != 100 else { return settings }
        var s = CurveEditor.scaledSettings(settings, percent: intensity, dynamicRange: intensityRange)
        let k = min(150, max(0, intensity)) / 100
        s.basic = settings.basic.map { EQLimits.clamp($0 * k, EQLimits.gain) }
        s.tenBand = settings.tenBand.map { EQLimits.clamp($0 * k, EQLimits.gain) }
        return s
    }

    /// Dynamic units the processor needs: linked bands count once, split L/R bands count per side. With `rate` nil,
    /// bands above Nyquist still count (rate independent, conservative).
    func activeDynamicBands(rate: Double? = nil) -> [(band: EQBand, channels: Int, design: EQDesign, side: Int)] {
        guard enabled else { return [] }
        let limit = rate.map { $0 * 0.5 } ?? .infinity
        var list: [(band: EQBand, channels: Int, design: EQDesign, side: Int)] = []
        let l = scaled(left), r = scaled(self[.right]), ms = midSide
        if l.mode == .expert {
            for band in l.expert where band.isDynamic && band.frequency < limit {
                list.append((band, ms ? (band.routing == .mid ? 1 : band.routing == .side ? 2 : 3) : (separated ? 1 : 3), l.design, 0))
            }
        }
        if separated && r.mode == .expert {
            for band in r.expert where band.isDynamic && band.frequency < limit { list.append((band, 2, r.design, 1)) }
        }
        return list
    }

    /// Visible reason the dynamic bands cannot be run safely, or nil.
    var dynamicRejection: String? {
        if let r = routingRejection { return r }
        let n = activeDynamicBands().count
        return n > EQLimits.maxDynamicBands ? "Too many dynamic bands: \(n) active, at most \(EQLimits.maxDynamicBands) are supported. The previous settings were kept." : nil
    }

    /// Section capacity the realtime processor needs for this state.
    var bandCapacity: Int { max(left.sectionCount, right?.sectionCount ?? 0, 10, orderedRouting ? EQRoutePlan.opCount(left.expert.filter { $0.enabled && !$0.isDynamic }) : 0) }

    /// Parses an AutoEq Equalizer APO parametric profile into a linked, enabled Expert EQ.
    static func parse(_ text: String) throws -> EQState {
        var state = EQState()
        try state.importAutoEQ(text, channel: .left)
        return state
    }

    /// Changes only the selected channel (both channels if linked) after full validation.
    mutating func importAutoEQ(_ text: String, channel: EQChannel) throws {
        let (preamp, bands) = try EQAutoEQ.parse(text)
        var next = self
        var settings = next[channel]
        settings.preamp = preamp
        settings.expert = bands
        settings.mode = .expert
        settings.design = .autoEq
        next[channel] = settings
        next.enabled = true
        if let reason = next.dynamicRejection { throw EQAutoEQ.ImportError.unsafe(reason) }
        self = next
    }

    static let analysisGrid: [Double] = (0...240).map { 20 * pow(1_000, Double($0) / 240) }

    func analysis(rate: Double) -> EQAnalysis {
        guard enabled, EQLimits.rateIsValid(rate) else { return EQAnalysis() }
        let channels = midSide ? [chains.0, chains.1] : separated ? [chains.0, chains.1] : [chains.0]
        // Nominal response (dynamic bands at their static gain): average for level matching and the static peak.
        // Worst case (boost-mode dynamic bands fully open together): peak for headroom.
        var nominalPeak = -Double.infinity, worstPeak = -Double.infinity, power = 0.0
        let grid = Self.analysisGrid.filter { $0 < rate * 0.5 }
        let ordered = orderedRouting
        func response(_ settings: EQChannelSettings) -> [Double] {
            if ordered { return EQRoutePlan.normDB(settings, grid: grid, rate: rate, linear: phase != .minimum, includeDynamic: true) }
            if phase == .minimum {
                let sections = settings.coefficients(rate: rate, includeDynamic: true)
                return grid.map { hz in sections.reduce(0) { $0 + $1.db(hz: hz, rate: rate) } }
            }
            return settings.targetDB(grid, rate: rate, includeDynamic: true)
        }
        for settings in channels {
            let pre = EQLimits.clamp(settings.preamp, EQLimits.preamp)
            var sum = 0.0, count = 0.0
            let nominal = response(settings)
            for r in nominal { nominalPeak = max(nominalPeak, pre + r); sum += pow(10, (pre + r) / 10); count += 1 }
            let worst = settings.worstCaseDynamic
            for r in (worst == settings ? nominal : response(worst)) { worstPeak = max(worstPeak, pre + r) }
            power += count > 0 ? sum / count : 1
        }
        var result = EQAnalysis(peak: worstPeak.isFinite ? worstPeak : 0, average: 10 * log10(max(1e-30, power / Double(channels.count))))
        result.dynamicReserve = nominalPeak.isFinite ? max(0, worstPeak - nominalPeak) : 0
        if levelMatch {
            result.offset = -result.average
            // Dynamic boost bands can open by up to `dynamicReserve` above the nominal response that the average sees.
            // Level match must not lift the program into that headroom: without boost bands the offset is exactly
            // −average (legacy); with them the reserve is subtracted, and with Auto headroom on the output is also
            // held to the worst-case 0 dBFS bound, as in plain headroom mode.
            if result.dynamicReserve > 0 {
                result.offset -= result.dynamicReserve
                if autoHeadroom { result.offset = min(result.offset, -max(0, result.peak)) }
            }
        } else if autoHeadroom { result.offset = -max(0, result.peak) }
        return result
    }
}

enum EQAutoEQ {
    enum ImportError: LocalizedError {
        case empty, tooLarge, line(Int, String), unsafe(String)

        var errorDescription: String? {
            switch self {
            case .empty: return "No AutoEQ preamp or parametric filters found."
            case .tooLarge: return "AutoEQ text exceeds the 64 KB import limit."
            case let .line(number, reason): return "Line \(number): \(reason)"
            case let .unsafe(reason): return reason
            }
        }
    }

    static func parse(_ text: String) throws -> (Double, [EQBand]) {
        guard text.utf8.count <= 65_536 else { throw ImportError.tooLarge }
        let body = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
        var preamp: Double?
        var bands: [EQBand] = []
        var numbers = Set<Int>()
        for (i, raw) in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = raw.prefix(while: { $0 != "#" }).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            func error(_ message: String) -> ImportError { .line(i + 1, message) }
            let fields = line.replacingOccurrences(of: ":", with: " : ").split(whereSeparator: \.isWhitespace).map { $0.uppercased() }
            if fields.first == "PREAMP" {
                guard preamp == nil else { throw error("Duplicate preamp.") }
                guard fields.count == 4, fields[1] == ":", fields[3] == "DB", let value = Double(fields[2]), EQLimits.preamp.contains(value) else {
                    throw error("Expected Preamp: −60 to +24 dB.")
                }
                preamp = value
                continue
            }
            guard fields.first == "FILTER" else { throw error("Use Equalizer APO parametric text (PK, LSC, HSC, LP, HP, BP, NO), not GraphicEQ or a multi-channel config.") }
            // Filter [N]: ON|OFF TYPE Fc <hz> Hz [Gain <db> dB] [Q <q>]
            var k = 1
            if k < fields.count, let number = Int(fields[k]) {
                guard number > 0, numbers.insert(number).inserted else { throw error("Duplicate filter number.") }
                k += 1
            }
            let syntax = "Expected Filter N: ON/OFF PK/LSC/HSC/LP/HP/BP/NO Fc … Hz [Gain … dB] [Q …]"
            guard k + 2 < fields.count, fields[k] == ":", fields[k + 1] == "ON" || fields[k + 1] == "OFF" else { throw error(syntax) }
            let on = fields[k + 1] == "ON"
            var code = fields[k + 2]
            var defaultQ: Double? = nil
            switch code {
            case "LP", "HP": defaultQ = 0.7071
            case "LPQ", "HPQ": code.removeLast()
            case "LS", "HS": code += "C"; defaultQ = 0.7071
            case "BP", "NO": defaultQ = 0.7071
            default: break
            }
            guard let kind = EQFilterKind(rawValue: code), kind != .tilt else { throw error(syntax) }
            var values: [String: Double] = [:]
            var j = k + 3
            while j < fields.count {
                let key = fields[j]
                guard ["FC", "GAIN", "Q", "BW"].contains(key), j + 1 < fields.count, values[key] == nil else { throw error(syntax) }
                guard let v = Double(fields[j + 1]) else { throw error(syntax) }
                values[key] = v
                j += 2
                if key == "FC" { guard j < fields.count, fields[j] == "HZ" else { throw error(syntax) }; j += 1 }
                if key == "GAIN" { guard j < fields.count, fields[j] == "DB" else { throw error(syntax) }; j += 1 }
                if key == "BW" { guard j < fields.count, fields[j] == "OCT" else { throw error(syntax) }; j += 1 }
            }
            if let bw = values["BW"], values["Q"] == nil { values["Q"] = 0.5 / sinh(log(2.0) / 2 * bw) }
            guard let frequency = values["FC"] else { throw error(syntax) }
            if kind.usesGain && values["GAIN"] == nil { throw error(syntax) }
            guard let q = values["Q"] ?? defaultQ else { throw error(syntax) }
            let gain = values["GAIN"] ?? 0
            guard EQLimits.frequency.contains(frequency), EQLimits.gain.contains(gain), EQLimits.q.contains(q) else {
                throw error("Limits: 10–24,000 Hz, ±24 dB gain, Q 0.05–30.")
            }
            bands.append(EQBand(kind: kind, frequency: frequency, gain: gain, q: q, enabled: on))
        }
        guard preamp != nil || !bands.isEmpty else { throw ImportError.empty }
        return (preamp ?? 0, bands)
    }
}

// MARK: - Routing editing model

extension EQState {
    /// Groups or ungroups bands in the linked Expert left chain as one atomic edit.
    /// Returns nil on success, or a visible rejection message leaving `self` unchanged.
    @discardableResult
    mutating func setParallelGroup(ids: Set<UUID>, grouped: Bool) -> String? {
        guard !separated else {
            return "Left/Right routing and parallel groups need linked channels. The previous settings were kept."
        }
        guard left.mode == .expert else {
            return "Parallel groups require Expert mode. The previous settings were kept."
        }
        let bands = left.expert
        var indexByID: [UUID: Int] = [:]
        indexByID.reserveCapacity(bands.count)
        for (i, band) in bands.enumerated() {
            guard indexByID.updateValue(i, forKey: band.id) == nil else {
                return "Duplicate band identifiers found. The previous settings were kept."
            }
        }
        guard !ids.isEmpty else {
            return grouped
                ? "Select at least 2 adjacent bands to create a parallel group. The previous settings were kept."
                : "Select at least one band to ungroup. The previous settings were kept."
        }
        var selectedIndices: [Int] = []
        selectedIndices.reserveCapacity(ids.count)
        for id in ids {
            guard let index = indexByID[id] else {
                return "Selected bands were not found in the linked Expert chain. The previous settings were kept."
            }
            selectedIndices.append(index)
        }
        selectedIndices.sort()

        var next = self
        if grouped {
            guard selectedIndices.count >= 2,
                  let first = selectedIndices.first,
                  let last = selectedIndices.last else {
                return "Select at least 2 adjacent bands to create a parallel group. The previous settings were kept."
            }
            guard last - first + 1 == selectedIndices.count else {
                return "Parallel group bands must be adjacent in the band list. The previous settings were kept."
            }
            let selectedSet = Set(selectedIndices)
            let touchedGroups = Set(selectedIndices.compactMap { bands[$0].group })
            if !touchedGroups.isEmpty {
                for i in bands.indices where !selectedSet.contains(i) {
                    if let g = bands[i].group, touchedGroups.contains(g) {
                        return "Cannot partially split parallel group \(g): select all bands in the group or ungroup it first. The previous settings were kept."
                    }
                }
            }
            if selectedIndices.contains(where: {
                let b = bands[$0]
                return b.isDynamic || (b.dynamics.enabled && [.peak, .lowShelf, .highShelf].contains(b.kind))
            }) {
                return "Dynamic bands cannot be routed or grouped alongside Left/Right routing or parallel groups. The previous settings were kept."
            }
            let usedOutside = Set(bands.indices.compactMap { selectedSet.contains($0) ? nil : bands[$0].group })
            let groupID: Int
            if let existing = touchedGroups.filter({ $0 > 0 && !usedOutside.contains($0) }).min() {
                groupID = existing
            } else {
                var candidate = 1
                while usedOutside.contains(candidate) { candidate += 1 }
                groupID = candidate
            }
            for i in selectedIndices {
                next.left.expert[i].group = groupID
            }
        } else {
            let touchedGroups = Set(selectedIndices.compactMap { bands[$0].group })
            if !touchedGroups.isEmpty {
                for i in next.left.expert.indices {
                    if let g = next.left.expert[i].group, touchedGroups.contains(g) {
                        next.left.expert[i].group = nil
                    }
                }
            }
        }

        // Enforce contiguity across all bands in the list (including disabled bands).
        var seenGroups = Set<Int>()
        var lastGroup: Int?
        for g in next.left.expert.map(\.group) {
            if let g, g != lastGroup, !seenGroups.insert(g).inserted {
                return "Parallel group \(g) is not contiguous: its bands must be adjacent. The previous settings were kept."
            }
            lastGroup = g
        }

        // Validate against EQState.routingRejection (even when EQ is bypassed).
        var validated = next
        validated.enabled = true
        if let reason = validated.routingRejection {
            return reason
        }

        self = next
        return nil
    }
}
