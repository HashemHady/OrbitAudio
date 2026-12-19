import Testing
import Foundation

/// T14: ordered stereo/L/R/M/S routing and parallel dry-plus-difference groups, minimum and linear phase.
/// The engines run for real (EQProcessor, LinearPhaseEQ). The reference is independent: it filters whole signals
/// with its own direct-form-I biquads and routes through an explicit L = M+S, R = M−S decomposition (the engine
/// uses transposed-DF2 and delta add-back), and the linear-phase reference multiplies explicit real 2×2 matrices.
struct RoutingAndGroupTests {
    static var failures = 0
    static func check(_ ok: Bool, _ m: String) { if !ok { failures += 1; print("FAIL: \(m)") } }
    static let rate = 48_000.0

    // MARK: independent reference (minimum phase)
    static func biquad(_ x: [Double], _ c: EQCoefficients) -> [Double] {
        var y = [Double](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for n in x.indices {
            let o = c.b0 * x[n] + c.b1 * x1 + c.b2 * x2 - c.a1 * y1 - c.a2 * y2
            x2 = x1; x1 = x[n]; y2 = y1; y1 = o; y[n] = o
        }
        return y
    }
    static func cascade(_ x: [Double], _ b: EQBand, _ design: EQDesign) -> [Double] {
        b.sections(rate: rate, design: design).reduce(x) { biquad($0, $1) }
    }
    typealias Pair = ([Double], [Double])
    static func apply(_ b: EQBand, _ p: Pair, _ design: EQDesign) -> Pair {
        var (l, r) = p
        switch b.routing {
        case .stereo: l = cascade(l, b, design); r = cascade(r, b, design)
        case .left: l = cascade(l, b, design)
        case .right: r = cascade(r, b, design)
        case .mid, .side:
            var m = zip(l, r).map { ($0 + $1) / 2 }, s = zip(l, r).map { ($0 - $1) / 2 }
            if b.routing == .mid { m = cascade(m, b, design) } else { s = cascade(s, b, design) }
            l = zip(m, s).map { $0 + $1 }; r = zip(m, s).map { $0 - $1 }
        }
        return (l, r)
    }
    static func reference(_ bands: [EQBand], _ input: Pair, _ design: EQDesign) -> Pair {
        var cur = input, i = 0
        let on = bands.filter { $0.enabled }
        while i < on.count {
            guard let g = on[i].group else { cur = apply(on[i], cur, design); i += 1; continue }
            var accL = cur.0, accR = cur.1   // dry
            while i < on.count, on[i].group == g {
                let out = apply(on[i], cur, design)      // each branch starts from the shared input
                for n in accL.indices { accL[n] += out.0[n] - cur.0[n]; accR[n] += out.1[n] - cur.1[n] }
                i += 1
            }
            cur = (accL, accR)
        }
        return cur
    }

    static func state(_ bands: [EQBand], phase: EQPhase = .minimum) -> EQState {
        var st = EQState(); st.left.mode = .expert; st.left.design = .matched; st.phase = phase
        st.autoHeadroom = false; st.levelMatch = false; st.left.expert = bands
        return st
    }
    static func band(_ kind: EQFilterKind, _ hz: Double, _ gain: Double, q: Double = 1, _ r: EQRouting = .stereo, group: Int? = nil) -> EQBand {
        var b = EQBand(kind: kind, frequency: hz, gain: gain, q: q, routing: r); b.group = group; return b
    }
    static func band(_ hz: Double, _ gain: Double, q: Double = 1, _ r: EQRouting = .stereo, group: Int? = nil) -> EQBand {
        band(.peak, hz, gain, q: q, r, group: group)
    }

    /// Engine impulse matrix: columns are the L and R impulse inputs.
    static func engine(_ st: EQState, n: Int) -> [Pair] {
        [0, 1].map { col in
            let p = EQProcessor(capacity: max(64, st.bandCapacity)); p.update(st, rate: rate)
            var l = [Float](repeating: 0, count: n), r = l
            if col == 0 { l[0] = 1 } else { r[0] = 1 }
            var s = 0
            while s < n { let k = min(480, n - s)   // odd block size on purpose
                l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in p.process(lp.baseAddress! + s, rp.baseAddress! + s, k) } }
                s += k }
            return (l.map(Double.init), r.map(Double.init))
        }
    }
    static func refMatrix(_ st: EQState, n: Int) -> [Pair] {
        [0, 1].map { col in
            var l = [Double](repeating: 0, count: n), r = l
            if col == 0 { l[0] = 1 } else { r[0] = 1 }
            return reference(st.left.expert, (l, r), st.left.design)
        }
    }
    static func maxDiff(_ a: [Pair], _ b: [Pair]) -> Double {
        var m = 0.0
        for c in 0..<2 { for i in a[c].0.indices { m = max(m, abs(a[c].0[i] - b[c].0[i]), abs(a[c].1[i] - b[c].1[i])) } }
        return m
    }

    // MARK: linear phase
    static func linearMatrix(_ st: EQState, freqs: [Double]) -> ([[Double]], Int) {
        let lp = LinearPhaseEQ(phase: .linear, rate: rate)
        guard let f = lp.design(st, rate: rate) else { return ([], 0) }
        lp.publish(f)
        let d = lp.latencySamples, n = d + 4096 + 1024
        var out = [[Double]](repeating: [], count: 4)   // [LL, RL(L from... ) ...]: col*2+row
        for col in 0..<2 {
            var l = [Float](repeating: 0, count: n), r = l
            if col == 0 { l[0] = 1 } else { r[0] = 1 }
            var s = 0
            while s < n { let k = min(512, n - s)
                l.withUnsafeMutableBufferPointer { lpb in r.withUnsafeMutableBufferPointer { rpb in lp.process(lpb.baseAddress! + s, rpb.baseAddress! + s, k) } }
                s += k }
            for (row, y) in [l, r].enumerated() {
                // Real zero-phase response: Σ y[n] cos(ω(n − D)).
                out[col * 2 + row] = freqs.map { hz in
                    var acc = 0.0, w = 2 * Double.pi * hz / rate
                    for i in 0..<n { acc += Double(y[i]) * cos(w * Double(i - d)) }
                    w = 0; return acc
                }
            }
        }
        return (out, d)
    }
    /// Independent real 2×2 reference using each band's target magnitude.
    static func linearReference(_ st: EQState, hz: Double) -> [Double] {   // [LL, RL, LR, RR] (col*2+row)
        typealias M = [Double]   // [a, b, c, d] = [[a b],[c d]]
        func mul(_ x: M, _ y: M) -> M { [x[0]*y[0]+x[1]*y[2], x[0]*y[1]+x[1]*y[3], x[2]*y[0]+x[3]*y[2], x[2]*y[1]+x[3]*y[3]] }
        func step(_ b: EQBand) -> M {
            let g = pow(10, b.targetDB(hz: hz, rate: rate, design: st.left.design) / 20)
            switch b.routing {
            case .stereo: return [g, 0, 0, g]
            case .left: return [g, 0, 0, 1]
            case .right: return [1, 0, 0, g]
            case .mid: return [(1+g)/2, (g-1)/2, (g-1)/2, (1+g)/2]
            case .side: return [(1+g)/2, (1-g)/2, (1-g)/2, (1+g)/2]
            }
        }
        var m: M = [1, 0, 0, 1], i = 0
        let on = st.left.expert.filter { $0.enabled }
        while i < on.count {
            guard let g = on[i].group else { m = mul(step(on[i]), m); i += 1; continue }
            var sum: M = m
            while i < on.count, on[i].group == g {
                let br = mul(step(on[i]), m)
                for k in 0..<4 { sum[k] += br[k] - m[k] }
                i += 1
            }
            m = sum
        }
        return [m[0], m[2], m[1], m[3]]
    }

    static func main() {
        let N = 4096
        let cases: [(String, [EQBand])] = [
            ("L→M→stereo", [band(1_000, 6, .left), band(2_000, -5, q: 1.2, .mid), band(.highShelf, 6_000, 3, q: 0.7)]),
            ("stereo→M→L reversed", [band(.highShelf, 6_000, 3, q: 0.7), band(2_000, -5, q: 1.2, .mid), band(1_000, 6, .left)]),
            ("R,S,M mixed order", [band(300, 4, .right), band(300, -6, q: 0.8, .side), band(900, 5, .mid), band(.lowShelf, 120, 2, q: 0.7)]),
            ("parallel group S+L+R", [band(.lowShelf, 120, 2, q: 0.7), band(3_000, 6, .side, group: 1), band(800, -4, .left, group: 1), band(5_000, 3, .right, group: 1), band(200, -3, .mid)]),
            ("two adjacent groups", [band(1_000, 5, .mid, group: 1), band(1_000, -5, .side, group: 1), band(2_500, 4, group: 2), band(2_500, -4, .left, group: 2)]),
        ]
        var outs: [String: [Pair]] = [:]
        for (name, bands) in cases {
            let st = state(bands)
            check(st.orderedRouting && st.routingRejection == nil && st.dynamicRejection == nil, "\(name): ordered, accepted")
            let e = engine(st, n: N), r = refMatrix(st, n: N)
            let d = maxDiff(e, r)
            check(d < 2e-5, "\(name): engine vs reference impulse matrix, max diff \(d)")
            print("min-phase \(name): max |engine − reference| = \(d)")
            outs[name] = e
        }
        // Order must matter for non-commuting mixes (both orders were checked against the reference above).
        let od = maxDiff(outs["L→M→stereo"]!, outs["stereo→M→L reversed"]!)
        check(od > 1e-3, "chain order is meaningful (order diff \(od))")
        // Channel order: mirror every band L↔R. The mirrored engine matrix is the channel-swapped matrix.
        do {
            let bands = cases[2].1.map { b -> EQBand in var c = b; c.routing = b.routing == .left ? .right : b.routing == .right ? .left : b.routing; return c }
            let e = engine(state(bands), n: N), o = outs["R,S,M mixed order"]!
            // swap channels and sign of S is unchanged only for L/R/M: here S flips sign under swap, M does not.
            var m = 0.0
            // Mirror reference for the same bands, independent of the engine.
            let r = refMatrix(state(bands), n: N); m = maxDiff(e, r)
            check(m < 2e-5, "mirrored channel order matches reference (\(m))")
            check(maxDiff(e, o) > 1e-3, "mirrored order is a different system")
        }
        // Zero-gain parallel group nulls against dry (bit level in the double domain, < −120 dB in float).
        do {
            let zero = state([band(1_000, 0, .left, group: 1), band(2_000, 0, .mid, group: 1), band(3_000, 0, .side, group: 1)])
            check(zero.orderedRouting, "zero group uses ordered engine")
            let e = engine(zero, n: 2048)
            var dry = [Double](repeating: 0, count: 2048); dry[0] = 1
            let z = [Double](repeating: 0, count: 2048)
            let d = maxDiff(e, [(dry, z), (z, dry)])
            check(d < 1e-7, "zero-gain group nulls vs dry, residual \(d)")
            print("zero-gain parallel group residual vs dry = \(d)")
        }
        // Legacy serial mid/side keeps the legacy engine and matches the same independent reference.
        do {
            let st = state([band(1_000, 6, .mid), band(1_000, -9, .side), band(4_000, 3)])
            check(st.midSide && !st.orderedRouting, "legacy M/S stays on the legacy path")
            let d = maxDiff(engine(st, n: N), refMatrix(st, n: N))
            check(d < 2e-5, "legacy M/S engine equals reference (\(d))")
            let plain = state([band(1_000, 6), band(4_000, -3)])
            check(!plain.midSide && !plain.orderedRouting, "plain stereo untouched")
        }
        // Decoding: absent fields are the original behavior; nil group is never written.
        do {
            let old = try! JSONDecoder().decode(EQBand.self, from: Data(#"{"frequency":1200,"gain":2,"routing":"mid"}"#.utf8))
            check(old.group == nil && old.routing == .mid, "legacy band decodes with no group")
            let enc = String(data: try! JSONEncoder().encode(old), encoding: .utf8)!
            check(!enc.contains("group"), "nil group not encoded")
            let g = try! JSONDecoder().decode(EQBand.self, from: try! JSONEncoder().encode(band(500, 1, .left, group: 3)))
            check(g.group == 3 && g.routing == .left, "group/left round trip")
        }
        // Unsupported mixes are flagged, not silently misrouted.
        do {
            var sep = state([band(500, 2, .left)]); sep.setSeparated(true)
            check(sep.routingRejection != nil && sep.dynamicRejection != nil, "separated channels + left routing flagged")
            var dyn = band(500, 2, .left); dyn.dynamics.enabled = true
            check(state([band(1_000, 2, group: 1), dyn]).dynamicRejection != nil, "dynamic band routed to L inside ordered chain flagged")
            check(state([band(500, 2, group: 1), band(900, 2), band(1_500, 2, group: 1)]).dynamicRejection != nil, "non-adjacent group flagged")
            check(state([band(500, 2, group: 1), band(900, 2, group: 2)]).dynamicRejection == nil, "adjacent groups accepted")
        }
        // Linear phase: real engine, impulse matrix against independent real 2×2 reference, plus null.
        do {
            let freqs: [Double] = [60, 200, 500, 1_000, 2_000, 4_000, 8_000, 16_000]
            for (name, bands) in [cases[0], cases[3], cases[4]] {
                let st = state(bands, phase: .linear)
                let (m, d) = linearMatrix(st, freqs: freqs)
                var worst = 0.0
                for (k, hz) in freqs.enumerated() {
                    let ref = linearReference(st, hz: hz)
                    for q in 0..<4 { worst = max(worst, abs(m[q][k] - ref[q])) }
                }
                check(worst < 0.03, "linear \(name): max matrix error \(worst)")
                print("linear-phase \(name): latency \(d) samples, max |FIR − reference| = \(worst)")
            }
            let zero = state([band(1_000, 0, .left, group: 1), band(2_000, 0, .mid, group: 1)], phase: .linear)
            let (m, _) = linearMatrix(zero, freqs: freqs)
            var err = 0.0
            for (k, _) in freqs.enumerated() { err = max(err, abs(m[0][k] - 1), abs(m[3][k] - 1), abs(m[1][k]), abs(m[2][k])) }
            check(err < 0.01, "linear zero-gain group is dry (\(err))")
            print("linear-phase zero-gain group deviation from dry = \(err)")
        }
        print(failures == 0 ? "PASS: T14 routing" : "FAIL: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}

extension RoutingAndGroupTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Routing and group")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { RoutingAndGroupTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "RoutingAndGroupTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "RoutingAndGroupTests-stderr.txt")
        }
    }
}
