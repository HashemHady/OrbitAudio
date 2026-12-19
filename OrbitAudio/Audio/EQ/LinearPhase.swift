import Accelerate
import Foundation
import Synchronization

// MARK: - Linear-phase FIR design

enum FIRDesign {
    /// Log-spaced design grid, 1 Hz … Nyquist.
    static func logGrid(rate: Double, points: Int = 4_096) -> [Double] {
        let top = rate * 0.5
        return (0..<points).map { pow(top, Double($0) / Double(points - 1)) }
    }

    /// Symmetric (exactly linear-phase) FIR of `taps` (power of two) whose magnitude follows `db` sampled on `grid`.
    /// Frequency sampling on a 4× finer FFT grid, centred at taps/2, Kaiser-windowed (β = `beta`). h[0] = 0 so the
    /// filter is symmetric about taps/2 (group delay exactly taps/2 samples).
    static func make(taps n: Int, rate: Double, grid: [Double], db: [Double], beta: Double = 7, window: OrbitWindow? = nil) -> [Float] {
        precondition(grid.count == db.count)
        return design(taps: n, rate: rate, grid: grid, beta: beta, window: window) { f, logF in
            interpolateDB(f, grid: grid, logF: logF, db: db)
        } ?? [Float](repeating: 0, count: n)
    }

    /// Offline-prototype linear-phase FIR design using a selectable `OrbitWindow`.
    /// Uses the existing 4× frequency-sampling FFT and log-frequency dB interpolation, applying
    /// `OrbitWindow.weights(count: n + 1, beta: beta)` at index `n / 2 + m` so `h[0] = 0` and
    /// `h[n / 2 + m] == h[n / 2 - m]` for `1 <= m < n / 2` (exact symmetry about `n / 2`, even response).
    /// Returns `nil` when parameters fall outside the supported lab bounds.
    static func makeLab(taps n: Int, rate: Double, grid: [Double], db: [Double], window: OrbitWindow, beta: Double) -> [Float]? {
        guard (1_024...131_072).contains(n), n & (n - 1) == 0 else { return nil }
        guard EQLimits.rateIsValid(rate) else { return nil }
        guard Double(EQPhase.block + n / 2) <= 0.5 * rate else { return nil }
        guard grid.count >= 2, grid.count == db.count else { return nil }
        var previous = 0.0
        for i in grid.indices {
            let f = grid[i], v = db[i]
            guard f.isFinite, f > previous, v.isFinite, (-300.0...60.0).contains(v) else { return nil }
            previous = f
        }
        return design(taps: n, rate: rate, grid: grid, beta: beta, window: window) { f, logF in
            interpolateDB(f, grid: grid, logF: logF, db: db)
        }
    }

    /// Like `make` but for a signed linear amplitude (T14 cross terms can be negative), interpolated linearly in
    /// log-frequency. Zero-phase real response, same symmetric FIR construction.
    static func makeSigned(taps n: Int, rate: Double, grid: [Double], amplitude a: [Double], beta: Double = 7, window: OrbitWindow? = nil) -> [Float] {
        precondition(grid.count == a.count)
        return design(taps: n, rate: rate, grid: grid, beta: beta, window: window) { f, logF in
            guard f > grid[0] else { return Float(a[0]) }
            let x = log(f)
            var lo = 0, hi = grid.count - 1
            if x >= logF[hi] { return Float(a[hi]) }
            while hi - lo > 1 { let mid = (lo + hi) / 2; if logF[mid] <= x { lo = mid } else { hi = mid } }
            let t = (x - logF[lo]) / (logF[hi] - logF[lo])
            return Float(a[lo] + (a[hi] - a[lo]) * t)
        } ?? [Float](repeating: 0, count: n)
    }

    private static func interpolateDB(_ f: Double, grid: [Double], logF: [Double], db: [Double]) -> Float {
        guard f > grid[0] else { return Float(pow(10, max(-150, db[0]) / 20)) }
        let x = log(f)
        var lo = 0, hi = grid.count - 1
        if x >= logF[hi] { return Float(pow(10, max(-150, db[hi]) / 20)) }
        while hi - lo > 1 { let mid = (lo + hi) / 2; if logF[mid] <= x { lo = mid } else { hi = mid } }
        let t = (x - logF[lo]) / (logF[hi] - logF[lo])
        return Float(pow(10, max(-150, db[lo] + (db[hi] - db[lo]) * t) / 20))
    }

