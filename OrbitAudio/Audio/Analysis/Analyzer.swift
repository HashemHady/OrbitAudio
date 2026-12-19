import Accelerate
import Dispatch
import Foundation
import Synchronization

/// T09 pre/post spectrum analyzer. The render thread only copies samples into two preallocated lock-free rings
/// (`writePre` before the EQ, `writePost` after the dynamics); FFT, smoothing and peak hold run on an analyzer queue.
///
/// Alignment: ring position n of `pre` is input frame n; ring position n of `post` is output frame n, which carries
/// input frame n - latency (FIR block + taps/2 in linear/natural phase, 0 for minimum phase). `update()` ends the pre
/// window `latency` frames before the post window, so both spectra describe the same audio.
///
/// UI wiring: `analyzer.start()`, poll `analyzer.snapshot()` (e.g. per display frame), set `analyzer.settings`.
/// `Space.analyzer` is the instance fed by the engine; `setEnabled(false)` makes the render taps a no-op.
final class Analyzer: @unchecked Sendable {
    struct Settings: Equatable {
        /// FFT length, a power of two 512...16384 (clamped). Larger = finer frequency resolution, slower time response.
        var fftSize = 4096
        /// Analysis updates per second, 1...60.
        var updatesPerSecond = 30.0
        /// Averaging time constant in seconds (0 = none, up to 5). Applied to power, per displayed point.
        var smoothing = 0.15
        /// Hold the current spectra (peaks too); the audio taps keep running, so unfreezing resumes instantly.
        var freeze = false
        /// Seconds a peak is held before it falls at `peakFall` dB/s. 0 disables peak hold (peaks follow the trace).
        var peakHold = 1.5
        var peakFall = 20.0
    }
    struct Snapshot {
        var image: StereoMeter.Snapshot?
        /// Log-spaced centre frequencies in Hz (20 Hz...min(20 kHz, 0.45 rate)).
        var frequencies: [Float] = []
        /// Smoothed levels in dBFS (a full-scale sine reads about 0 dB), -120 floor.
        var pre: [Float] = [], post: [Float] = []
        /// Peak-hold traces in dBFS.
        var prePeak: [Float] = [], postPeak: [Float] = []
        /// post - pre, dB (the realised EQ+dynamics response at the current signal).
        var difference: [Float] = []
        var frozen = false
        /// Incremented on every accepted update, so callers can skip unchanged frames.
        var generation = 0
    }

    static let maxFFT = 16384, minFFT = 512, points = 256
    private static let ringCapacity = 1 << 17            // frames per ring (>= maxFFT + largest FIR latency + slack)
    private static let mask = ringCapacity - 1

    let rate: Double
    private let pre = UnsafeMutablePointer<Float>.allocate(capacity: ringCapacity)
    private let side = UnsafeMutablePointer<Float>.allocate(capacity: ringCapacity)
    private let post = UnsafeMutablePointer<Float>.allocate(capacity: ringCapacity)
    private let preCount = Atomic<Int>(0), postCount = Atomic<Int>(0)
    private let latencyFrames = Atomic<Int>(0), enabled = Atomic<Bool>(true)

