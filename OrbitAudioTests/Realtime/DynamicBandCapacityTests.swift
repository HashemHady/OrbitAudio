import Testing
import AVFoundation

/// T03: never lose a dynamic band. Capacity is computed from the active bands (linked and split), larger banks are
/// prepared before activation, unsafe sizes are rejected visibly and the previous sound keeps running.
struct DynamicBandCapacityTests {
    static let rate = 48_000.0

    static func tone(_ hz: Double, _ amp: Double, _ n: Int) -> [Float] { (0..<n).map { Float(amp * sin(2 * .pi * hz * Double($0) / rate)) } }
    static func level(_ x: ArraySlice<Float>) -> Double { 20 * log10(sqrt(x.reduce(0) { $0 + Double($1) * Double($1) } / Double(x.count)) * sqrt(2)) }
    static func freq(_ i: Int, _ n: Int) -> Double { 150 * pow(100, Double(i) / Double(max(1, n - 1))) }   // 150 Hz … 15 kHz

    /// `n` dynamic bells; only the last one can trigger (threshold −30, 2:1); the others sit at 0 dBFS.
    static func bands(_ n: Int) -> [EQBand] {
        (0..<n).map { i in
            var b = EQBand(kind: .peak, frequency: freq(i, n), gain: 0, q: 4)
            b.dynamics.enabled = true; b.dynamics.threshold = i == n - 1 ? -30 : 0; b.dynamics.ratio = 2; b.dynamics.range = 24
            b.dynamics.attack = 5; b.dynamics.release = 80
            return b
        }
    }
    static func linked(_ n: Int) -> EQState { var s = EQState(); s.autoHeadroom = false; s.left.mode = .expert; s.left.design = .matched; s.left.expert = bands(n); return s }
    static func split(_ l: Int, _ r: Int) -> EQState {
        var s = EQState(); s.autoHeadroom = false; s.setSeparated(true)
        s.left.mode = .expert; s.left.design = .matched; s.left.expert = bands(l)
        var right = s[.right]; right.mode = .expert; right.design = .matched; right.expert = bands(r); s[.right] = right
        return s
    }

