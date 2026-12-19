import Foundation

// MARK: - Filter design
//
// Three design laws for every second-order section:
//  • matched  – poles mapped by impulse invariance (z = e^{sT}) and the numerator solved so the
//               digital magnitude equals the analog prototype at DC, f0 and Nyquist
//               (M. Vicanek, "Matched Second Order Digital Filters", 2016). Removes the bilinear
//               "cramping" that narrows and distorts bands in the top octave at 44.1/48 kHz.
//  • classic  – RBJ Audio-EQ-Cookbook bilinear biquads at the device rate (Equalizer APO behaviour).
//  • autoEq   – reproduces the RBJ biquad *as fitted by AutoEq at 44.1 kHz* (AutoEq DEFAULT_FS = 44100)
//               on any device rate: the 44.1 kHz poles are carried over through the s-plane and the
//               numerator is matched to the 44.1 kHz response at DC, f0 and 20 kHz.
// First-order sections (6 dB/oct slopes, odd Butterworth orders, tilt) are always matched at DC and Nyquist.

enum EQDesign: String, Codable, CaseIterable {
    case matched, classic, autoEq

    var label: String {
        switch self {
        case .matched: return "Analog-matched"
        case .classic: return "Classic (Equalizer APO)"
        case .autoEq: return "AutoEq reference (44.1 kHz)"
        }
    }
}

struct EQCoefficients: Equatable {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0

    /// Response in dB at the angle encoded by (cos w, sin w, cos 2w, sin 2w).
    func db(c: Double, s: Double, c2: Double, s2: Double) -> Double {
        let nr = b0 + b1*c + b2*c2, ni = b1*s + b2*s2
        let dr = 1 + a1*c + a2*c2, di = a1*s + a2*s2
        return 10 * log10(max(1e-30, nr*nr + ni*ni) / max(1e-30, dr*dr + di*di))
    }

    func db(hz: Double, rate: Double) -> Double {
        let w = 2 * Double.pi * hz / rate
        return db(c: cos(w), s: sin(w), c2: cos(2*w), s2: sin(2*w))
    }

    var isStable: Bool {
        // Jury conditions for z^2 + a1 z + a2.
        [b0, b1, b2, a1, a2].allSatisfy(\.isFinite) && abs(a2) < 1 && abs(a1) < 1 + a2
    }
}

enum FilterDesign {
    /// Normalised analog second-order prototype N(s)/D(s), s in units of ω0. Coefficients are (s², s, 1).
    struct Analog {
        var n: (Double, Double, Double)
        var d: (Double, Double, Double)

        /// |H(jΩ)|² with Ω = f / f0.
        func power(_ omega: Double) -> Double {
            let o2 = omega * omega
            let nr = n.2 - n.0 * o2, ni = n.1 * omega
            let dr = d.2 - d.0 * o2, di = d.1 * omega
            return (nr*nr + ni*ni) / max(1e-300, dr*dr + di*di)
        }
    }

    static func analog(_ kind: EQFilterKind, gain db: Double, q: Double) -> Analog? {
        let a = pow(10, db / 40), r = sqrt(a)
        switch kind {
        case .peak: return Analog(n: (1, a/q, 1), d: (1, 1/(a*q), 1))
        case .lowShelf: return Analog(n: (a, a*r/q, a*a), d: (a, r/q, 1))
        case .highShelf: return Analog(n: (a*a, a*r/q, a), d: (1, r/q, a))
        case .lowPass: return Analog(n: (0, 0, 1), d: (1, 1/q, 1))
        case .highPass: return Analog(n: (1, 0, 0), d: (1, 1/q, 1))
        case .bandPass: return Analog(n: (0, 1/q, 0), d: (1, 1/q, 1))
        case .notch: return Analog(n: (1, 0, 1), d: (1, 1/q, 1))
        case .tilt: return nil
        }
    }

    // MARK: RBJ cookbook (bilinear)

