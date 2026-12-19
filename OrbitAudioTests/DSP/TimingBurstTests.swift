import Testing
import Foundation
struct TimingBurstTests {
    static func main() {
        var b = EQBand(kind: .peak, frequency: 3000, gain: 0, q: 1)
        b.dynamics.enabled = true; b.dynamics.attack = 100; b.dynamics.threshold = -40; b.dynamics.range = 12
        b.dynamics.adaptiveTiming = true
        var s = EQState(); s.enabled = true; s.left.mode = .expert; s.left.expert = [b]
        let d = DynamicEQ(); d.update(s, rate: 48000)
        func block(_ amp: Double) {
            var x = (0..<480).map { Float(amp*sin(Double($0)*Double.pi/8)) }; var y = x
            x.withUnsafeMutableBufferPointer { a in y.withUnsafeMutableBufferPointer { c in d.process(a.baseAddress!, c.baseAddress!, 480) } }
        }
        block(0); block(0); block(0.5)
        let early = d.readout(b.id)!
        precondition(early < -12 * (1-exp(-0.1)) - 0.25)
        for _ in 0..<80 { block(0.5) }; let sustained = d.readout(b.id)!
        for _ in 0..<150 { block(0) }; let tail = d.readout(b.id)!
        precondition(sustained < -11.9 && abs(tail) < 0.05)
        print("Adaptive gain at 10ms, sustained, recovered:",early,sustained,tail)
    }
}

extension TimingBurstTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Timing burst")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { TimingBurstTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "TimingBurstTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "TimingBurstTests-stderr.txt")
        }
    }
}
