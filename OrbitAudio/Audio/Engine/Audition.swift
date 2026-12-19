import Foundation
import os

/// T11 audition kernel: momentary band solo / bounded sweep, latency-aligned wet-minus-dry delta, and delayed-dry audition.
/// Standalone (Foundation only). Never persisted: no Codable, no UserDefaults, state lives only in this object.
/// Place it on the wet path UPSTREAM of master protection (limiter / true-peak); protection must still process its output.
///
/// Threading: control methods (`solo`, `sweep`, `delta`, `dry`, `release`, `reset`, `setLatency`) run on any non-realtime
/// thread. `process` is realtime-safe: no allocation, no Swift containers, no locks held (try-lock only; on contention it
/// keeps the previous parameters for that block).
final class Audition {
    enum Mode: Int { case off, solo, sweep, delta, dry }
    struct Params {
        var mode = Mode.off
        var hz = 1000.0, q = 4.0
        var sweepLo = 100.0, sweepHi = 8000.0, sweepSeconds = 4.0
        var latency = 0
    }
    static let maxChannels = 2
    static let maxLatency = 1 << 16 // delay capacity (power of two), frames
    private static let chunk = 32
    private static let rampSeconds = 0.012

    let rate: Double
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var pending = Params()          // written under lock
    private var resetRequested = false      // written under lock
    private var live = Params()             // audio thread only
    private let delay: UnsafeMutablePointer<Float>  // maxChannels * maxLatency
    private var writePos = 0
    // gains: wet, dry, band
    private var gWet = 1.0, gDry = 0.0, gBand = 0.0
    private var curHz = 1000.0
    private var phase = 0.0
    // biquad coefs and TDF2 state per channel
    private var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var z1 = (0.0, 0.0), z2 = (0.0, 0.0)

    init(sampleRate: Double) {
        rate = max(8000, sampleRate)
        lock = .allocate(capacity: 1); lock.initialize(to: os_unfair_lock())
        let n = Audition.maxChannels * Audition.maxLatency
        delay = .allocate(capacity: n); delay.initialize(repeating: 0, count: n)
    }
    deinit { delay.deallocate(); lock.deallocate() }