    static func rbj(_ kind: EQFilterKind, hz: Double, gain db: Double, q: Double, rate: Double) -> EQCoefficients? {
        guard hz.isFinite, rate.isFinite, hz > 0, hz < rate * 0.5, q > 0 else { return nil }
        let w = 2 * Double.pi * hz / rate, c = cos(w), alpha = sin(w) / (2 * q), a = pow(10, db / 40)
        func n(_ b0: Double, _ b1: Double, _ b2: Double, _ a0: Double, _ a1: Double, _ a2: Double) -> EQCoefficients {
            EQCoefficients(b0: b0/a0, b1: b1/a0, b2: b2/a0, a1: a1/a0, a2: a2/a0)
        }
        switch kind {
        case .peak: return n(1 + alpha*a, -2*c, 1 - alpha*a, 1 + alpha/a, -2*c, 1 - alpha/a)
        case .lowShelf:
            let p = a + 1, m = a - 1, beta = 2 * sqrt(a) * alpha
            return n(a*(p - m*c + beta), 2*a*(m - p*c), a*(p - m*c - beta), p + m*c + beta, -2*(m + p*c), p + m*c - beta)
        case .highShelf:
            let p = a + 1, m = a - 1, beta = 2 * sqrt(a) * alpha
            return n(a*(p + m*c + beta), -2*a*(m + p*c), a*(p + m*c - beta), p - m*c + beta, 2*(m - p*c), p - m*c - beta)
        case .lowPass: return n((1 - c)/2, 1 - c, (1 - c)/2, 1 + alpha, -2*c, 1 - alpha)
        case .highPass: return n((1 + c)/2, -(1 + c), (1 + c)/2, 1 + alpha, -2*c, 1 - alpha)
        case .bandPass: return n(alpha, 0, -alpha, 1 + alpha, -2*c, 1 - alpha)
        case .notch: return n(1, -2*c, 1, 1 + alpha, -2*c, 1 - alpha)
        case .tilt: return nil
        }
    }

    // MARK: Magnitude matching

    private static func phi(_ w: Double) -> (Double, Double, Double) {
        let s = sin(w / 2), s2 = s * s
        return (1 - s2, s2, 4 * (1 - s2) * s2)
    }

    /// Denominator from s-plane poles (normalised rad/sample).
    private static func denominator(poles: [(re: Double, im: Double)]) -> (Double, Double)? {
        guard poles.count == 2 else { return nil }
        if poles[0].im != 0 {
            let r = exp(poles[0].re)
            return (-2 * r * cos(poles[0].im), r * r)
        }
        let z1 = exp(poles[0].re), z2 = exp(poles[1].re)
        return (-(z1 + z2), z1 * z2)
    }

    private static func poles(of d: (Double, Double, Double), scale w0: Double) -> [(re: Double, im: Double)]? {
        let (a, b, c) = d
        guard a > 0 else { return nil }
        let disc = b*b - 4*a*c
        if disc < 0 {
            let re = -b / (2*a) * w0, im = sqrt(-disc) / (2*a) * w0
            return [(re, im), (re, -im)]
        }
        let root = sqrt(disc)
        return [((-b + root) / (2*a) * w0, 0), ((-b - root) / (2*a) * w0, 0)]
    }

    /// Solves the numerator so |H|² hits `targets` (digital angle, power) exactly with the given poles.
    static func match(a1: Double, a2: Double, targets: [(w: Double, power: Double)]) -> EQCoefficients? {
        guard targets.count == 3 else { return nil }
        let A0 = (1 + a1 + a2) * (1 + a1 + a2), A1 = (1 - a1 + a2) * (1 - a1 + a2), A2 = -4 * a2
        var m = [[Double]](), rhs = [Double]()
        for t in targets {
            let p = phi(t.w)
            m.append([p.0, p.1, p.2])
            rhs.append(t.power * (A0*p.0 + A1*p.1 + A2*p.2))
        }
        guard let B = solve3(m, rhs) else { return nil }
        let B0 = B[0] < 0 && B[0] > -1e-12 ? 0 : B[0], B1 = B[1] < 0 && B[1] > -1e-12 ? 0 : B[1], B2 = B[2]
        guard B0 >= 0, B1 >= 0 else { return nil }
        let r0 = sqrt(B0), r1 = sqrt(B1), W = 0.5 * (r0 + r1), disc = W*W + B2
        guard disc >= 0 else { return nil }
        let b0 = 0.5 * (W + sqrt(disc))
        guard b0 > 1e-15 else { return nil }
        let coefficients = EQCoefficients(b0: b0, b1: 0.5 * (r0 - r1), b2: -B2 / (4 * b0), a1: a1, a2: a2)
        // Reject solutions whose implied |H|² went negative somewhere (no real factorisation exists).
        for t in targets {
            let got = coefficients.db(c: cos(t.w), s: sin(t.w), c2: cos(2*t.w), s2: sin(2*t.w))
            let want = 10 * log10(max(1e-30, t.power))
            if t.power > 1e-12 && abs(got - want) > 0.01 { return nil }
        }
        return coefficients.isStable ? coefficients : nil
    }

