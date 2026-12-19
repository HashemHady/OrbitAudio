import Testing
import AVFoundation
import Foundation

/// Independent 16× true-peak meter (Kaiser sinc, ±64 taps): deliberately not the limiter's 4×/16-tap detector.
func truePeakDB(_ x: [Float], from start: Int = 0) -> Double {
    let half = 64, over = 16
    func kaiser(_ t: Double) -> Double {
        let r = t / Double(half + 1)
        guard abs(r) < 1 else { return 0 }
        func i0(_ v: Double) -> Double { var s = 1.0, t = 1.0, k = 1.0; while t > 1e-12 * s { t *= (v / (2*k)) * (v / (2*k)); s += t; k += 1 }; return s }
        return i0(9 * sqrt(1 - r*r)) / i0(9)
    }
    var table = [[Double]]()
    for p in 0..<over {
        let f = Double(p) / Double(over)
        table.append((-half...half).map { j in let t = f - Double(j); return (t == 0 ? 1 : sin(.pi * t) / (.pi * t)) * kaiser(t) })
    }
    var peak = 0.0
    for m in max(start, half)..<(x.count - half - 1) {
        peak = max(peak, Double(abs(x[m])))
        for p in 1..<over {
            var acc = 0.0
            for (k, j) in (-half...half).enumerated() { acc += table[p][k] * Double(x[m + j]) }
            peak = max(peak, abs(acc))
        }
    }
    return 20 * log10(max(1e-12, peak))
}

func samplePeakDB(_ x: [Float], from start: Int = 0) -> Double { 20 * log10(Double(x[start...].map { abs($0) }.max() ?? 0)) }

func run(_ kernel: TruePeakLimiterKernel, _ l: [Float], _ r: [Float], chunk: (Int) -> Int = { _ in 512 }) -> ([Float], [Float]) {
    var l = l, r = r, i = 0, call = 0
    while i < l.count {
        let n = min(chunk(call), l.count - i, 512); call += 1
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
            let list = AudioBufferList.allocate(maximumBuffers: 2)
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: lp.baseAddress! + i)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: rp.baseAddress! + i)
            kernel.process(list, frames: n)
            free(list.unsafeMutablePointer)
        } }
        i += n
    }
    return (l, r)
}

struct TruePeakLimiterTests {
    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let rate = 48_000.0, count = 48_000
        var settings = LimiterSettings()
        func fresh() -> TruePeakLimiterKernel { let k = TruePeakLimiterKernel(); k.prepare(rate: rate, channels: 2, maxFrames: 512); k.set(settings); return k }
        let latency = fresh().latencySamples

