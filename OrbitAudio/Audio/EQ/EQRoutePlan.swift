import Foundation

// MARK: - Ordered routing plan

/// Ordered stereo/L/R/M/S chain with parallel dry-plus-difference groups. A plan is a flat op list evaluated left
/// to right on the (L, R) pair, so routing order matters (a Left cut followed by a Mid boost differs from the
/// reverse). `L`/`R` ops filter one channel; `M`/`S` ops filter that component and add only its change back
/// (L += y−m, R += y−m for Mid; L += y−s, R −= y−s for Side), so an identity filter is bit-exact. A group saves the
/// shared input, runs each branch from it, and outputs input + Σ(branch − input). Stereo bands expand to an L and an
/// R op with independent state.
enum EQRoutePlan {
    static let maxOps = 4096
    static let opL: UInt8 = 0, opR: UInt8 = 1, opM: UInt8 = 2, opS: UInt8 = 3
    static let groupBegin: UInt8 = 4, branchBegin: UInt8 = 5, branchEnd: UInt8 = 6, groupEnd: UInt8 = 7

    /// Upper bound on ops for `bands` (stereo sections double, groups add markers).
    static func opCount(_ bands: [EQBand]) -> Int { bands.reduce(2) { $0 + max(1, $1.sectionCount) * 2 + 4 } }

    /// The op skeleton, one entry per item `items(band)` returns. Pure; used for sections (minimum phase) and for
    /// per-band gains (linear phase), so both paths share one definition of order and grouping.
    static func build<T>(_ bands: [EQBand], neutral: T, items: (EQBand) -> [T]) -> [(op: UInt8, item: T)] {
        var out: [(op: UInt8, item: T)] = []
        func emit(_ b: EQBand) {
            for it in items(b) {
                switch b.routing {
                case .stereo: out.append((opL, it)); out.append((opR, it))
                case .left: out.append((opL, it))
                case .right: out.append((opR, it))
                case .mid: out.append((opM, it))
                case .side: out.append((opS, it))
                }
            }
        }
        var i = 0
        while i < bands.count {
            guard let g = bands[i].group else { emit(bands[i]); i += 1; continue }
            out.append((groupBegin, neutral))
            while i < bands.count, bands[i].group == g {
                out.append((branchBegin, neutral)); emit(bands[i]); out.append((branchEnd, neutral)); i += 1
            }
            out.append((groupEnd, neutral))
        }
        return out
    }

    /// Realtime plan for a linked chain: coefficient sections in op order (control ops carry identity).
    static func ops(_ settings: EQChannelSettings, rate: Double, includeDynamic: Bool = false) -> [(op: UInt8, coeff: EQCoefficients)] {
        let bands = settings.expert.filter { $0.enabled && (includeDynamic || !$0.isDynamic) }
        return build(bands, neutral: EQCoefficients()) { $0.sections(rate: rate, design: settings.design) }.map { ($0.op, $0.item) }
    }

    struct Cx { var r = 0.0, i = 0.0
        static func + (a: Cx, b: Cx) -> Cx { Cx(r: a.r + b.r, i: a.i + b.i) }
        static func - (a: Cx, b: Cx) -> Cx { Cx(r: a.r - b.r, i: a.i - b.i) }
        static func * (a: Cx, b: Cx) -> Cx { Cx(r: a.r * b.r - a.i * b.i, i: a.r * b.i + a.i * b.r) }
        static func * (a: Cx, k: Double) -> Cx { Cx(r: a.r * k, i: a.i * k) }
    }
    /// [[a b], [c d]] maps (L, R) to (L', R'): L' = a·L + b·R, R' = c·L + d·R.
    struct Mat { var a = Cx(r: 1), b = Cx(), c = Cx(), d = Cx(r: 1)
        static func * (x: Mat, y: Mat) -> Mat { Mat(a: x.a*y.a + x.b*y.c, b: x.a*y.b + x.b*y.d, c: x.c*y.a + x.d*y.c, d: x.c*y.b + x.d*y.d) }
        static func + (x: Mat, y: Mat) -> Mat { Mat(a: x.a+y.a, b: x.b+y.b, c: x.c+y.c, d: x.d+y.d) }
        static func - (x: Mat, y: Mat) -> Mat { Mat(a: x.a-y.a, b: x.b-y.b, c: x.c-y.c, d: x.d-y.d) }
        /// Largest singular value (worst-case gain over all input pairs).
        var norm: Double {
            let f = [a, b, c, d].reduce(0) { $0 + $1.r * $1.r + $1.i * $1.i }
            let det = a * d - b * c
            let dd = det.r * det.r + det.i * det.i
            return sqrt(max(0, (f + sqrt(max(0, f * f - 4 * dd))) / 2))
        }
    }