    private static func solve3(_ m: [[Double]], _ r: [Double]) -> [Double]? {
        var a = m, b = r
        for col in 0..<3 {
            guard let pivot = (col..<3).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[pivot][col]) > 1e-300 else { return nil }
            a.swapAt(col, pivot); b.swapAt(col, pivot)
            for row in 0..<3 where row != col {
                let f = a[row][col] / a[col][col]
                for k in col..<3 { a[row][k] -= f * a[col][k] }
                b[row] -= f * b[col]
            }
        }
        let x = (0..<3).map { b[$0] / a[$0][$0] }
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    static func matched(_ kind: EQFilterKind, hz: Double, gain db: Double, q: Double, rate: Double) -> EQCoefficients? {
        guard let proto = analog(kind, gain: db, q: q) else { return nil }
        var candidates: [EQCoefficients] = []
        if let direct = matchedDirect(kind, hz: hz, gain: db, q: q, rate: rate) { candidates.append(direct) }
        // Shelf/bell poles above Nyquist cannot be mapped. The opposite-gain design keeps its poles
        // where this one has zeros, so invert it: the inverse of a minimum-phase biquad is stable.
        if [.peak, .lowShelf, .highShelf].contains(kind), db != 0,
           let mirror = matchedDirect(kind, hz: hz, gain: -db, q: q, rate: rate), abs(mirror.b0) > 1e-12 {
            let inverse = EQCoefficients(b0: 1 / mirror.b0, b1: mirror.a1 / mirror.b0, b2: mirror.a2 / mirror.b0,
                                         a1: mirror.b1 / mirror.b0, a2: mirror.b2 / mirror.b0)
            if inverse.isStable { candidates.append(inverse) }
        }
        if let classic = rbj(kind, hz: hz, gain: db, q: q, rate: rate) { candidates.append(classic) }
        guard candidates.count > 1 else { return candidates.first }
        // No biquad fits every analog curve (resonant shelves, bells near Nyquist): keep the candidate
        // with the smallest worst-case error against the analog prototype over the audible band.
        let top = min(20_000, rate * 0.4999)
        let checks = (0...47).map { 20 * pow(top / 20, Double($0) / 47) } + [hz]
        func error(_ c: EQCoefficients) -> Double {
            checks.reduce(0) { worst, f in
                let want = max(-60, 10 * log10(max(1e-30, proto.power(f / hz))))
                return max(worst, abs(max(-60, c.db(hz: f, rate: rate)) - want))
            }
        }
        return candidates.min { error($0) < error($1) }
    }

    private static func matchedDirect(_ kind: EQFilterKind, hz: Double, gain db: Double, q: Double, rate: Double) -> EQCoefficients? {
        guard hz.isFinite, rate.isFinite, hz > 0, hz < rate * 0.5, q > 0, let proto = analog(kind, gain: db, q: q) else { return nil }
        let w0 = 2 * Double.pi * hz / rate
        guard let poles = poles(of: proto.d, scale: w0), let (a1, a2) = denominator(poles: poles) else { return nil }
        let nyquist = rate * 0.5 / hz
        switch kind {
        case .highPass:
            // Double zero at DC (true 12 dB/oct), gain matched at f0.
            let p = phi(w0), den = (1 + a1 + a2) * (1 + a1 + a2) * p.0 + (1 - a1 + a2) * (1 - a1 + a2) * p.1 - 4 * a2 * p.2
            let k = sqrt(proto.power(1) * den) / (4 * p.1)
            let c = EQCoefficients(b0: k, b1: -2*k, b2: k, a1: a1, a2: a2)
            return c.isStable ? c : nil
        case .notch:
            // Zeros on the unit circle at f0, unity DC gain.
            let k = (1 + a1 + a2) / (2 - 2 * cos(w0))
            let c = EQCoefficients(b0: k, b1: -2 * cos(w0) * k, b2: k, a1: a1, a2: a2)
            return c.isStable ? c : nil
        default:
            return match(a1: a1, a2: a2, targets: [(0, proto.power(0)), (w0, proto.power(1)), (.pi, proto.power(nyquist))])
        }
    }

