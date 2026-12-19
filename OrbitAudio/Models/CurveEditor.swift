import Foundation

/// Pure curve-editing and gain-scale model (T10/T12). No UI, no state, no I/O. Everything works on `EQBand` values.
enum CurveEditor {

    // MARK: Labels

    /// "440 Hz", "1.25 kHz", "20.0 kHz". Non-finite or non-positive input gives "—".
    static func frequencyLabel(_ hz: Double) -> String {
        guard hz.isFinite, hz > 0 else { return "—" }
        if hz < 1_000 { return hz < 100 ? String(format: "%.1f Hz", hz) : String(format: "%.0f Hz", hz) }
        let k = hz / 1_000
        return k < 10 ? String(format: "%.2f kHz", k) : String(format: "%.1f kHz", k)
    }

    /// Nearest equal-tempered note (A4 = `reference`) and cents offset, e.g. ("A4", 0). nil outside 8…24000 Hz.
    static func note(_ hz: Double, reference: Double = 440) -> (name: String, cents: Int)? {
        guard hz.isFinite, hz >= 8, hz <= 24_000, reference.isFinite, reference > 0 else { return nil }
        let midi = 69 + 12 * log2(hz / reference)
        let n = Int(midi.rounded())
        let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
        let idx = ((n % 12) + 12) % 12
        return ("\(names[idx])\(Int((Double(n) / 12).rounded(.down)) - 1)", Int(((midi - Double(n)) * 100).rounded()))
    }

    /// "A4 +3¢" or "A4" when exact; "" when out of range.
    static func noteLabel(_ hz: Double, reference: Double = 440) -> String {
        guard let n = note(hz, reference: reference) else { return "" }
        return n.cents == 0 ? n.name : "\(n.name) \(n.cents > 0 ? "+" : "−")\(abs(n.cents))¢"
    }

    // MARK: Peak identification

    struct Peak: Equatable {
        var frequency: Double
        var db: Double
        /// Height above the higher of the two flanking minima.
        var prominence: Double
        /// Q from the width at half prominence (octave bandwidth → Q), clamped to `EQLimits.q`. Editable seed.
        var q: Double
    }

    /// Local maxima of a sampled response (`hz` ascending, `db` same length), strongest first.
    /// Peaks below `minProminence` dB are ignored; at most `limit` are returned.
    static func peaks(hz: [Double], db: [Double], minProminence: Double = 1.5, limit: Int = 16) -> [Peak] {
        let n = hz.count
        guard n >= 3, db.count == n, limit > 0, hz.allSatisfy({ $0.isFinite && $0 > 0 }), db.allSatisfy({ $0.isFinite }) else { return [] }
        var out: [Peak] = []
        for i in 1..<(n - 1) where db[i] > db[i - 1] && db[i] >= db[i + 1] {
            var l = i, lmin = db[i]
            while l > 0 && db[l - 1] <= db[i] { l -= 1; lmin = min(lmin, db[l]) }
            var r = i, rmin = db[i]
            while r < n - 1 && db[r + 1] <= db[i] { r += 1; rmin = min(rmin, db[r]) }
            let prom = db[i] - max(lmin, rmin)
            guard prom >= minProminence else { continue }
            let half = db[i] - prom / 2
            var lo = i; while lo > 0 && db[lo] > half { lo -= 1 }
            var hi = i; while hi < n - 1 && db[hi] > half { hi += 1 }
            let f1 = interpolate(hz, db, lo, lo + 1 <= i ? lo + 1 : lo, half), f2 = interpolate(hz, db, hi, hi - 1 >= i ? hi - 1 : hi, half)
            out.append(Peak(frequency: hz[i], db: db[i], prominence: prom, q: qFromBand(low: f1, high: f2, center: hz[i])))
        }
        return Array(out.sorted { $0.prominence > $1.prominence }.prefix(limit))
    }

    private static func interpolate(_ hz: [Double], _ db: [Double], _ a: Int, _ b: Int, _ level: Double) -> Double {
        guard a != b, db[a] != db[b] else { return hz[a] }
        let t = min(1, max(0, (level - db[a]) / (db[b] - db[a])))
        return exp(log(hz[a]) + t * (log(hz[b]) - log(hz[a])))
    }

