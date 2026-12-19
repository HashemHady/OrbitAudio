import Testing
import Foundation

/// T11 offline smoke: flat null (delta of aligned identical chain) and unity return after release. No audio device.
struct AuditionNullTests {
    static var failures = 0
    static func check(_ ok: Bool, _ m: String) { if !ok { failures += 1; print("FAIL: \(m)") } }
    static func main() {
        let rate = 48000.0, N = 48000, lat = 256, B = 480
        let a = Audition(sampleRate: rate); a.setLatency(lat)
        var dryIn = [[Float]](repeating: [Float](repeating: 0, count: N), count: 2)
        for c in 0..<2 { for i in 0..<N { dryIn[c][i] = Float(0.4 * sin(2 * .pi * (997 + 300 * Double(c)) * Double(i) / rate)) } }
        // flat chain: wet = dry delayed by lat
        let wetIn = dryIn.map { ch in (0..<N).map { $0 >= lat ? ch[$0 - lat] : 0 } }
        var out = wetIn
        let wb = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: B) }
        let db = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: B) }
        let ob = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: B) }
        let wp: [UnsafePointer<Float>] = wb.map { UnsafePointer($0) }, dp: [UnsafePointer<Float>] = db.map { UnsafePointer($0) }
        func run(_ from: Int, _ to: Int) {
            var s = from
            while s < to {
                let n = min(B, to - s)
                for c in 0..<2 { for k in 0..<n { wb[c][k] = wetIn[c][s + k]; db[c][k] = dryIn[c][s + k] } }
                wp.withUnsafeBufferPointer { w_ in dp.withUnsafeBufferPointer { d_ in ob.withUnsafeBufferPointer { o_ in
                    a.process(wet: w_.baseAddress!, dry: d_.baseAddress!, out: UnsafePointer(o_.baseAddress!), channels: 2, frames: n)
                }}}
                for c in 0..<2 { for k in 0..<n { out[c][s + k] = ob[c][k] } }
                s += n
            }
        }
        func peak(_ from: Int, _ to: Int) -> Float { var p: Float = 0; for c in 0..<2 { for i in from..<to { p = max(p, abs(out[c][i])) } }; return p }
        // 1. idle is bit-exact wet
        run(0, 4800); check(peak(0, 4800) > 0.3 && (0..<4800).allSatisfy { out[0][$0] == wetIn[0][$0] }, "idle passthrough exact")
        // 2. delta: flat null after ramp
        a.delta(); run(4800, 14400); check(peak(9600, 14400) == 0, "flat delta null, peak \(peak(9600, 14400))")
        // 3. dry audition equals wet for flat chain
        a.dry(); run(14400, 24000)
        check((19200..<24000).allSatisfy { abs(out[0][$0] - wetIn[0][$0]) < 1e-6 }, "delayed dry == wet when flat")
        // 4. solo 997 Hz passes, 100 Hz would be rejected: solo at 3 kHz kills 997
        a.solo(hz: 3000, q: 8); run(24000, 33600)
        check(peak(28800, 33600) < 0.05, "solo 3k rejects 997 Hz: \(peak(28800, 33600))")
        a.solo(hz: 997, q: 4); run(33600, 43200)
        check(peak(40000, 43200) > 0.36, "solo 997 passes: \(peak(40000, 43200))")
        // 5. sweep stays finite
        a.sweep(lo: 50, hi: 40000, seconds: 1); run(43200, N)
        check((0..<2).allSatisfy { c in out[c][43200..<N].allSatisfy { $0.isFinite } }, "sweep finite")
        // 6. release returns exact unity
        a.release(); run(4800, 14400)
        check((9600..<14400).allSatisfy { out[0][$0] == wetIn[0][$0] && out[1][$0] == wetIn[1][$0] }, "unity return exact after release")
        a.reset()
        print(failures == 0 ? "PASS: T11 audition smoke" : "FAIL: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}

extension AuditionNullTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Audition null")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { AuditionNullTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AuditionNullTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AuditionNullTests-stderr.txt")
        }
    }
}