    // MARK: control (non-realtime)
    private func update(_ f: (inout Params) -> Void) {
        os_unfair_lock_lock(lock); f(&pending); os_unfair_lock_unlock(lock)
    }
    /// Pipeline latency of the wet path in frames (dry is delayed by this much). Clamped to 0..<maxLatency.
    func setLatency(_ frames: Int) { update { $0.latency = min(max(0, frames), Audition.maxLatency - 1) } }
    /// Momentary solo of the wet signal around `hz` (bandpass, constant 0 dB peak).
    func solo(hz: Double, q: Double = 4) { update { $0.mode = .solo; $0.hz = hz; $0.q = q } }
    /// Bounded log sweep of the solo band between lo and hi, triangular, one full cycle per `seconds`.
    func sweep(lo: Double, hi: Double, q: Double = 4, seconds: Double = 4) {
        update { $0.mode = .sweep; $0.sweepLo = lo; $0.sweepHi = hi; $0.q = q; $0.sweepSeconds = seconds }
    }
    /// wet minus latency-aligned dry (null = silence when the chain is flat).
    func delta() { update { $0.mode = .delta } }
    /// Equivalent delayed dry (what the wet would be if the chain did nothing), for level-matched A/B.
    func dry() { update { $0.mode = .dry } }
    /// Return to the untouched wet signal (smooth). Call on release of the audition control, focus loss, or device change.
    func release() { update { $0.mode = .off } }
    /// Release and clear all history/filter state (device/rate change, engine restart).
    func reset() {
        os_unfair_lock_lock(lock); pending.mode = .off; resetRequested = true; os_unfair_lock_unlock(lock)
    }
    /// Mode most recently requested (control side; not yet necessarily rendered). For tests and UI state checks.
    var requestedMode: Mode { os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }; return pending.mode }
    /// True once fully released: output is bit-identical to wet (can be read from any thread; advisory).
    var isIdle: Bool { gWet == 1 && gDry == 0 && gBand == 0 && live.mode == .off }

    // MARK: realtime
    /// Planar processing. `wet`/`dry` are channel pointer arrays (1 or 2 channels); `out` may alias `wet`.
    func process(wet: UnsafePointer<UnsafePointer<Float>>, dry: UnsafePointer<UnsafePointer<Float>>,
                 out: UnsafePointer<UnsafeMutablePointer<Float>>, channels: Int, frames: Int) {
        let ch = min(max(1, channels), Audition.maxChannels)
        if os_unfair_lock_trylock(lock) {
            live = pending
            if resetRequested {
                resetRequested = false
                delay.update(repeating: 0, count: Audition.maxChannels * Audition.maxLatency)
                gWet = 1; gDry = 0; gBand = 0; z1 = (0, 0); z2 = (0, 0); phase = 0; live.mode = .off
            }
            os_unfair_lock_unlock(lock)
        }
        let nyq = rate * 0.45
        let step = 1.0 / (Audition.rampSeconds * rate)
        let mask = Audition.maxLatency - 1
        let lat = live.latency
        let tW: Double, tD: Double, tB: Double
        switch live.mode {
        case .off: (tW, tD, tB) = (1, 0, 0)
        case .solo, .sweep: (tW, tD, tB) = (0, 0, 1)
        case .delta: (tW, tD, tB) = (1, -1, 0)
        case .dry: (tW, tD, tB) = (0, 1, 0)
        }
        let qv = min(max(live.q, 0.5), 20)
        var i = 0
        while i < frames {
            let n = min(Audition.chunk, frames - i)
            // target center frequency for this chunk
            var target = min(max(live.hz, 20), nyq)
            if live.mode == .sweep {
                let lo = min(max(live.sweepLo, 20), nyq * 0.5), hi = min(max(live.sweepHi, lo * 1.01), nyq)
                let period = max(0.25, live.sweepSeconds)
                phase += Double(n) / (period * rate); phase -= phase.rounded(.down)
                let tri = phase < 0.5 ? phase * 2 : 2 - phase * 2
                target = lo * pow(hi / lo, tri)
                curHz = target
            } else {
                curHz += (target - curHz) * 0.25 // gentle glide, no zipper on retune
            }
            let w0 = 2 * Double.pi * min(max(curHz, 20), nyq) / rate
            let alpha = sin(w0) / (2 * qv), a0 = 1 + alpha
            b0 = alpha / a0; b1 = 0; b2 = -alpha / a0; a1 = -2 * cos(w0) / a0; a2 = (1 - alpha) / a0
            let bandActive = gBand != 0 || tB != 0
            for k in 0..<n {
                gWet = ramp(gWet, tW, step); gDry = ramp(gDry, tD, step); gBand = ramp(gBand, tB, step)
                let idx = i + k
                for c in 0..<ch {
                    let w = Double(wet[c][idx])
                    let base = c * Audition.maxLatency
                    delay[base + (writePos & mask)] = dry[c][idx]
                    let d = Double(delay[base + ((writePos - lat) & mask)])
                    var y = gWet * w + gDry * d
                    if bandActive {
                        let s1 = c == 0 ? z1.0 : z1.1, s2 = c == 0 ? z2.0 : z2.1
                        let bp = b0 * w + s1
                        let n1 = b1 * w - a1 * bp + s2, n2 = b2 * w - a2 * bp
                        if c == 0 { z1.0 = n1; z2.0 = n2 } else { z1.1 = n1; z2.1 = n2 }
                        y += gBand * bp
                    }
                    out[c][idx] = (gWet == 1 && gDry == 0 && gBand == 0) ? wet[c][idx] : Float(y)
                }
                writePos = (writePos + 1) & mask
            }
            i += n
        }
    }
    @inline(__always) private func ramp(_ v: Double, _ t: Double, _ s: Double) -> Double {
        v < t ? min(t, v + s) : (v > t ? max(t, v - s) : v)
    }
}