    private static func design(taps n: Int, rate: Double, grid: [Double], beta: Double, window: OrbitWindow? = nil, _ sample: (Double, [Double]) -> Float) -> [Float]? {
        precondition(n >= 64 && n & (n - 1) == 0 && grid.count > 1)
        let g = 4 * n, log2g = vDSP_Length(log2(Double(g)).rounded())
        guard let setup = vDSP_create_fftsetup(log2g, FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }
        let logF = grid.map { log($0) }
        func magnitude(_ f: Double) -> Float { sample(f, logF) }
        var re = [Float](repeating: 0, count: g / 2), im = re
        for k in 0..<(g / 2) { re[k] = magnitude(Double(k) * rate / Double(g)) }
        im[0] = magnitude(rate / 2)
        var h0 = [Float](repeating: 0, count: g)
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            vDSP_fft_zrip(setup, &split, 1, log2g, FFTDirection(FFT_INVERSE))
            h0.withUnsafeMutableBufferPointer { o in
                o.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: g / 2) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(g / 2)) }
            }
        } }
        let half = n / 2, scale = 1 / Double(g)
        var h = [Float](repeating: 0, count: n)
        if let window {
            let weights = window.weights(count: n + 1, beta: beta)
            guard weights.count == n + 1 else { return nil }
            for m in 0..<half {
                let w = weights[half + m]
                // Average the two halves so the result is exactly even (bit-identical mirror).
                let v = Float(0.5 * (Double(h0[m]) + Double(h0[(g - m) % g])) * scale * w)
                h[half + m] = v
                if m > 0 { h[half - m] = v }
            }
        } else {
            func i0(_ v: Double) -> Double { var s = 1.0, t = 1.0, k = 1.0; while t > 1e-14 * s { t *= (v / (2*k)) * (v / (2*k)); s += t; k += 1 }; return s }
            let norm = i0(beta)
            for m in 0..<half {
                let r = Double(m) / Double(half)
                let w = i0(beta * sqrt(max(0, 1 - r * r))) / norm
                // Average the two halves so the result is exactly even (bit-identical mirror).
                let v = Float(0.5 * (Double(h0[m]) + Double(h0[(g - m) % g])) * scale * w)
                h[half + m] = v
                if m > 0 { h[half - m] = v }
            }
        }
        return h
    }
}

// MARK: - Uniformly partitioned convolution

/// Stereo linear-phase EQ. Call `update` from one producer (main thread) and `process` from one render thread.
/// Latency = block + taps/2 samples, constant (bypass included). Filter changes crossfade over one block.
final class LinearPhaseEQ: @unchecked Sendable {
    let taps: Int, rate: Double, block = EQPhase.block, partitions: Int
    private let fftSize: Int, log2n: vDSP_Length, setup: FFTSetup
    private let slotLength: Int                       // partitions × block, per channel
    // 4 slots × 4 filters: 0 L←L, 1 R←R, 2 L←R, 3 R←L (cross terms only for M/S).
    private let slotRe: UnsafeMutablePointer<Float>
    private let slotIm: UnsafeMutablePointer<Float>
    private let slotCross = UnsafeMutablePointer<Bool>.allocate(capacity: 4)
    private let mailbox = Atomic<Int>(1)
    private static let dirty = 4
    private var back = 2                              // producer only
    private var current = 0, spare = 3                // render only
    private var hasFilter = false

    private let input: UnsafeMutablePointer<Float>, previous: UnsafeMutablePointer<Float>, output: UnsafeMutablePointer<Float>
    private let fdlRe: UnsafeMutablePointer<Float>, fdlIm: UnsafeMutablePointer<Float>
    private let time: UnsafeMutablePointer<Float>, accRe: UnsafeMutablePointer<Float>, accIm: UnsafeMutablePointer<Float>
    private let fade: UnsafeMutablePointer<Float>
    private var fill = 0, position = 0

    var latencySamples: Int { block + taps / 2 }