    static let autoEqRate = 44_100.0

    /// RBJ biquad fitted at 44.1 kHz, reproduced at `rate`.
    static func autoEqReference(_ kind: EQFilterKind, hz: Double, gain db: Double, q: Double, rate: Double) -> EQCoefficients? {
        guard let reference = rbj(kind, hz: hz, gain: db, q: q, rate: autoEqRate) else { return nil }
        if abs(rate - autoEqRate) < 0.5 { return reference }
        let top = min(20_000, rate * 0.4999, autoEqRate * 0.4999)
        func targetDB(_ f: Double) -> Double { reference.db(hz: min(f, autoEqRate * 0.4999), rate: autoEqRate) }
        var candidates: [EQCoefficients] = []
        if let a = poleMatched(reference, kind, hz: hz, rate: rate, top: top) { candidates.append(a) }
        if let a = pairMapped(reference, rate: rate, hz: hz) { candidates.append(a) }
        if let a = rbj(kind, hz: hz, gain: db, q: q, rate: rate) { candidates.append(a) }
        if let a = matched(kind, hz: hz, gain: db, q: q, rate: rate) { candidates.append(a) }
        let checks = (0...63).map { 20 * pow(top / 20, Double($0) / 63) } + [hz]
        func error(_ c: EQCoefficients) -> Double {
            checks.reduce(0) { max($0, abs(max(-60, c.db(hz: $1, rate: rate)) - max(-60, targetDB($1)))) }
        }
        return candidates.min { error($0) < error($1) }
    }

    /// Maps one root of z² + c1 z + c2 by z → z^ratio (s-plane carry-over). Nil for roots on the negative axis.
    private static func mapRoots(_ c1: Double, _ c2: Double, ratio: Double) -> (Double, Double)? {
        let disc = c1 * c1 - 4 * c2
        if disc < 0 {
            let radius = sqrt(c2), angle = atan2(sqrt(-disc) / 2, -c1 / 2), r = pow(radius, ratio)
            return (-2 * r * cos(angle * ratio), r * r)
        }
        let z1 = (-c1 + sqrt(disc)) / 2, z2 = (-c1 - sqrt(disc)) / 2
        guard z1 > 0, z2 > 0 else { return nil }
        let m1 = pow(z1, ratio), m2 = pow(z2, ratio)
        return (-(m1 + m2), m1 * m2)
    }

    /// 44.1 kHz poles carried over, numerator matched to the 44.1 kHz response at DC, f0 and `top`.
    private static func poleMatched(_ reference: EQCoefficients, _ kind: EQFilterKind, hz: Double, rate: Double, top: Double) -> EQCoefficients? {
        guard hz < top * 0.98, let (a1, a2) = mapRoots(reference.a1, reference.a2, ratio: autoEqRate / rate) else { return nil }
        func power(_ f: Double) -> Double { pow(10, reference.db(hz: f, rate: autoEqRate) / 10) }
        let w = { (f: Double) in 2 * Double.pi * f / rate }
        return match(a1: a1, a2: a2, targets: [(0, power(0)), (w(hz), power(hz)), (w(top), power(top))])
    }

    /// Poles and zeros both carried over, gain fixed at DC (or at f0 when DC is a zero).
    private static func pairMapped(_ reference: EQCoefficients, rate: Double, hz: Double) -> EQCoefficients? {
        let ratio = autoEqRate / rate
        guard abs(reference.b0) > 1e-12,
              let (a1, a2) = mapRoots(reference.a1, reference.a2, ratio: ratio),
              let (n1, n2) = mapRoots(reference.b1 / reference.b0, reference.b2 / reference.b0, ratio: ratio) else { return nil }
        var c = EQCoefficients(b0: 1, b1: n1, b2: n2, a1: a1, a2: a2)
        let at = reference.db(hz: 0.001, rate: autoEqRate) > -60 ? 0.001 : hz
        let scale = pow(10, (reference.db(hz: at, rate: autoEqRate) - c.db(hz: at, rate: rate)) / 20)
        c.b0 *= scale; c.b1 *= scale; c.b2 *= scale
        return c.isStable ? c : nil
    }