    /// Q for a bell from its half-prominence edges: Q = √(f1·f2)/(f2−f1)... via octave bandwidth N: Q = √2^N/(2^N−1).
    static func qFromBand(low: Double, high: Double, center: Double) -> Double {
        guard low > 0, high > low, center > 0 else { return EQLimits.q.lowerBound }
        let n = log2(high / low)
        return EQLimits.clamp(pow(2, n / 2) / (pow(2, n) - 1), EQLimits.q, fallback: 1)
    }

    /// Editable Peak band for an identified peak. `gain` nil: cut by the peak's prominence (the usual "kill this resonance").
    static func band(for peak: Peak, gain: Double? = nil) -> EQBand {
        EQBand(kind: .peak, frequency: EQLimits.clamp(peak.frequency, EQLimits.frequency, fallback: 1_000),
               gain: EQLimits.clamp(gain ?? -peak.prominence, EQLimits.gain), q: EQLimits.clamp(peak.q, EQLimits.q, fallback: 1))
    }

    // MARK: Freehand fitting

    struct Fit: Equatable {
        var bands: [EQBand]
        /// Max / RMS |target − fitted| in dB on the log grid, before (no bands) and after.
        var maxError: Double
        var rmsError: Double
        var initialMaxError: Double
        /// True when `maxError ≤ tolerance`. False means the band budget or iteration bound ran out; bands are still the best found.
        var withinTolerance: Bool
    }

    /// Fit a freehand curve (`points` of Hz, dB; any order, ≥2 finite) with at most `maxBands` bells (hard cap 64).
    /// Greedy: add a bell at the worst residual (width from the residual's half-height), then re-solve its gain. Bounded work.
    static func fit(points: [(hz: Double, db: Double)], maxBands: Int = 8, tolerance: Double = 0.75,
                    rate: Double = 48_000, design: EQDesign = .matched) -> Fit? {
        let pts = points.filter { $0.hz.isFinite && $0.db.isFinite && $0.hz > 0 }.sorted { $0.hz < $1.hz }
        guard pts.count >= 2, rate.isFinite, rate > 0 else { return nil }
        let budget = max(0, min(maxBands, 64)), N = 192
        let lo = max(EQLimits.frequency.lowerBound, pts.first!.hz), hi = min(rate * 0.49, EQLimits.frequency.upperBound, pts.last!.hz)
        guard hi > lo else { return nil }
        let grid = (0..<N).map { lo * pow(hi / lo, Double($0) / Double(N - 1)) }
        let target: [Double] = grid.map { f in
            let j = pts.firstIndex { $0.hz >= f } ?? pts.count - 1
            if j == 0 || pts[j].hz == f { return EQLimits.clamp(pts[j].db, -48...48) }
            let a = pts[j - 1], b = pts[j], t = log(f / a.hz) / log(b.hz / a.hz)
            return EQLimits.clamp(a.db + t * (b.db - a.db), -48...48)
        }
        func response(_ bands: [EQBand]) -> [Double] {
            grid.map { f in bands.reduce(0) { $0 + $1.targetDB(hz: f, rate: rate, design: design) } }
        }
        func errors(_ r: [Double]) -> (max: Double, rms: Double) {
            var m = 0.0, s = 0.0
            for i in 0..<N { let e = abs(target[i] - r[i]); m = max(m, e); s += e * e }
            return (m, (s / Double(N)).squareRoot())
        }
        let base = errors([Double](repeating: 0, count: N))
        var bands: [EQBand] = [], resp = response(bands), err = base
        for _ in 0..<budget where err.max > tolerance {
            let res = (0..<N).map { target[$0] - resp[$0] }
            guard let k = res.indices.max(by: { abs(res[$0]) < abs(res[$1]) }) else { break }
            let peak = res[k], half = abs(peak) / 2
            var a = k; while a > 0 && res[a].sign == peak.sign && abs(res[a]) > half { a -= 1 }
            var b = k; while b < N - 1 && res[b].sign == peak.sign && abs(res[b]) > half { b += 1 }
            let q = qFromBand(low: grid[min(a, k - (k > 0 ? 1 : 0))], high: grid[max(b, k + (k < N - 1 ? 1 : 0))], center: grid[k])
            var cand = EQBand(kind: .peak, frequency: grid[k], gain: EQLimits.clamp(peak, EQLimits.gain), q: q)
            // One Newton-ish gain correction: the bell's own response at its centre is `gain` for peak filters.
            var best = bands + [cand], bestErr = errors(response(best))
            for scale in [1.25, 0.8, 0.6] {
                cand.gain = EQLimits.clamp(peak * scale, EQLimits.gain)
                let t = bands + [cand], e = errors(response(t))
                if e.rms < bestErr.rms { best = t; bestErr = e }
            }
            guard bestErr.rms < err.rms - 1e-6 else { break }
            bands = best; err = bestErr; resp = response(bands)
        }
        return Fit(bands: bands, maxError: err.max, rmsError: err.rms, initialMaxError: base.max, withinTolerance: err.max <= tolerance)
    }