    init(phase: EQPhase, rate: Double, impulseCapacity: Int? = nil) {
        self.rate = rate
        taps = max(EQPhase.block, impulseCapacity ?? phase.taps(rate: rate))
        precondition(taps % EQPhase.block == 0)
        partitions = taps / EQPhase.block
        fftSize = 2 * EQPhase.block
        log2n = vDSP_Length(log2(Double(2 * EQPhase.block)).rounded())
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        slotLength = partitions * block
        slotRe = .allocate(capacity: 16 * slotLength); slotRe.initialize(repeating: 0, count: 16 * slotLength)
        slotIm = .allocate(capacity: 16 * slotLength); slotIm.initialize(repeating: 0, count: 16 * slotLength)
        slotCross.initialize(repeating: false, count: 4)
        input = .allocate(capacity: 2 * block); input.initialize(repeating: 0, count: 2 * block)
        previous = .allocate(capacity: 2 * block); previous.initialize(repeating: 0, count: 2 * block)
        output = .allocate(capacity: 2 * block); output.initialize(repeating: 0, count: 2 * block)
        fdlRe = .allocate(capacity: 2 * slotLength); fdlRe.initialize(repeating: 0, count: 2 * slotLength)
        fdlIm = .allocate(capacity: 2 * slotLength); fdlIm.initialize(repeating: 0, count: 2 * slotLength)
        time = .allocate(capacity: 2 * block); time.initialize(repeating: 0, count: 2 * block)
        accRe = .allocate(capacity: 3 * block); accRe.initialize(repeating: 0, count: 3 * block)
        accIm = .allocate(capacity: 3 * block); accIm.initialize(repeating: 0, count: 3 * block)
        fade = .allocate(capacity: block)
        for i in 0..<block { fade[i] = Float(i + 1) / Float(block) }
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        for p in [slotRe, slotIm, input, previous, output, fdlRe, fdlIm, time, accRe, accIm, fade] { p.deallocate() }
        slotCross.deallocate()
    }

    /// Designs both channel FIRs for `state` (preamp, headroom/level offset and bypass included) and publishes them.
    func update(_ state: EQState, rate: Double) {
        if let firs = design(state, rate: rate) { publish(firs) }
    }

    /// Frames until the next internal block completes (render thread only). After a `process` call it equals `block`
    /// exactly when that call just completed a block, i.e. when any pending filter was adopted.
    var framesToBoundary: Int { block - fill }

    /// The slow part of `update` (frequency-sampled design of every FIR). Pure: touches no shared state, so it can run
    /// before the scene gate is held and the render thread keeps the previous scene meanwhile. Nil on a rate mismatch.
    func design(_ state: EQState, rate: Double) -> [[Float]]? {
        guard abs(rate - self.rate) < 0.5 else { return nil }
        let window = state.labWindow.flatMap(OrbitWindow.init(rawValue:))
        let grid = FIRDesign.logGrid(rate: rate)
        var firs: [[Float]] = []
        if !state.enabled {
            let flat = FIRDesign.make(taps: taps, rate: rate, grid: grid, db: [Double](repeating: 0, count: grid.count), window:window)
            firs = [flat, flat]
        } else {
            let offset = state.analysis(rate: rate).offset
            func fir(_ s: EQChannelSettings) -> [Float] {
                let pre = EQLimits.clamp(s.preamp, EQLimits.preamp) + offset
                return FIRDesign.make(taps: taps, rate: rate, grid: grid, db: s.targetDB(grid, rate: rate).map { $0 + pre },window:window)
            }
            let (a, b) = state.chains
            if state.orderedRouting {
                // Ordered L/R/M/S + parallel groups: a real 2×2 zero-phase matrix of symmetric FIRs.
                let pre = pow(10, (EQLimits.clamp(a.preamp, EQLimits.preamp) + offset) / 20)
                return EQRoutePlan.linearAmplitudes(a, grid: grid, rate: rate).map { amp in
                    FIRDesign.makeSigned(taps: taps, rate: rate, grid: grid, amplitude: amp.map { $0 * pre },window:window)
                }
            }
            if state.midSide {
                // L = M' + S', R = M' − S' with M = (L+R)/2, S = (L−R)/2  ⇒  direct (hM+hS)/2, cross (hM−hS)/2.
                let m = fir(a), sd = fir(b)
                let direct = zip(m, sd).map { ($0 + $1) * 0.5 }, cross = zip(m, sd).map { ($0 - $1) * 0.5 }
                return [direct, direct, cross, cross]
            }
            let left = fir(a)
            firs = [left, state.separated ? fir(b) : left]
        }
        return firs
    }

    /// Publishes raw FIRs (length ≤ taps): [L←L, R←R] or [L←L, R←R, L←R, R←L]. Exposed for tests.
    func publish(_ firs: [[Float]]) {
        var segment = [Float](repeating: 0, count: fftSize)
        var re = [Float](repeating: 0, count: block), im = re
        let filters = firs.count >= 4 ? 4 : 2
        slotCross[back] = filters == 4
        for ch in 0..<filters {
            let h = firs[min(ch, firs.count - 1)]
            for p in 0..<partitions {
                for i in 0..<fftSize { segment[i] = 0 }
                for i in 0..<block where p * block + i < h.count { segment[i] = h[p * block + i] }
                forward(segment, &re, &im)
                let base = (back * 4 + ch) * slotLength + p * block
                for i in 0..<block { slotRe[base + i] = re[i]; slotIm[base + i] = im[i] }
            }
        }
        back = mailbox.exchange(back | Self.dirty, ordering: .acquiringAndReleasing) & 3
    }