    static func stepMatrix(_ op: UInt8, _ g: Cx) -> Mat {
        let one = Cx(r: 1), k = g - one
        switch op {
        case opL: return Mat(a: g, b: Cx(), c: Cx(), d: one)
        case opR: return Mat(a: one, b: Cx(), c: Cx(), d: g)
        case opM: let h = k * 0.5; return Mat(a: one + h, b: h, c: h, d: one + h)
        default: let h = k * 0.5; return Mat(a: one + h, b: Cx() - h, c: Cx() - h, d: one + h)
        }
    }

    /// Frequency response matrix of a plan whose items are complex gains at one frequency.
    static func matrix(_ plan: [(op: UInt8, gain: Cx)]) -> Mat {
        var m = Mat(), base = Mat(), delta = Mat(a: Cx(), b: Cx(), c: Cx(), d: Cx())
        for (op, g) in plan {
            switch op {
            case groupBegin: base = m; delta = Mat(a: Cx(), b: Cx(), c: Cx(), d: Cx())
            case branchBegin: m = base
            case branchEnd: delta = delta + (m - base)
            case groupEnd: m = base + delta
            default: m = stepMatrix(op, g) * m
            }
        }
        return m
    }

    static func response(_ c: EQCoefficients, hz: Double, rate: Double) -> Cx {
        let w = 2 * Double.pi * hz / rate
        let z1 = Cx(r: cos(w), i: -sin(w)), z2 = z1 * z1
        let n = Cx(r: c.b0) + z1 * c.b1 + z2 * c.b2, d = Cx(r: 1) + z1 * c.a1 + z2 * c.a2
        let dd = max(1e-300, d.r * d.r + d.i * d.i)
        return Cx(r: (n.r * d.r + n.i * d.i) / dd, i: (n.i * d.r - n.r * d.i) / dd)
    }

    /// Minimum-phase impulse-response matrix entries at `hz` (complex, from the real biquad sections).
    static func minimumMatrix(_ plan: [(op: UInt8, coeff: EQCoefficients)], hz: Double, rate: Double) -> Mat {
        matrix(plan.map { ($0.op, response($0.coeff, hz: hz, rate: rate)) })
    }

    /// Zero-phase (linear-phase target) matrices over `grid`: each band is its real target magnitude, so every
    /// entry is real (possibly negative for cross terms). Returns [LL, RR, L←R, R←L] amplitudes on the grid.
    static func linearAmplitudes(_ settings: EQChannelSettings, grid: [Double], rate: Double, includeDynamic: Bool = false) -> [[Double]] {
        let bands = settings.expert.filter { $0.enabled && (includeDynamic || !$0.isDynamic) }
        var gains: [Int: [Double]] = [:]
        var index = 0
        let tagged = bands.map { b -> (EQBand, Int) in defer { index += 1 }; return (b, index) }
        for (b, k) in tagged {
            var one = settings; one.expert = [b]
            gains[k] = one.targetDB(grid, rate: rate, includeDynamic: includeDynamic).map { pow(10, $0 / 20) }
        }
        var tag: [UUID: Int] = [:]; for (b, k) in tagged { tag[b.id] = k }
        let skeleton = build(bands, neutral: -1) { [tag[$0.id] ?? -1] }
        var out = [[Double]](repeating: [Double](repeating: 0, count: grid.count), count: 4)
        for f in grid.indices {
            let m = matrix(skeleton.map { ($0.op, Cx(r: $0.item >= 0 ? gains[$0.item]![f] : 1)) })
            out[0][f] = m.a.r; out[1][f] = m.d.r; out[2][f] = m.b.r; out[3][f] = m.c.r
        }
        return out
    }

    /// Worst-case matrix gain in dB over `grid` (headroom/level analysis for an ordered chain).
    static func normDB(_ settings: EQChannelSettings, grid: [Double], rate: Double, linear: Bool, includeDynamic: Bool) -> [Double] {
        if linear {
            let a = linearAmplitudes(settings, grid: grid, rate: rate, includeDynamic: includeDynamic)
            return grid.indices.map { f in 20 * log10(max(1e-30, Mat(a: Cx(r: a[0][f]), b: Cx(r: a[2][f]), c: Cx(r: a[3][f]), d: Cx(r: a[1][f])).norm)) }
        }
        let plan = ops(settings, rate: rate, includeDynamic: includeDynamic)
        return grid.map { 20 * log10(max(1e-30, minimumMatrix(plan, hz: $0, rate: rate).norm)) }
    }
}