        // 1. Below the ceiling the limiter is a pure delay, bit for bit.
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 11) % 1_000_000) / 1_000_000 }
        let quiet = (0..<count).map { _ in noise() * 0.25 }
        let (q, _) = run(fresh(), quiet, quiet)
        precondition(Array(q[latency...]) == Array(quiet[..<(count - latency)]), "not transparent below ceiling")
        print("PASS: below ceiling = exact \(latency)-sample delay (\(String(format: "%.2f", Double(latency) / rate * 1000)) ms latency)")

        // 2. Inter-sample overs: fs/4 sine at 45° phase, HF sines, and hot program-like noise band-limited to 20 kHz.
        func bandLimited(_ x: [Float], cutoff: Double) -> [Float] {
            let half = 127, fc = cutoff / rate
            let h = (-half...half).map { j -> Double in
                let t = Double(j), w = 0.42 + 0.5 * cos(.pi * t / Double(half + 1)) + 0.08 * cos(2 * .pi * t / Double(half + 1))
                return (j == 0 ? 2 * fc : sin(2 * .pi * fc * t) / (.pi * t)) * w
            }
            return (0..<x.count).map { i in Float((-half...half).reduce(0.0) { acc, j in
                let k = i - j; return k >= 0 && k < x.count ? acc + h[j + half] * Double(x[k]) : acc }) }
        }
        let programL = bandLimited((0..<count).map { _ in noise() }, cutoff: 20_000)
        let programR = bandLimited((0..<count).map { _ in noise() }, cutoff: 20_000)
        let scale = 1.6 / Double(max(programL.map { abs($0) }.max()!, programR.map { abs($0) }.max()!))
        var hot = [Float](repeating: 0, count: count), hot2 = hot
        for i in 0..<count {
            let t = Double(i) / rate
            switch i / 12_000 {
            case 0: hot[i] = Float(0.95 * sin(2 * .pi * 12_000 * t + .pi / 4)); hot2[i] = hot[i]
            case 1: hot[i] = Float(0.7 * sin(2 * .pi * 15_100 * t) + 0.5 * sin(2 * .pi * 9_300 * t)); hot2[i] = Float(0.98 * sin(2 * .pi * 19_000 * t + 1))
            default: hot[i] = Float(Double(programL[i]) * scale); hot2[i] = Float(Double(programR[i]) * scale)
            }
        }
        let inTP = max(truePeakDB(hot), truePeakDB(hot2)), inSP = max(samplePeakDB(hot), samplePeakDB(hot2))
        let (ol, or) = run(fresh(), hot, hot2, chunk: { [1, 7, 64, 333, 512, 2][$0 % 6] })
        let outTP = max(truePeakDB(ol, from: latency), truePeakDB(or, from: latency))
        print(String(format: "  input: sample peak %+.2f dBFS, true peak %+.2f dBTP", inSP, inTP))
        print(String(format: "  output (ceiling −1.0 dBTP): true peak %+.2f dBTP (independent 16×/129-tap meter)", outTP))
        precondition(outTP <= -1 + 0.1, "true-peak overshoot \(outTP)")
        print("PASS: inter-sample overs in program up to 20 kHz held to the −1 dBTP ceiling (±0.1 dB)")
        // Stress, reported not asserted: white noise right up to Nyquist (content a DAC filter attenuates anyway).
        let wl = (0..<count).map { _ in noise() * 1.6 }, wr = (0..<count).map { _ in noise() * 1.6 }
        let (sl, sr) = run(fresh(), wl, wr)
        print(String(format: "  stress, full-band white noise to 24 kHz: output true peak %+.2f dBTP", max(truePeakDB(sl, from: latency), truePeakDB(sr, from: latency))))

        // 3. Block size independence.
        let (a, _) = run(fresh(), hot, hot2, chunk: { _ in 512 })
        let (b, _) = run(fresh(), hot, hot2, chunk: { [3, 128, 17, 500][$0 % 4] })
        precondition(a == b, "output depends on render block size")
        print("PASS: identical output for any render block size")

        // 4. Release: after a burst, gain returns within ~5 time constants.
        settings.release = 50
        let k = fresh()
        var burst = [Float](repeating: 0, count: count)
        for i in 0..<count { burst[i] = Float((i < 4_800 ? 2.0 : 0.1) * sin(2 * .pi * 1_000 * Double(i) / rate)) }
        let (rel, _) = run(k, burst, burst)
        let after = Int(0.1 + 0.25 * rate) + 4_800 + latency
        let ratio = Double(rel[after..<(after + 480)].map { abs($0) }.max()!) / 0.1
        precondition(abs(20 * log10(ratio)) < 0.1, "gain did not recover: \(20 * log10(ratio)) dB")
        print("PASS: 50 ms release recovers to unity within 250 ms after a +6 dB burst")

        // 5. Disabled: no gain change, same latency.
        settings.enabled = false
        let (byp, _) = run(fresh(), hot, hot2)
        precondition(Array(byp[latency...]) == Array(hot[..<(count - latency)]))
        print("PASS: disabled limiter is a pure delay (no latency jump when toggling)")

        // 6. Full engine, offline: preview at 200 % volume with a +12 dB boost must still stay under the ceiling.
        var scene = SceneState()
        scene.volume = 2; scene.spatial = false
        scene.eq = try EQState.parse("Filter 1: ON PK Fc 440 Hz Gain 12 dB Q 0.7")
        scene.eq.autoHeadroom = false
        let space = try Space(rate: rate, state: scene, preview: previewSound(rate: rate), offline: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: space.stereo, frameCapacity: 1024)!
        var rendered: [Float] = []
        for _ in 0..<96 {
            let status = try space.engine.renderOffline(1024, to: buffer); precondition(status == .success)
            rendered += Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 1024))
        }
        space.stop()
        let engineTP = truePeakDB(rendered), reduction = space.limiterKernel.reduction
        print(String(format: "  engine render: true peak %+.2f dBTP, last-block gain reduction %.1f dB", engineTP, reduction))
        precondition(engineTP <= -1 + 0.1 && engineTP > -6)
        print("PASS: in-process AU at the end of the engine chain enforces the ceiling")
    }
}

extension TruePeakLimiterTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("True peak limiter")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try TruePeakLimiterTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "TruePeakLimiterTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "TruePeakLimiterTests-stderr.txt")
        }
    }
}