    static func feed(_ d: DynamicEQ, _ l: inout [Float], _ r: inout [Float], from: Int = 0, to: Int? = nil, chunk: Int = 256) {
        var i = from; let end = to ?? l.count
        l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in
            while i < end { let m = min(chunk, end - i); d.process(a.baseAddress! + i, b.baseAddress! + i, m); i += m }
        } }
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let n = 96_000, tail = 60_000..<90_000

        // 1. Linked: 0, 16, 17, 32 dynamic bands. The final band must act and report its own gain change.
        for count in [0, 16, 17, 32] {
            let state = linked(count)
            precondition(DynamicEQ.requiredCapacity(state, rate: rate) == count)
            let d = DynamicEQ(capacity: max(DynamicEQ.defaultCapacity, DynamicEQ.requiredCapacity(state, rate: rate)))
            precondition(d.update(state, rate: rate) == nil, "\(count) bands rejected")
            let f = count == 0 ? 3_000 : freq(count - 1, count)
            let x = tone(f, 0.25, n)
            var l = x, r = x; feed(d, &l, &r)
            let g = level(l[tail]) - level(x[tail])
            if count == 0 {
                precondition(l == x && r == x, "no dynamic bands must be bit-transparent")
                print("PASS: 0 dynamic bands: bit-transparent")
            } else {
                precondition(abs(g + 9) < 0.35, "\(count) bands: final band gain \(g)")
                let id = state.left.expert[count - 1].id
                guard let shown = d.readout(id) else { fatalError("no readout for final of \(count)") }
                precondition(abs(shown - g) < 0.35 && abs(shown + 9) < 0.35, "readout \(shown) vs measured \(g)")
                precondition(state.left.expert.dropLast().allSatisfy { abs((d.readout($0.id) ?? 99)) < 0.5 }, "idle bands must read ~0")
                print(String(format: "PASS: %2d linked bands: final band %.2f dB (expected -9), readout %.2f dB", count, g, shown))
            }
        }

        // 2. Old capacity must refuse 17 instead of dropping the 17th band; previous sound is untouched.
        do {
            let small = DynamicEQ(capacity: 16), before = linked(16), tooMany = linked(17)
            precondition(small.update(before, rate: rate) == nil)
            let control = DynamicEQ(capacity: 16); control.update(before, rate: rate)
            let x = tone(freq(15, 16), 0.25, n)
            var l = x, r = x, cl = x, cr = x
            feed(small, &l, &r, to: 40_000); feed(control, &cl, &cr, to: 40_000)
            let result = small.update(tooMany, rate: rate)
            precondition(result == .needsCapacity(required: 17, available: 16), "got \(result)")
            feed(small, &l, &r, from: 40_000); feed(control, &cl, &cr, from: 40_000)
            precondition(l == cl && r == cr, "rejected update changed the running sound")
            precondition(abs(level(l[tail]) - level(x[tail]) + 9) < 0.35)
            print("PASS: 17th band is refused (needsCapacity 17>16), previous 16-band sound bit-identical")
        }

        // 3. Split L/R: capacity counts both sides. 0/0, 8/8, 9/8, 16/16; final band is the right channel's last.
        for (lc, rc) in [(0, 0), (8, 8), (9, 8), (16, 16)] {
            let state = split(lc, rc), need = lc + rc
            precondition(DynamicEQ.requiredCapacity(state, rate: rate) == need, "split \(lc)/\(rc) capacity")
            let d = DynamicEQ(capacity: max(DynamicEQ.defaultCapacity, need))
            precondition(d.update(state, rate: rate) == nil)
            if need == 0 { print("PASS: split 0/0 needs capacity 0"); continue }
            // Left silent-ish tone at its own final band; right carries its own final band tone.
            let fl = lc > 0 ? freq(lc - 1, lc) : 1_000, fr = rc > 0 ? freq(rc - 1, rc) : 1_000
            let xl = tone(fl, 0.25, n), xr = tone(fr, 0.25, n)
            var l = xl, r = xr; feed(d, &l, &r)
            let gl = level(l[tail]) - level(xl[tail]), gr = level(r[tail]) - level(xr[tail])
            if lc > 0 {
                precondition(abs(gl + 9) < 0.35, "split left final \(gl)")
                precondition(abs((d.readout(state.left.expert[lc - 1].id) ?? 99) + 9) < 0.35)
            }
            if rc > 0 {
                let rid = state[.right].expert[rc - 1].id
                precondition(abs(gr + 9) < 0.35, "split right final \(gr)")
                guard let shown = d.readout(rid) else { fatalError("no readout for right final band") }
                precondition(abs(shown - gr) < 0.35, "right readout \(shown) vs \(gr)")
            }
            // Right-band tone on the left channel must not trigger a right-only band.
            var l2 = tone(fr, 0.25, n), r2 = [Float](repeating: 0, count: n)
            let d2 = DynamicEQ(capacity: max(16, need)); d2.update(state, rate: rate); feed(d2, &l2, &r2)
            if rc > 0 && lc == 0 { precondition(l2 == tone(fr, 0.25, n), "right-only band leaked into left channel") }
            print(String(format: "PASS: split %2d/%-2d (capacity %2d): left final %.2f dB, right final %.2f dB", lc, rc, need, gl, gr))
        }

        // 4. Unsafe size: visible rejection, previous sound intact.
        do {
            let ok = linked(32), bad = linked(EQLimits.maxDynamicBands + 1)
            precondition(bad.dynamicRejection != nil && ok.dynamicRejection == nil && linked(EQLimits.maxDynamicBands).dynamicRejection == nil)
            print("PASS: rejection message: \(bad.dynamicRejection!)")
            let d = DynamicEQ(capacity: 32), control = DynamicEQ(capacity: 32)
            d.update(ok, rate: rate); control.update(ok, rate: rate)
            let x = tone(freq(31, 32), 0.25, n)
            var l = x, r = x, cl = x, cr = x
            feed(d, &l, &r, to: 30_000); feed(control, &cl, &cr, to: 30_000)
            precondition(d.update(bad, rate: rate) == .unsafe(required: 129, limit: 128))
            feed(d, &l, &r, from: 30_000); feed(control, &cl, &cr, from: 30_000)
            precondition(l == cl && r == cr, "unsafe update changed the running sound")
            print("PASS: 129 bands rejected as unsafe; running 32-band sound bit-identical")
            // Capacity requests are clamped, never overflow the allocation.
            precondition(DynamicEQ(capacity: 10_000).capacity == EQLimits.maxDynamicBands)

            // Import into an unsafe split state is refused and leaves the state untouched.
            var s = split(129, 0); let snapshot = s
            do { try s.importAutoEQ("Preamp: -3 dB\nFilter 1: ON PK Fc 1000 Hz Gain 2 dB Q 1", channel: .right); fatalError("import accepted") }
            catch { precondition(s == snapshot, "failed import mutated state"); print("PASS: import refused (\(error.localizedDescription.prefix(40))…), state untouched") }
            var good = linked(20); let ids = good.left.expert.map(\.id)
            try good.importAutoEQ("Preamp: -3 dB\nFilter 1: ON PK Fc 1000 Hz Gain 2 dB Q 1", channel: .left)
            precondition(good.left.expert.count == 1 && ids.count == 20 && good.dynamicRejection == nil)
        }

        // 5. Engine level: capacity is sized from the state before activation; apply() refuses what does not fit.
        do {
            let input = previewSound(rate: rate)
            var big = SceneState(); big.eq = linked(32)
            let s = try Space(rate: rate, state: big, preview: input, offline: true); defer { s.stop() }
            precondition(s.feed.dynamics.capacity == 32, "engine sized \(s.feed.dynamics.capacity)")
            precondition(s.apply(big), "apply of fitting state refused")
            var tooMany = big; tooMany.eq = linked(33)
            precondition(!s.apply(tooMany), "engine accepted bands beyond its prepared capacity")
            var legacy = SceneState(); legacy.eq = linked(3)
            let t = try Space(rate: rate, state: legacy, preview: input, offline: true); defer { t.stop() }
            precondition(t.feed.dynamics.capacity == 16, "legacy engines keep 16")
            var seventeen = legacy; seventeen.eq = linked(17)
            precondition(!t.apply(seventeen), "17 bands must wait for a rebuilt, larger engine")
            var unsafe = SceneState(); unsafe.eq = linked(EQLimits.maxDynamicBands + 1)
            do { _ = try Space(rate: rate, state: unsafe, preview: input, offline: true); fatalError("unsafe engine created") } catch {}
            print("PASS: engine capacity from active bands (32→32, 3→16); oversize apply refused; unsafe engine refused")
        }

        // 6. Legacy sound: states with ≤16 dynamic bands decode and sound as before; IDs survive a JSON round trip.
        do {
            let s = linked(5)
            let back = try JSONDecoder().decode(EQState.self, from: JSONEncoder().encode(s))
            precondition(back == s && back.left.expert.map(\.id) == s.left.expert.map(\.id))
            let a = DynamicEQ(), b = DynamicEQ(capacity: 16); a.update(s, rate: rate); b.update(back, rate: rate)
            let x = tone(freq(4, 5), 0.25, 24_000); var l1 = x, r1 = x, l2 = x, r2 = x
            feed(a, &l1, &r1); feed(b, &l2, &r2); precondition(l1 == l2 && r1 == r2)
            print("PASS: legacy ≤16-band state and UUIDs round-trip, identical sound")
        }
        print("DynamicBandCapacityTests PASS")
    }
}

extension DynamicBandCapacityTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Dynamic band capacity")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try DynamicBandCapacityTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "DynamicBandCapacityTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "DynamicBandCapacityTests-stderr.txt")
        }
    }
}