    // MARK: Group drag

    /// Move `ids` together by `octaves` (frequency, log2) and `gainDB`, clamping the shared delta so no member leaves
    /// `EQLimits` (relative spacing is preserved). Gain only moves bands whose kind uses gain. Unknown ids ignored.
    /// Returns the new bands plus the delta actually applied.
    static func dragGroup(_ bands: [EQBand], ids: Set<UUID>, octaves: Double, gainDB: Double)
        -> (bands: [EQBand], octaves: Double, gainDB: Double) {
        let members = bands.filter { ids.contains($0.id) }
        guard !members.isEmpty else { return (bands, 0, 0) }
        let fr = EQLimits.frequency
        var oLo = -Double.infinity, oHi = Double.infinity
        for m in members {
            let f = EQLimits.clamp(m.frequency, fr, fallback: 1_000)
            oLo = max(oLo, log2(fr.lowerBound / f)); oHi = min(oHi, log2(fr.upperBound / f))
        }
        var gLo = -Double.infinity, gHi = Double.infinity
        for m in members where m.kind.usesGain {
            let g = EQLimits.clamp(m.gain, EQLimits.gain)
            gLo = max(gLo, EQLimits.gain.lowerBound - g); gHi = min(gHi, EQLimits.gain.upperBound - g)
        }
        let o = octaves.isFinite ? min(oHi, max(oLo, octaves)) : 0
        let g = gainDB.isFinite ? min(gHi, max(gLo, gainDB)) : 0
        let out = bands.map { b -> EQBand in
            guard ids.contains(b.id) else { return b }
            var n = b
            n.frequency = EQLimits.clamp(b.frequency * pow(2, o), fr)
            if b.kind.usesGain { n.gain = EQLimits.clamp(b.gain + g, EQLimits.gain) }
            return n
        }
        return (out, o, g)
    }

    // MARK: Copy / paste

    /// Append copies of `clipboard` to `existing` with fresh, collision-free ids; every other field (routing, dynamics,
    /// kind, slope, enabled) is retained. Returns the merged list and the new ids in clipboard order.
    static func paste(_ clipboard: [EQBand], into existing: [EQBand]) -> (bands: [EQBand], newIDs: [UUID]) {
        var used = Set(existing.map(\.id)), ids: [UUID] = [], out = existing
        for var b in clipboard {
            var id = UUID()
            while used.contains(id) { id = UUID() }
            used.insert(id); b.id = id; ids.append(id); out.append(b)
        }
        return (out, ids)
    }

    // MARK: Gain scale (T12)

    static let scaleRange = 0.0...1.5

    /// Scale gains of `baseline` by `percent` (0…150, clamped; non-finite → 100). Always computed from the baseline
    /// snapshot the caller keeps, so repeated calls never compound. Only gain-bearing kinds change (Peak, shelves,
    /// Tilt); LP/HP/BP/Notch, frequency, Q, slope, routing, enabled and ids are untouched. With `dynamicRange`, a dynamic
    /// band's `dynamics.range` scales too (clamped to ≥0). Preamp is not a band property and is never touched here.
    static func scaledGains(_ baseline: [EQBand], percent: Double, dynamicRange: Bool = false) -> [EQBand] {
        let k = (percent.isFinite ? min(150, max(0, percent)) : 100) / 100
        return baseline.map { b in
            var n = b
            if b.kind.usesGain { n.gain = EQLimits.clamp(b.gain * k, EQLimits.gain) }
            if dynamicRange, [.peak, .lowShelf, .highShelf].contains(b.kind) { n.dynamics.range = max(0, b.dynamics.range * k) }
            return n
        }
    }

    /// Same on a channel's expert list, returning settings with preamp, mode, design, basic/tenBand untouched.
    static func scaledSettings(_ baseline: EQChannelSettings, percent: Double, dynamicRange: Bool = false) -> EQChannelSettings {
        var s = baseline
        s.expert = scaledGains(baseline.expert, percent: percent, dynamicRange: dynamicRange)
        return s
    }
}
