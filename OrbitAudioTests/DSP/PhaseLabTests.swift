import Testing
import Foundation

// T16 phase lab: every FIR length × window the lab offers, measured on a fixed reference EQ.
// Prints magnitude error (above 40 Hz), pre-ringing energy, latency and CPU, and checks that
// `PhaseMetrics.labSupported` admits exactly the combinations that meet the 0.5 dB rule.
struct PhaseLabTests {
    static let lengths = [1024, 2048, 4096, 8192, 16384, 32768]

    static func state(length: Int, window: OrbitWindow?) -> EQState {
        var c = EQChannelSettings(); c.mode = .expert; c.design = .matched
        c.expert = [EQBand(kind: .peak, frequency: 100, gain: 6, q: 1),
                    EQBand(kind: .peak, frequency: 3000, gain: -6, q: 4),
                    EQBand(kind: .highPass, frequency: 30, slope: 24)]
        var s = EQState(); s.left = c; s.autoHeadroom = false; s.levelMatch = false
        s.phase = .linear; s.labLength = length; s.labWindow = window?.rawValue
        return s
    }

    static func process(_ p: LinearPhaseEQ, _ l: inout [Float], _ r: inout [Float]) {
        var pos = 0
        while pos < l.count {
            let n = min(512, l.count - pos)
            l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in p.process(a.baseAddress! + pos, b.baseAddress! + pos, n) } }
            pos += n
        }
    }

    static func dB(_ h: [Float], _ f: Double, _ rate: Double) -> Double {
        var re = 0.0, im = 0.0; let w = 2 * Double.pi * f / rate
        for (n, v) in h.enumerated() where v != 0 { let x = Double(v); re += x * cos(w * Double(n)); im -= x * sin(w * Double(n)) }
        return 20 * log10(max(1e-12, hypot(re, im)))
    }

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        let quick = !HarnessArguments.current.contains("--full")
        let windows: [OrbitWindow?] = [nil] + OrbitWindow.allCases.map { Optional($0) }
        var failures = 0
        print("| rate | taps | window | max err dB (>40 Hz) | pre-ring dB | latency | CPU % | pass | admitted |")
        print("|---|---|---|---|---|---|---|---|---|")
        for rate in [48_000.0, 96_000] {
            let probe = (0..<200).map { 20 * pow(1000, Double($0) / 199) }.filter { $0 >= 40 && $0 < rate * 0.45 }
            for n in lengths where Double(n / 2 + EQPhase.block) <= rate * 0.5 {
                for w in windows {
                    let st = state(length: n, window: w)
                    let p = LinearPhaseEQ(phase: .linear, rate: rate, impulseCapacity: n)
                    p.update(st, rate: rate)
                    // settle so the crossfade finishes, then the impulse
                    var zl = [Float](repeating: 0, count: 4096), zr = zl
                    process(p, &zl, &zr)
                    var l = [Float](repeating: 0, count: n + 4 * EQPhase.block), r = l
                    l[0] = 1; r[0] = 1
                    process(p, &l, &r)
                    let latency = p.latencySamples
                    precondition(latency == EQPhase.block + n / 2, "latency \(latency) != 512 + n/2")
                    let target = st.left.targetDB(probe, rate: rate)
                    var err = 0.0
                    for (f, t) in zip(probe, target) { err = max(err, abs(dB(l, f, rate) - t)) }
                    let pre = PhaseMetrics.measure(impulse: l, rate: rate, latencyFrames: latency)!.preEnergyDB
                    var cpu = Double.nan
                    if !quick {
                        var nl = (0..<Int(rate * 2)).map { _ in Float.random(in: -0.25...0.25) }, nr = nl
                        let t0 = DispatchTime.now().uptimeNanoseconds
                        process(p, &nl, &nr)
                        cpu = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 / 2 * 100
                    }
                    let pass = err <= 0.5
                    let admitted = PhaseMetrics.labSupported(length: n, window: w?.rawValue, rate: rate)
                    if pass != admitted { failures += 1 }
                    // A refused length must fall back to the phase default instead of being used.
                    if st.effectiveLength(rate) != (admitted ? n : EQPhase.linear.taps(rate: rate)) { failures += 1; print("effectiveLength mismatch", n, rate) }
                    print(String(format: "| %.0f | %d | %@ | %.3f | %.1f | %d (%.1f ms) | %.2f | %@ | %@ |",
                                 rate, n, w?.rawValue ?? "original", err, pre, latency, Double(latency) * 1000 / rate, cpu,
                                 pass ? "yes" : "no", admitted ? "yes" : "no"))
                }
            }
        }
        if failures > 0 { print("FAIL: \(failures) combinations where labSupported disagrees with the measurement"); exit(1) }
        print("PASS: PhaseLabTests")
    }
}

extension PhaseLabTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Phase lab")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { PhaseLabTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "PhaseLabTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "PhaseLabTests-stderr.txt")
        }
    }
}