    // Analyzer-thread state (guarded by `lock`, never touched by the render thread).
    private let lock = NSLock()
    private var config = Settings()
    private let queue = DispatchQueue(label: "OrbitAudio.Analyzer", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let setup: FFTSetup
    private let copyA: UnsafeMutablePointer<Float>, copyB: UnsafeMutablePointer<Float>
    private let re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>
    private var windows: [Int: [Float]] = [:]
    private var edges: [Float] = []                     // points+1 log edges in Hz
    private var out = Snapshot()
    private var powerPre = [Float](repeating: 0, count: points), powerPost = [Float](repeating: 0, count: points)
    private var holdPre = [Float](repeating: -120, count: points), holdPost = [Float](repeating: -120, count: points)
    private var holdAgePre = [Double](repeating: 0, count: points), holdAgePost = [Double](repeating: 0, count: points)
    private var primed = false, lastUpdate = 0.0

    init(rate: Double, latency: Int = 0) {
        self.rate = rate
        side.initialize(repeating:0,count:Self.ringCapacity)
        pre.initialize(repeating: 0, count: Self.ringCapacity); post.initialize(repeating: 0, count: Self.ringCapacity)
        latencyFrames.store(max(0, latency), ordering: .relaxed)
        setup = vDSP_create_fftsetup(vDSP_Length(14), FFTRadix(kFFTRadix2))!
        copyA = .allocate(capacity: Self.maxFFT); copyB = .allocate(capacity: Self.maxFFT)
        re = .allocate(capacity: Self.maxFFT / 2); im = .allocate(capacity: Self.maxFFT / 2)
        let top = Float(min(20_000, rate * 0.45)), bottom: Float = 20
        edges = (0...Self.points).map { bottom * powf(top / bottom, Float($0) / Float(Self.points)) }
        out.frequencies = (0..<Self.points).map { sqrtf(edges[$0] * edges[$0 + 1]) }
        for s in [512, 1024, 2048, 4096, 8192, 16384] { var w = [Float](repeating: 0, count: s); vDSP_hann_window(&w, vDSP_Length(s), Int32(vDSP_HANN_DENORM)); windows[s] = w }
        let floor = [Float](repeating: -120, count: Self.points)
        out.pre = floor; out.post = floor; out.prePeak = floor; out.postPeak = floor
        out.difference = [Float](repeating: 0, count: Self.points)
    }
    deinit {
        stop(); vDSP_destroy_fftsetup(setup)
        pre.deallocate(); post.deallocate(); side.deallocate(); copyA.deallocate(); copyB.deallocate(); re.deallocate(); im.deallocate()
    }

    // MARK: Render-thread taps (no allocation, no locks, no waiting)
    @inline(__always) private func write(_ ring: UnsafeMutablePointer<Float>, _ count: borrowing Atomic<Int>,
                                         _ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        guard enabled.load(ordering: .relaxed), n > 0 else { return }
        let start = count.load(ordering: .relaxed)
        for i in 0..<n { ring[(start + i) & Self.mask] = (l[i] + r[i]) * 0.5 }
        if ring == post { for i in 0..<n { side[(start+i) & Self.mask] = (l[i]-r[i])*0.5 } }
        count.store(start + n, ordering: .releasing)
    }
    /// Before the EQ. Call once per processed block, in stream order.
    func writePre(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) { write(pre, preCount, l, r, n) }
    /// After the dynamics (EQ/FIR output). Same block, same order as `writePre`.
    func writePost(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) { write(post, postCount, l, r, n) }

    // MARK: Control
    func setEnabled(_ on: Bool) { enabled.store(on, ordering: .relaxed) }
    private var owners = Set<String>()
    /// Shared lifecycle: the analyzer taps and timer run while ANY owner (EQ overlay, Analyze workspace) wants them, so
    /// the order of one view's disappearance and the next one's appearance cannot leave it stopped (or running unused).
    func lease(_ owner: String, _ wanted: Bool) {
        lock.lock(); if wanted { owners.insert(owner) } else { owners.remove(owner) }; let any = !owners.isEmpty; lock.unlock()
        setEnabled(any); if any { start() } else { stop() }
    }
    var leaseCount: Int { lock.lock(); defer { lock.unlock() }; return owners.count }
    /// Total group delay of the processing between the two taps, frames. Set by the engine from the FIR's `latencySamples`.
    func setLatency(_ frames: Int) { latencyFrames.store(max(0, frames), ordering: .relaxed) }
    var latency: Int { latencyFrames.load(ordering: .relaxed) }
    var settings: Settings {
        get { lock.lock(); defer { lock.unlock() }; return config }
        set {
            lock.lock(); defer { lock.unlock() }
            var s = newValue
            var size = Self.minFFT; while size < s.fftSize && size < Self.maxFFT { size *= 2 }
            s.fftSize = size
            s.updatesPerSecond = min(60, max(1, s.updatesPerSecond.isFinite ? s.updatesPerSecond : 30))
            s.smoothing = min(5, max(0, s.smoothing.isFinite ? s.smoothing : 0))
            s.peakHold = min(30, max(0, s.peakHold.isFinite ? s.peakHold : 0)); s.peakFall = min(200, max(1, s.peakFall.isFinite ? s.peakFall : 20))
            let rateChanged = s.updatesPerSecond != config.updatesPerSecond
            config = s
            if rateChanged, timer != nil { schedule() }
        }
    }
    func resetPeaks() {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<Self.points { holdPre[i] = -120; holdPost[i] = -120; holdAgePre[i] = 0; holdAgePost[i] = 0 }
    }
    func snapshot() -> Snapshot { lock.lock(); defer { lock.unlock() }; return out }

    /// Starts periodic analysis on a private utility queue (never the render thread).
    func start() { lock.lock(); defer { lock.unlock() }; if timer == nil { schedule() } }
    func stop() { lock.lock(); let t = timer; timer = nil; lock.unlock(); t?.cancel() }
    private func schedule() {   // lock held
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1 / config.updatesPerSecond)
        t.setEventHandler { [weak self] in self?.update() }
        timer = t; t.resume()
    }