    // MARK: First order

    /// (b0 + b1 z⁻¹)/(1 + a1 z⁻¹) with pole p (normalised to f0) and analog gains at DC / Nyquist.
    static func firstOrder(pole: Double, hz: Double, rate: Double, dc: Double, nyquist: Double) -> EQCoefficients? {
        guard hz.isFinite, hz > 0, hz < rate * 0.5 else { return nil }
        let a1 = -exp(pole * 2 * Double.pi * hz / rate)
        let sum = dc * (1 + a1), diff = nyquist * (1 - a1)
        let c = EQCoefficients(b0: (sum + diff) / 2, b1: (sum - diff) / 2, b2: 0, a1: a1, a2: 0)
        return [c.b0, c.b1, c.a1].allSatisfy(\.isFinite) ? c : nil
    }

    static func firstOrderLowPass(hz: Double, rate: Double) -> EQCoefficients? {
        let o = rate * 0.5 / hz
        return firstOrder(pole: -1, hz: hz, rate: rate, dc: 1, nyquist: 1 / sqrt(1 + o*o))
    }

    static func firstOrderHighPass(hz: Double, rate: Double) -> EQCoefficients? {
        let o = rate * 0.5 / hz
        return firstOrder(pole: -1, hz: hz, rate: rate, dc: 0, nyquist: o / sqrt(1 + o*o))
    }

    /// Tilt: −gain/2 dB at DC to +gain/2 dB at the top, 0 dB at the pivot (first-order shelf).
    static func tilt(pivot hz: Double, gain db: Double, rate: Double) -> EQCoefficients? {
        guard db != 0 else { return nil }
        let g = pow(10, db / 20), r = sqrt(g), o = rate * 0.5 / hz
        return firstOrder(pole: -r, hz: hz, rate: rate, dc: 1 / r, nyquist: r * sqrt((o*o + 1/g) / (o*o + g)))
    }

    /// Butterworth section Qs for an order-N filter; the odd pole is returned as `firstOrder`.
    static func butterworth(order: Int) -> (qs: [Double], firstOrder: Bool) {
        let n = max(1, order)
        let qs = (0..<(n / 2)).map { k in 1 / (2 * cos(Double.pi * Double(n - 1 - 2*k) / Double(2 * n))) }
        return (qs, n % 2 == 1)
    }

    static func section(_ kind: EQFilterKind, hz: Double, gain: Double, q: Double, rate: Double, design: EQDesign) -> EQCoefficients? {
        switch design {
        case .classic: return rbj(kind, hz: hz, gain: gain, q: q, rate: rate)
        case .matched: return matched(kind, hz: hz, gain: gain, q: q, rate: rate) ?? rbj(kind, hz: hz, gain: gain, q: q, rate: rate)
        case .autoEq: return autoEqReference(kind, hz: hz, gain: gain, q: q, rate: rate) ?? rbj(kind, hz: hz, gain: gain, q: q, rate: rate)
        }
    }
}

// MARK: - Opt-in cut designs (fractional slope, finite brickwall)
//
// Both are separate from the legacy 6–96 dB/oct Butterworth ladder and are only used when a band opts in.
//  • fractional – an integer Butterworth core (floor(slope/6) poles) times a "pinking" ladder of first-order
//    pole/zero pairs, one octave apart, each zero a factor 2^frac beyond its pole. Between pole and zero the
//    ladder falls 6 dB/oct, so the average extra slope is 6·frac dB/oct. This holds only over `rangeOctaves`
//    above (LP) or below (HP) the cutoff; outside that range the slope reverts to the integer core's. The ladder
//    start is searched per band, and the design is refused (empty, never truncated) when its magnitude strays more
//    than `fractionalTolerance` dB from the ideal fractional-order response anywhere it is measured.
//  • brickwall – Chebyshev type II (flat passband, equiripple stopband), order 12, `brickwallStopband` dB floor,
//    bilinear-mapped so the −3 dB point sits exactly at the cutoff. The transition is finite:
//    it ends at `brickwallTransitionRatio` × cutoff (LP) and is never claimed to be ideal.