    private func forward(_ x: [Float], _ re: inout [Float], _ im: inout [Float]) {
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
            x.withUnsafeBufferPointer { xp in
                xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fftSize / 2)) }
            }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        } }
    }

    /// Realtime. In place, any frame count.
    func process(_ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, _ count: Int) {
        for i in 0..<count {
            input[fill] = left[i].isFinite ? left[i] : 0
            input[block + fill] = right[i].isFinite ? right[i] : 0
            left[i] = output[fill]; right[i] = output[block + fill]
            fill += 1
            if fill == block { processBlock(); fill = 0 }
        }
    }

    var gate: SceneGate?

    private func processBlock() {
        var from = -1
        if mailbox.load(ordering: .relaxed) & Self.dirty != 0, gate?.admitted ?? true {
            let incoming = mailbox.exchange(spare, ordering: .acquiringAndReleasing) & 3
            if hasFilter { from = current; spare = current } else { spare = current }
            current = incoming
            hasFilter = true
        }
        let half = vDSP_Length(block)
        for ch in 0..<2 {
            // Overlap-save frame: previous block | this block. Both spectra first (M/S needs cross terms).
            let inp = input + ch * block, prev = previous + ch * block
            time.update(from: prev, count: block); (time + block).update(from: inp, count: block)
            prev.update(from: inp, count: block)
            let fdlBase = ch * slotLength + position * block
            var split = DSPSplitComplex(realp: fdlRe + fdlBase, imagp: fdlIm + fdlBase)
            time.withMemoryRebound(to: DSPComplex.self, capacity: block) { vDSP_ctoz($0, 2, &split, 1, half) }
            vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        }
        for ch in 0..<2 {
            let out = output + ch * block
            guard hasFilter else { out.update(repeating: 0, count: block); continue }
            convolve(ch, slot: current, into: 0)
            inverse(into: out, acc: 0)
            if from >= 0 {
                convolve(ch, slot: from, into: 2)
                inverse(into: time, acc: 2)
                // out = old + (new − old)·t
                vDSP_vsub(time, 1, out, 1, out, 1, half)          // new − old
                vDSP_vma(out, 1, fade, 1, time, 1, out, 1, half)  // (new − old)·t + old
            }
        }
        position = (position + 1) % partitions
    }

    /// acc[slot block `into`] = Σ_p X[position − p] · H_p (packed real-FFT format: DC/Nyquist in element 0).
    private func convolve(_ ch: Int, slot: Int, into: Int) {
        let aRe = accRe + into * block, aIm = accIm + into * block
        aRe.update(repeating: 0, count: block); aIm.update(repeating: 0, count: block)
        accumulate(source: ch, filter: ch, slot: slot, aRe: aRe, aIm: aIm)
        if slotCross[slot] { accumulate(source: 1 - ch, filter: 2 + ch, slot: slot, aRe: aRe, aIm: aIm) }
    }

    private func accumulate(source ch: Int, filter: Int, slot: Int, aRe: UnsafeMutablePointer<Float>, aIm: UnsafeMutablePointer<Float>) {
        var acc = DSPSplitComplex(realp: aRe + 1, imagp: aIm + 1)
        let n = vDSP_Length(block - 1)
        for p in 0..<partitions {
            let xBase = ch * slotLength + ((position - p + partitions) % partitions) * block
            let hBase = (slot * 4 + filter) * slotLength + p * block
            aRe[0] += fdlRe[xBase] * slotRe[hBase]
            aIm[0] += fdlIm[xBase] * slotIm[hBase]
            var x = DSPSplitComplex(realp: fdlRe + xBase + 1, imagp: fdlIm + xBase + 1)
            var h = DSPSplitComplex(realp: slotRe + hBase + 1, imagp: slotIm + hBase + 1)
            vDSP_zvma(&x, 1, &h, 1, &acc, 1, &acc, 1, n)
        }
    }

    private func inverse(into destination: UnsafeMutablePointer<Float>, acc: Int) {
        var split = DSPSplitComplex(realp: accRe + acc * block, imagp: accIm + acc * block)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        // Interleave back into the 2·block frame; keep the last block (overlap-save), scaled by 1/(4·fft).
        var scale = 1 / Float(4 * fftSize)
        time.withMemoryRebound(to: DSPComplex.self, capacity: block) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(block)) }
        vDSP_vsmul(time + block, 1, &scale, destination, 1, vDSP_Length(block))
    }
}