    // MARK: Analysis (off render)
    /// One analysis step; `dt` defaults to the time since the previous step. Skips (keeps the last frame) while frozen,
    /// or while fewer than one window of aligned audio exists. Safe to call from any non-render thread.
    func update(dt: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard !config.freeze else { out.frozen = true; return }
        out.frozen = false
        let now = DispatchTime.now().uptimeNanoseconds, step = dt ?? (lastUpdate == 0 ? 1 / config.updatesPerSecond : Double(now &- UInt64(lastUpdate)) / 1e9)
        lastUpdate = Double(now)
        let size = config.fftSize
        let postEnd = min(postCount.load(ordering: .acquiring), preCount.load(ordering: .acquiring))
        let preEnd = postEnd - latency
        guard preEnd >= size, postEnd - size >= 0 else { return }
        guard copy(pre, preEnd, size, copyA), copy(post, postEnd, size, copyB) else { return }
        // Copy the same committed post window before the FFT overwrites its mid samples.
        let frames = min(size,4096)
        var left = [Float](repeating:0,count:frames), right = left
        for i in 0..<frames {
            let mid = copyB[size-frames+i], diff = side[(postEnd-frames+i) & Self.mask]
            left[i] = mid+diff; right[i] = mid-diff
        }
        guard postCount.load(ordering:.acquiring) - (postEnd-frames) <= Self.ringCapacity else { return }
        out.image = StereoMeter.measure(left:left,right:right,maxPoints:257)
        let a = config.smoothing > 0 ? Float(exp(-step / config.smoothing)) : 0
        spectrum(copyA, size, &powerPre, a)
        spectrum(copyB, size, &powerPost, a)
        primed = true
        for i in 0..<Self.points {
            let p = db(powerPre[i]), q = db(powerPost[i])
            out.pre[i] = p; out.post[i] = q; out.difference[i] = q - p
            hold(&holdPre[i], &holdAgePre[i], p, step); hold(&holdPost[i], &holdAgePost[i], q, step)
        }
        out.prePeak = holdPre; out.postPeak = holdPost
        out.generation += 1
    }
    private func hold(_ peak: inout Float, _ age: inout Double, _ v: Float, _ dt: Double) {
        if config.peakHold == 0 { peak = v; age = 0; return }
        if v >= peak { peak = v; age = 0; return }
        age += dt
        if age > config.peakHold { peak = max(v, peak - Float(config.peakFall * dt)) }
    }
    @inline(__always) private func db(_ power: Float) -> Float { max(-120, 10 * log10f(max(power, 1e-12))) }

    /// Copies the `n` frames ending at `end`; false if the writer lapped them during the copy.
    private func copy(_ ring: UnsafeMutablePointer<Float>, _ end: Int, _ n: Int, _ dst: UnsafeMutablePointer<Float>) -> Bool {
        let start = end - n
        for i in 0..<n { dst[i] = ring[(start + i) & Self.mask] }
        let written = ring == pre ? preCount.load(ordering: .acquiring) : postCount.load(ordering: .acquiring)
        return written - start <= Self.ringCapacity
    }

    /// Windowed real FFT of `x`, power per log point (max over bins, so tones stay visible) with exponential averaging.
    private func spectrum(_ x: UnsafeMutablePointer<Float>, _ n: Int, _ power: inout [Float], _ a: Float) {
        windows[n]!.withUnsafeBufferPointer { vDSP_vmul(x, 1, $0.baseAddress!, 1, x, 1, vDSP_Length(n)) }
        var split = DSPSplitComplex(realp: re, imagp: im)
        x.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
        vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Double(n))), FFTDirection(FFT_FORWARD))
        // zrip returns 2x the DFT; Hann DENORM has coherent gain n/2, so a full-scale sine -> |X| = n/2 * 2 / 2 = n/2.
        let norm = 4 / Float(n) / Float(n)                  // (|X| / (n/2))^2 ... amplitude^2 of a sine
        let binHz = Float(rate) / Float(n)
        for i in 0..<Self.points {
            let lo = max(1, Int((edges[i] / binHz).rounded(.down))), hi = max(lo, min(n / 2 - 1, Int((edges[i + 1] / binHz).rounded(.up))))
            var m: Float = 0
            for k in lo...hi { m = max(m, re[k] * re[k] + im[k] * im[k]) }
            let p = m * norm
            power[i] = primed && a > 0 ? a * power[i] + (1 - a) * p : p
        }
    }
}