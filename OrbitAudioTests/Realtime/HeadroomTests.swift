import Testing
import AVFoundation

/// T05: headroom and protection. Dynamic boost bands reserve their worst case (all open together, overlapping and
/// M/S-routed, minimum and linear phase); the limiter stays after master gain and is checked by an independent, longer
/// reconstruction meter; the detector is described as sample peak with decay; quiet bypass is a pure delay.

/// Independent 16× true-peak meter, Kaiser sinc with ±128 taps (the limiter detects at 8× with 64 taps).
func reconstructedPeakDB(_ x: [Float], from start: Int = 0) -> Double {
    let half = 128, over = 16
    func i0(_ v: Double) -> Double { var s = 1.0, t = 1.0, k = 1.0; while t > 1e-12 * s { t *= (v / (2 * k)) * (v / (2 * k)); s += t; k += 1 }; return s }
    let norm = i0(10)
    func kaiser(_ t: Double) -> Double { let r = t / Double(half + 1); return abs(r) < 1 ? i0(10 * sqrt(1 - r * r)) / norm : 0 }
    let table: [[Double]] = (0..<over).map { p in (-half...half).map { j in let t = Double(p) / Double(over) - Double(j); return (t == 0 ? 1 : sin(.pi * t) / (.pi * t)) * kaiser(t) } }
    var peak = 0.0
    x.withUnsafeBufferPointer { xp in
        for m in max(start, half)..<(x.count - half - 1) {
            peak = max(peak, Double(abs(xp[m])))
            for p in 1..<over { var acc = 0.0; for k in 0...(2 * half) { acc += table[p][k] * Double(xp[m + k - half]) }; peak = max(peak, abs(acc)) }
        }
    }
    return 20 * log10(max(1e-12, peak))
}

struct HeadroomTests {
    static let rate = 48_000.0

    static func tone(_ hz: Double, _ amp: Double, _ n: Int) -> [Float] { (0..<n).map { Float(amp * sin(2 * .pi * hz * Double($0) / rate)) } }
    static func peakDB(_ x: ArraySlice<Float>) -> Double { 20 * log10(Double(x.map { abs($0) }.max() ?? 0)) }

    static func band(_ hz: Double, range: Double, boost: Bool, routing: EQRouting = .stereo) -> EQBand {
        var b = EQBand(kind: .peak, frequency: hz, gain: 0, q: 4); b.routing = routing
        b.dynamics.enabled = true; b.dynamics.threshold = -90; b.dynamics.ratio = 20; b.dynamics.range = range; b.dynamics.boost = boost
        b.dynamics.attack = 1; b.dynamics.release = 50
        return b
    }
    static func state(_ bands: [EQBand], phase: EQPhase = .minimum, midSide: Bool = false) -> EQState {
        var s = EQState(); s.autoHeadroom = true; s.phase = phase; s.left.mode = .expert; s.left.design = .matched; s.left.expert = bands
        return s
    }

    /// Renders through the real Feed (static EQ or linear phase → dynamic EQ), optionally returning both channels.
    static func render(_ eq: EQState, _ l: [Float], _ r: [Float]) throws -> (l: [Float], r: [Float]) {
        var scene = SceneState(); scene.eq = eq
        let space = try Space(rate: rate, state: scene, preview: nil, offline: true); defer { space.stop() }
        let feed = space.feed, n = 512, out = UnsafeMutablePointer<Float>.allocate(capacity: n); defer { out.deallocate() }
        var ol = [Float](), or = [Float](), clock = 0.0
        var i = 0, pulled = 0
        while i + n <= l.count {
            l.withUnsafeBufferPointer { a in r.withUnsafeBufferPointer { b in feed.push(a.baseAddress! + i, b.baseAddress! + i, n) } }
            if i >= n {
                feed.pull(clock, n, 0, out); ol += UnsafeBufferPointer(start: out, count: n)
                feed.pull(clock, n, 1, out); or += UnsafeBufferPointer(start: out, count: n); clock += Double(n); pulled += 1
            }
            i += n
        }
        return (ol, or)
    }

