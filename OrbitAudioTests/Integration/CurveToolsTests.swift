import Testing
import Foundation

// Synthetic-only smoke for CurveEditor (T10/T12).
struct CurveToolsTests {
    static func main() {
        precondition(CurveEditor.frequencyLabel(440) == "440 Hz" && CurveEditor.frequencyLabel(1250) == "1.25 kHz" && CurveEditor.frequencyLabel(.nan) == "—")
        precondition(CurveEditor.noteLabel(440) == "A4" && CurveEditor.noteLabel(261.6256) == "C4" && CurveEditor.note(1)  == nil)

        // Peak ID: synthesize a +9 dB bell at 1 kHz, Q 4.
        let hz = (0...400).map { 20 * pow(1_000, Double($0) / 400) }
        let src = EQBand(kind: .peak, frequency: 1_000, gain: 9, q: 4)
        let db = hz.map { src.targetDB(hz: $0, rate: 48_000, design: .matched) }
        let pk = CurveEditor.peaks(hz: hz, db: db)
        precondition(pk.count == 1 && abs(log2(pk[0].frequency / 1_000)) < 0.03 && pk[0].q > 2.5 && pk[0].q < 6, "peak \(pk)")
        let pb = CurveEditor.band(for: pk[0])
        precondition(pb.gain < -8 && pb.q == pk[0].q)

        // Fit: two bells recovered within tolerance; bounded count; flat curve gives no bands.
        let a = EQBand(kind: .peak, frequency: 200, gain: -6, q: 2), b = EQBand(kind: .peak, frequency: 4_000, gain: 5, q: 3)
        let pts = hz.map { (hz: $0, db: a.targetDB(hz: $0, rate: 48_000, design: .matched) + b.targetDB(hz: $0, rate: 48_000, design: .matched)) }
        let fit = CurveEditor.fit(points: pts, maxBands: 6, tolerance: 1.0)!
        precondition(fit.bands.count <= 6 && fit.maxError < fit.initialMaxError && fit.withinTolerance, "fit \(fit.maxError) n=\(fit.bands.count)")
        let tiny = CurveEditor.fit(points: pts, maxBands: 1, tolerance: 0.01)!
        precondition(tiny.bands.count <= 1 && !tiny.withinTolerance)
        precondition(CurveEditor.fit(points: hz.map { ($0, 0.0) })!.bands.isEmpty && CurveEditor.fit(points: [(100, 0)]) == nil)

        // Group drag clamps shared delta and keeps spacing.
        var l = EQBand(kind: .lowShelf, frequency: 100, gain: 20), h = EQBand(kind: .peak, frequency: 10_000, gain: -3), x = EQBand(kind: .lowPass, frequency: 5_000)
        let other = EQBand(frequency: 777, gain: 1)
        l.routing = .mid
        let d = CurveEditor.dragGroup([l, h, x, other], ids: [l.id, h.id, x.id], octaves: 5, gainDB: 10)
        precondition(abs(d.gainDB - 4) < 1e-9 && abs(d.octaves - log2(24_000.0 / 10_000)) < 1e-9)
        precondition(abs(d.bands[1].frequency / d.bands[0].frequency - 100) < 1e-6 && d.bands[2].gain == 0 && d.bands[3] == other && d.bands[0].routing == .mid)
        precondition(CurveEditor.dragGroup([l], ids: [], octaves: 1, gainDB: 1).bands == [l])

        // Paste: fresh unique ids, routing/dynamics retained.
        var dyn = EQBand(frequency: 500, gain: 4); dyn.routing = .side; dyn.dynamics.enabled = true
        let p = CurveEditor.paste([dyn, dyn], into: [dyn])
        precondition(Set(p.bands.map(\.id)).count == 3 && p.newIDs.count == 2 && p.bands[1].routing == .side && p.bands[2].dynamics.enabled)

        // Gain scale: non-compounding, 0–150, preserves non-gain filters/preamp.
        var s = EQChannelSettings(); s.preamp = -4; s.expert = [l, h, x, dyn]; s.expert[3].dynamics.range = 8
        let base = s
        let s50 = CurveEditor.scaledSettings(base, percent: 50, dynamicRange: true)
        let s150 = CurveEditor.scaledSettings(base, percent: 150)
        precondition(s50.expert[0].gain == 10 && s50.expert[1].gain == -1.5 && s50.expert[3].dynamics.range == 4 && s50.preamp == -4)
        precondition(s50.expert[2] == x && s150.expert[0].gain == 24 && s150.expert[3].dynamics.range == 8)
        precondition(CurveEditor.scaledSettings(base, percent: 100) == base && CurveEditor.scaledSettings(base, percent: 999).expert[1].gain == -4.5)
        precondition(CurveEditor.scaledGains(base.expert, percent: 0).allSatisfy { !$0.kind.usesGain || $0.gain == 0 })
        // EQState intensity: default-safe, non-compounding, saved gains untouched, round-trips.
        var st = EQState(); st.left.mode = .expert; st.left.expert = [l, h]
        precondition(st.intensity == 100 && st.chains.0 == st.left)
        st.intensity = 50; _ = st.chains; st.intensity = 50
        precondition(st.chains.0.expert[0].gain == 10 && st.left.expert[0].gain == 20)
        st.intensity = 150; precondition(st.chains.0.expert[1].gain == -4.5)
        let back = try! JSONDecoder().decode(EQState.self, from: JSONEncoder().encode(st))
        precondition(back.intensity == 150 && back == st)
        let legacy = try! JSONDecoder().decode(EQState.self, from: Data("{}".utf8))
        precondition(legacy.intensity == 100 && !legacy.intensityRange)

        // T10 shelf: freehand low-shelf stroke (+6 dB below ~200 Hz) fits to editable bands with reported error.
        let shelf = EQBand(kind: .lowShelf, frequency: 200, gain: 6, q: 0.707)
        let sp = hz.map { (hz: $0, db: shelf.targetDB(hz: $0, rate: 48_000, design: .matched)) }
        let sf = CurveEditor.fit(points: sp, maxBands: 6, tolerance: 1.0)!
        precondition(!sf.bands.isEmpty && sf.bands.count <= 6 && sf.withinTolerance && sf.maxError < sf.initialMaxError / 3, "shelf fit \(sf.maxError) n=\(sf.bands.count)")
        precondition(Set(sf.bands.map(\.id)).count == sf.bands.count && sf.bands.allSatisfy { $0.kind == .peak && $0.routing == EQBand().routing })
        // 1 kHz peak grabbed among a second band: strongest peak is the 1 kHz one; adding it as a cut nulls it.
        let noisy = hz.map { f in src.targetDB(hz: f, rate: 48_000, design: .matched) + EQBand(kind: .peak, frequency: 6_000, gain: 3, q: 4).targetDB(hz: f, rate: 48_000, design: .matched) }
        let np = CurveEditor.peaks(hz: hz, db: noisy)
        precondition(np.count == 2 && abs(log2(np[0].frequency / 1_000)) < 0.03 && abs(np[0].db - 9) < 0.3)
        let cut = CurveEditor.band(for: np[0], gain: -9)
        precondition(abs(noisy[hz.firstIndex { $0 >= 1_000 }!] + cut.targetDB(hz: hz.first { $0 >= 1_000 }!, rate: 48_000, design: .matched)) < 3)
        // Group drag at extreme gains is clamped, undoable by applying the original array, and never compounds past limits.
        let ex = [EQBand(kind: .peak, frequency: 10, gain: EQLimits.gain.upperBound), EQBand(kind: .peak, frequency: 20_000, gain: -EQLimits.gain.upperBound)]
        let ids = Set(ex.map(\.id))
        var cur = ex
        for _ in 0..<5 { cur = CurveEditor.dragGroup(cur, ids: ids, octaves: -3, gainDB: 40).bands }
        precondition(cur.allSatisfy { EQLimits.frequency.contains($0.frequency) && EQLimits.gain.contains($0.gain) } && cur[0].gain == EQLimits.gain.upperBound && cur[0].frequency == ex[0].frequency)
        let back1 = CurveEditor.dragGroup(ex, ids: ids, octaves: 1, gainDB: 0)
        precondition(back1.octaves <= 1 && back1.bands.map(\.id) == ex.map(\.id) && ex[0].frequency == 10)
        // Extreme intensity: max-gain bands clamp at 150%, repeated scaling from baseline is idempotent, 0% then 100% restores.
        let xb = [EQBand(kind: .peak, frequency: 1_000, gain: EQLimits.gain.upperBound), EQBand(kind: .highShelf, frequency: 8_000, gain: EQLimits.gain.lowerBound)]
        var xs = EQChannelSettings(); xs.expert = xb
        var last = xs
        for pct in [150.0, 0, 150, 75, 150, 100] { last = CurveEditor.scaledSettings(xs, percent: pct) }
        precondition(last == xs && CurveEditor.scaledGains(xb, percent: 150).allSatisfy { EQLimits.gain.contains($0.gain) } && CurveEditor.scaledGains(xb, percent: 150)[0].gain == EQLimits.gain.upperBound)
        precondition(CurveEditor.scaledGains(xb, percent: .nan) == xb && CurveEditor.scaledGains(xb, percent: -50).allSatisfy { $0.gain == 0 })
        print("PASS: CurveEditor labels, peaks, fit (max err \(String(format: "%.2f", fit.maxError)) dB, \(fit.bands.count) bands), drag, paste, scale")
    }
}

extension CurveToolsTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Curve tools")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { CurveToolsTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "CurveToolsTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "CurveToolsTests-stderr.txt")
        }
    }
}