struct EQCutDesign {
    var stages: [EQCoefficients]
    /// Octaves from the cutoff over which the fractional slope holds (fractional designs only).
    var rangeOctaves: Double?
    /// Frequency where the transition ends and the guaranteed stopband begins (brickwall only).
    var stopbandHz: Double?
}

extension FilterDesign {
    static let fractionalSlopeRange = 6.0...90.0
    static let fractionalMaxPairs = 4
    static let brickwallOrder = 12
    static let brickwallStopband = 70.0

    /// Ratio of stopband edge to −3 dB frequency for the Chebyshev II wall.
    static var brickwallTransitionRatio: Double {
        let eps = 1 / sqrt(pow(10, brickwallStopband / 10) - 1)
        return cosh(acosh(1 / eps) / Double(brickwallOrder))
    }

    /// Upper bound on sections for capacity planning (independent of rate).
    static func fractionalSectionBound(slope: Double) -> Int {
        guard slope.isFinite else { return 1 }
        let n = max(1, Int(slope / 6))
        return (n + 1) / 2 + fractionalMaxPairs
    }
    static let brickwallSections = brickwallOrder / 2

    /// Worst allowed |designed − ideal| (dB) for a fractional cut, measured 15 Hz…0.45·rate where the ideal is above −50 dB.
    static let fractionalTolerance = 1.5
    private static let fractionalCache = FractionalCache()

    static func fractionalCut(_ kind: EQFilterKind, hz: Double, slope: Double, rate: Double, design: EQDesign) -> EQCutDesign? {
        guard kind == .lowPass || kind == .highPass, slope.isFinite, fractionalSlopeRange.contains(slope),
              hz.isFinite, hz > 0, rate.isFinite, hz < rate * 0.5 else { return nil }
        let key = "\(kind.rawValue)|\(hz)|\(slope)|\(rate)|\(design.rawValue)"
        if let hit = fractionalCache.get(key) { return hit.value }
        var best: (design: EQCutDesign, error: Double)?
        // The ladder's start offset sets how the extra poles blend into the integer core's knee; pick the best one.
        for step in 0...8 {
            let offset = Double(step) * 0.125
            guard let d = fractionalLadder(kind, hz: hz, slope: slope, rate: rate, design: design, offset: offset) else { continue }
            let e = fractionalError(d.stages, kind: kind, hz: hz, slope: slope, rate: rate)
            if e < (best?.error ?? .infinity) { best = (d, e) }
            if slope / 6 == (slope / 6).rounded(.down) { break }      // no ladder: offset is irrelevant
        }
        let result = best.flatMap { $0.error <= fractionalTolerance ? $0.design : nil }
        fractionalCache.set(key, result)
        return result
    }

    /// Ideal fractional-order Butterworth magnitude, as used by the band target.
    static func fractionalTargetDB(_ kind: EQFilterKind, hz: Double, cutoff: Double, slope: Double) -> Double {
        let p = pow(hz / cutoff, 2 * slope / 6)
        return 10 * log10(max(1e-30, kind == .lowPass ? 1 / (1 + p) : p / (1 + p)))
    }

    /// Worst |stages − ideal| in dB over 15 Hz…0.45·rate (128 log points) where the ideal is above −50 dB.
    static func fractionalError(_ stages: [EQCoefficients], kind: EQFilterKind, hz: Double, slope: Double, rate: Double) -> Double {
        let lo = 15.0, hi = rate * 0.45
        guard hi > lo else { return .infinity }
        var worst = 0.0
        for i in 0...127 {
            let f = lo * pow(hi / lo, Double(i) / 127)
            let t = fractionalTargetDB(kind, hz: f, cutoff: hz, slope: slope)
            guard t > -50 else { continue }
            let m = stages.reduce(0) { $0 + $1.db(hz: f, rate: rate) }
            worst = max(worst, abs(m - t))
        }
        return worst
    }