    static func runLimiter(_ k: TruePeakLimiterKernel, _ l: [Float], _ r: [Float]) -> ([Float], [Float]) {
        var l = l, r = r, i = 0
        while i < l.count {
            let n = min(512, l.count - i)
            l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: lp.baseAddress! + i)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: rp.baseAddress! + i)
                k.process(list, frames: n); free(list.unsafeMutablePointer)
            } }
            i += n
        }
        return (l, r)
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let n = 96_000
        let full = tone(997, 0.89, n)          // −1 dBFS, right at the band centres

        // 1. Overlapping boost bands reserve the sum of their ranges; with them open the output stays at or below 0 dBFS.
        for (title, phase) in [("minimum", EQPhase.minimum), ("linear", EQPhase.linear)] {
            let eq = state((0..<4).map { _ in band(1_000, range: 6, boost: true) }, phase: phase)
            let a = eq.analysis(rate: rate)
            precondition(abs(a.dynamicReserve - 24) < 0.6, "\(title): reserve \(a.dynamicReserve)")
            precondition(abs(a.offset + a.peak) < 1e-9 && a.peak > 20, "\(title): offset \(a.offset) peak \(a.peak)")
            let (l, r) = try render(eq, full, full)
            let tail = (n / 2)..<(l.count - 2_048)
            let peak = max(peakDB(l[tail]), peakDB(r[tail]))
            let unprotected = peak + a.dynamicReserve   // what the old nominal-only headroom would have let through
            precondition(peak <= 0.3, "\(title): output \(peak) dBFS with all bands open")
            print(String(format: "PASS: 4 overlapping +6 dB dynamic boosts (%@ phase): reserve %.2f dB, offset %.2f dB, output peak %.2f dBFS with bands open (nominal-only headroom would give ≈ %+.1f)", title, a.dynamicReserve, a.offset, peak, unprotected))
        }

        // 2. Cut-mode dynamic bands reserve nothing; static-only scenes are unchanged.
        do {
            let cut = state([band(1_000, range: 12, boost: false)]), a = cut.analysis(rate: rate)
            precondition(a.dynamicReserve == 0 && a.offset == 0, "cut-mode reserve \(a.dynamicReserve), offset \(a.offset)")
            var staticOnly = state([]); staticOnly.left.expert = [EQBand(kind: .peak, frequency: 1_000, gain: 6, q: 4)]
            let s = staticOnly.analysis(rate: rate)
            precondition(s.dynamicReserve == 0 && abs(s.peak - 6) < 0.3, "static peak \(s.peak)")
            print(String(format: "PASS: cut-mode dynamic reserve 0 (offset %.2f); static-only +6 dB peak %.2f dB, reserve 0", a.offset, s.peak))
        }

        // 3. M/S routed: a mid band reserves its range for mono content, and mono program stays below 0 dBFS.
        do {
            let eq = state([band(1_000, range: 9, boost: true, routing: .mid), band(1_000, range: 9, boost: true, routing: .mid)], midSide: true)
            let a = eq.analysis(rate: rate)
            precondition(abs(a.dynamicReserve - 18) < 0.6, "M/S reserve \(a.dynamicReserve)")
            let (l, r) = try render(eq, full, full)
            let peak = max(peakDB(l[(n / 2)..<(l.count - 2_048)]), peakDB(r[(n / 2)..<(r.count - 2_048)]))
            precondition(peak <= 0.3, "M/S output \(peak) dBFS")
            // Side-only content is untouched by mid bands, so the reserve is conservative there (reported).
            print(String(format: "PASS: 2 mid-routed +9 dB dynamic boosts: reserve %.2f dB, mono output peak %.2f dBFS", a.dynamicReserve, peak))
        }

        // 4. Detector description is honest: sample peak with decay, in code comments and README.
        do {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let dynamics = try String(contentsOf: root.appendingPathComponent("OrbitAudio/Audio/EQ/Dynamics.swift"), encoding: .utf8)
            let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
            precondition(dynamics.contains("Sample-peak detector (not true peak)") && !dynamics.contains("true-peak detection"), "Dynamics.swift description")
            precondition(readme.contains("sample-peak detector") && !readme.contains("true-peak detection with a 20 ms hold"), "README description")
            print("PASS: dynamic detector documented as sample peak with exponential decay")
        }

        // 5. Output protection after master gain: independent 16×/257-tap meter against the limiter's 8×/64-tap detector.
        var settings = LimiterSettings()    // ceiling −1 dBTP
        func fresh() -> TruePeakLimiterKernel { let k = TruePeakLimiterKernel(); k.prepare(rate: rate, channels: 2, maxFrames: 512); k.set(settings); return k }
        let latency = fresh().latencySamples
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 11) % 2_000_000 - 1_000_000) / 1_000_000 }
        do {
            // Band-limited hot program: summed tones (inter-sample overs) through a +12 dB EQ, i.e. +12 dB hotter than the ceiling.
            let hz: [Double] = [997, 3_113, 7_307, 11_999, 15_101, 17_393]
            let prog = (0..<n).map { i in Float(hz.enumerated().reduce(0.0) { $0 + 0.16 * sin(2 * .pi * $1.element * Double(i) / rate + Double($1.offset)) }) }
            var eq = EQState(); eq.autoHeadroom = false; eq.left.expert = [EQBand(kind: .peak, frequency: 3_000, gain: 12, q: 0.5)]; eq.left.mode = .expert
            let (el, er) = try render(eq, prog, prog)
            let inTP = reconstructedPeakDB(el)
            let (ol, orr) = runLimiter(fresh(), el, er)
            let outTP = max(reconstructedPeakDB(ol, from: latency), reconstructedPeakDB(orr, from: latency))
            print(String(format: "  hot band-limited program after EQ: reconstructed peak %+.2f dBTP → limiter output %+.2f dBTP (ceiling −1.00)", inTP, outTP))
            precondition(inTP > 4 && outTP <= -1 + 0.1, "overshoot: out \(outTP)")
            print(String(format: "PASS: −1 dBTP ceiling held within 0.1 dB (measured overshoot %+.3f dB) by the independent 16×/257-tap meter", max(0, outTP + 1)))

            // Worst-case full-band noise to Nyquist: published separately, not a claim.
            let nl = (0..<n).map { _ in noise() * 1.6 }, nr = (0..<n).map { _ in noise() * 1.6 }
            let (sl, sr) = runLimiter(fresh(), nl, nr)
            let worst = max(reconstructedPeakDB(sl, from: latency), reconstructedPeakDB(sr, from: latency))
            print(String(format: "STRESS (not a pass criterion): full-band white noise to Nyquist, ceiling −1 dBTP → measured %+.2f dBTP (overshoot %+.2f dB)", worst, worst + 1))
        }

        // 6. No hidden limiter gain on quiet bypass: below the ceiling the limiter is an exact delay and reports 0 dB.
        do {
            let q = (0..<n).map { _ in noise() * 0.25 }
            let k = fresh(); let (o, _) = runLimiter(k, q, q)
            precondition(Array(o[latency...]) == Array(q[..<(n - latency)]), "quiet signal altered by the limiter")
            precondition(k.reduction == 0, "limiter reports gain reduction \(k.reduction) on quiet input")
            var off = settings; off.enabled = false; settings = off
            let (b, _) = runLimiter(fresh(), q, q)
            precondition(Array(b[latency...]) == Array(q[..<(n - latency)]), "disabled limiter altered the signal")
            print("PASS: quiet bypass: limiter on and off both an exact \(latency)-sample delay, 0 dB reduction")
        }

        // 7. Headroom analysis cost with the largest supported dynamic bank (runs off the render thread, on every edit).
        do {
            let bands = (0..<EQLimits.maxDynamicBands).map { i in band(60 * pow(300, Double(i) / 127), range: 3, boost: i % 2 == 0) }
            for phase in [EQPhase.minimum, EQPhase.linear] {
                let eq = state(bands, phase: phase)
                var best = Double.infinity
                for _ in 0..<3 { let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); _ = eq.analysis(rate: rate); best = min(best, Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6) }
                print(String(format: "PROFILE: EQState.analysis, 128 dynamic bands (%@ phase): best of 3 %.2f ms (off the render thread)", phase == .minimum ? "minimum" : "linear", best))
                precondition(best < 100, "analysis too slow: \(best) ms")
            }
        }
        // 8. Level match + dynamic boost cannot bypass the headroom reserve; legacy (non-boost) level match is unchanged.
        do {
            // Legacy: static +6 dB boost and cut-mode dynamics. Level match is exactly -average (peak may exceed 0: limiter's job).
            var staticEQ = state([]); staticEQ.left.expert = [EQBand(kind: .peak, frequency: 1_000, gain: 6, q: 4)]; staticEQ.levelMatch = true
            let sa = staticEQ.analysis(rate: rate)
            precondition(sa.dynamicReserve == 0 && abs(sa.offset + sa.average) < 1e-12, "legacy static level match changed: offset \(sa.offset) average \(sa.average)")
            var cut = state([band(1_000, range: 12, boost: false)]); cut.levelMatch = true
            let ca = cut.analysis(rate: rate)
            precondition(ca.dynamicReserve == 0 && abs(ca.offset + ca.average) < 1e-12, "legacy cut-mode level match changed: offset \(ca.offset)")
            print(String(format: "PASS: legacy level match unchanged without dynamic boost (static +6: offset %.3f = −average %.3f; cut-mode offset %.3f)", sa.offset, -sa.average, ca.offset))

            // Dynamic boost + level match + auto headroom: with every band open the output stays at or below 0 dBFS.
            for (title, phase) in [("minimum", EQPhase.minimum), ("linear", EQPhase.linear)] {
                var eq = state((0..<4).map { _ in band(1_000, range: 6, boost: true) }, phase: phase)
                eq.levelMatch = true
                let a = eq.analysis(rate: rate)
                precondition(a.dynamicReserve > 20, "\(title): reserve \(a.dynamicReserve)")
                precondition(a.offset <= -a.peak + 1e-9, "\(title): level match offset \(a.offset) bypasses headroom (peak \(a.peak))")
                let (l, r) = try render(eq, full, full)
                let tail = (n / 2)..<(l.count - 2_048)
                let peak = max(peakDB(l[tail]), peakDB(r[tail]))
                precondition(peak <= 0.3, "\(title): level match + dynamic boost output \(peak) dBFS")
                print(String(format: "PASS: level match + 4 dynamic +6 dB boosts (%@): offset %.2f dB (−average alone would be %.2f), output peak %.2f dBFS", title, a.offset, -a.average, peak))
            }
            // Auto headroom off is the user's explicit choice (no reserve without level match either); level match still adds the reserve.
            var manual = state([band(1_000, range: 6, boost: true)]); manual.levelMatch = true; manual.autoHeadroom = false
            let m = manual.analysis(rate: rate)
            precondition(abs(m.offset - (-m.average - m.dynamicReserve)) < 1e-9, "manual: offset \(m.offset)")
            print(String(format: "PASS: level match with auto headroom off: offset = −average − dynamic reserve (%.2f dB)", m.offset))
        }
        print("HeadroomTests PASS")
    }
}

extension HeadroomTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Headroom")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try HeadroomTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "HeadroomTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "HeadroomTests-stderr.txt")
        }
    }
}