    /// Integer Butterworth core times a one-octave ladder of first-order pole/zero pairs (each zero 2^frac beyond its
    /// pole), starting `offset` octaves past the cutoff and running until the ideal response is below about −64 dB or
    /// the band edge (0.45·rate for LP, 5 Hz for HP). Ladder pairs are merged two at a time into biquads.
    static func fractionalLadder(_ kind: EQFilterKind, hz: Double, slope: Double, rate: Double, design: EQDesign, offset: Double) -> EQCutDesign? {
        let order = slope / 6, n = Int(order.rounded(.down)), frac = order - Double(n)
        let lp = kind == .lowPass
        var out: [EQCoefficients] = []
        let shape = butterworth(order: n)
        for q in shape.qs {
            guard let c = section(kind, hz: hz, gain: 0, q: q, rate: rate, design: design), c.isStable else { return nil }
            out.append(c)
        }
        if shape.firstOrder {
            guard let c = lp ? firstOrderLowPass(hz: hz, rate: rate) : firstOrderHighPass(hz: hz, rate: rate) else { return nil }
            out.append(c)
        }
        guard frac > 1e-6 else { return EQCutDesign(stages: out, rangeOctaves: nil, stopbandHz: nil) }
        let d = exp2(frac), o = rate * 0.5 / hz, reach = pow(10, 3.2 / order)
        var ladder: [EQCoefficients] = []
        for k in 0..<(2 * fractionalMaxPairs) {
            let pole = exp2(offset + Double(k))
            guard pole <= reach else { break }
            let zeroHz = lp ? hz * pole * d : hz / (pole * d)
            guard lp ? zeroHz < rate * 0.45 : zeroHz >= 5 else { break }
            let p = lp ? pole : 1 / pole                       // pole / f0
            let z = lp ? p * d : p / d                         // zero / f0
            let dc = lp ? 1.0 : z / p
            let nyq = lp ? sqrt((1 + o*o/(z*z)) / (1 + o*o/(p*p))) : sqrt((o*o + z*z) / (o*o + p*p))
            guard let c = firstOrder(pole: -p, hz: hz, rate: rate, dc: dc, nyquist: nyq), c.isStable else { return nil }
            ladder.append(c)
        }
        guard !ladder.isEmpty else { return nil }
        var i = 0
        while i < ladder.count {
            if i + 1 < ladder.count {
                let a = ladder[i], b = ladder[i + 1]
                let c = EQCoefficients(b0: a.b0 * b.b0, b1: a.b0 * b.b1 + a.b1 * b.b0, b2: a.b1 * b.b1, a1: a.a1 + b.a1, a2: a.a1 * b.a1)
                guard c.isStable else { return nil }
                out.append(c)
            } else { out.append(ladder[i]) }
            i += 2
        }
        return EQCutDesign(stages: out, rangeOctaves: Double(ladder.count), stopbandHz: nil)
    }

    /// Analog Chebyshev II prototype sections normalised to −3 dB at Ω=1: (zero ω², pole damping b, pole c).
    private static func chebyshev2Sections() -> [(zz: Double, b: Double, c: Double)] {
        let n = brickwallOrder, eps = 1 / sqrt(pow(10, brickwallStopband / 10) - 1)
        let v = asinh(1 / eps) / Double(n), ratio = brickwallTransitionRatio
        return (1...(n / 2)).map { k in
            let th = Double(2 * k - 1) * Double.pi / Double(2 * n)
            let sr = -sinh(v) * sin(th), si = cosh(v) * cos(th)
            let mag2 = sr*sr + si*si                         // inverse poles: 1/(sr + j si)
            let pr = sr / mag2, pm2 = 1 / mag2
            let wz = 1 / cos(th)
            return (zz: wz*wz*ratio*ratio, b: -2*pr*ratio, c: pm2*ratio*ratio)
        }
    }

    static func brickwall(_ kind: EQFilterKind, hz: Double, rate: Double) -> EQCutDesign? {
        guard kind == .lowPass || kind == .highPass, hz.isFinite, hz > 0, rate.isFinite, hz < rate * 0.5 else { return nil }
        let lp = kind == .lowPass, ratio = brickwallTransitionRatio
        let edge = lp ? hz * ratio : hz / ratio
        guard lp ? edge < rate * 0.49 : edge >= 5 else { return nil }
        let K = 1 / tan(Double.pi * hz / rate)
        var out: [EQCoefficients] = []
        for s in chebyshev2Sections() {
            // Analog (n2 s² + n0)/(d2 s² + d1 s + d0); HP is the s → 1/s image.
            let n = lp ? (s.c / s.zz, 0.0, s.c) : (s.c, 0.0, s.c / s.zz)
            let d = lp ? (1.0, s.b, s.c) : (s.c, s.b, 1.0)
            func bl(_ x: (Double, Double, Double)) -> [Double] {      // (s², s, 1) coefficients → (1, q, q²)
                [x.0*K*K + x.1*K + x.2, -2*x.0*K*K + 2*x.2, x.0*K*K - x.1*K + x.2]
            }
            let nb = bl(n), db = bl(d)
            guard abs(db[0]) > 1e-300 else { return nil }
            let c = EQCoefficients(b0: nb[0]/db[0], b1: nb[1]/db[0], b2: nb[2]/db[0], a1: db[1]/db[0], a2: db[2]/db[0])
            guard c.isStable else { return nil }
            out.append(c)
        }
        return EQCutDesign(stages: out, rangeOctaves: nil, stopbandHz: edge)
    }
}

// MARK: - Flat tilt

extension FilterDesign {
    /// Number of sections `flatTilt` always returns: 13 first-order shelves plus one constant-gain pivot trim.
    static let flatTiltCount = 14
    /// Largest |gain| (dB across 20 Hz–20 kHz) honoured by `flatTilt`; larger requests are clamped.
    static let flatTiltLimit = 24.0

    /// Tilt that is approximately linear in dB over log frequency: `gain` dB total change from 20 Hz to 20 kHz
    /// (positive = treble up), 0 dB at `pivot`. A staircase of evenly log-spaced first-order shelves
    /// (quarter-decade spacing, analog-matched at DC and Nyquist) whose overlap forms the ramp, plus a trim for the pivot.
    /// Always returns `flatTiltCount` stable sections; gain 0 (or non-finite input) gives identities.
    static func flatTilt(pivot: Double, gain: Double, rate: Double) -> [EQCoefficients] {
        let identity = [EQCoefficients](repeating: EQCoefficients(), count: flatTiltCount)
        guard gain.isFinite, pivot.isFinite, rate.isFinite, rate > 0, gain != 0 else { return identity }
        let g = min(max(gain, -flatTiltLimit), flatTiltLimit)
        let pv = min(max(pivot, 20), min(20_000, rate * 0.49))
        let n = flatTiltCount - 1, step = g / Double(n - 1)
        let ratio = pow(10, step / 20), root = sqrt(ratio)
        var sections: [EQCoefficients] = []
        for i in 0..<n {
            let fc = 20 * pow(1_000, Double(i) / Double(n - 1))
            let o = rate * 0.5 / fc
            // Analog shelf: zero at fc/√G, pole at fc·√G, unity at DC, G at infinity.
            let wz = 1 / root, wp = root                   // in units of fc
            let nyq = sqrt((1 + (o / wz) * (o / wz)) / (1 + (o / wp) * (o / wp)))
            if let c = firstOrder(pole: -root, hz: fc, rate: rate, dc: 1, nyquist: nyq), c.isStable {
                sections.append(c)
            } else {
                sections.append(EQCoefficients())
            }
        }
        let atPivot = sections.reduce(0) { $0 + $1.db(hz: pv, rate: rate) }
        sections.append(EQCoefficients(b0: pow(10, -atPivot / 20), b1: 0, b2: 0, a1: 0, a2: 0))
        return sections
    }
}

/// Thread-safe memo for fractional designs: the slope picker and target curves ask for the same design repeatedly.
final class FractionalCache: @unchecked Sendable {
    struct Entry { let value: EQCutDesign? }
    private var store: [String: Entry] = [:]
    private let lock = NSLock()
    func get(_ key: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return store[key] }
    func set(_ key: String, _ value: EQCutDesign?) {
        lock.lock(); defer { lock.unlock() }
        if store.count > 512 { store.removeAll(keepingCapacity: true) }
        store[key] = Entry(value: value)
    }
}
