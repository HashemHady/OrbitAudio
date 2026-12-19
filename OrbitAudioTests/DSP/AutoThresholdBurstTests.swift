import Testing
import Foundation
struct AutoThresholdBurstTests {
    static func main() {
        var band = EQBand(kind: .peak, frequency: 3000, gain: 0, q: 1)
        band.dynamics.enabled = true; band.dynamics.automaticThreshold = true
        band.dynamics.thresholdOffset = 3; band.dynamics.attack = 1; band.dynamics.release = 50
        var state = EQState(); state.enabled = true; state.left.mode = .expert; state.left.expert = [band]
        let processor = DynamicEQ(); processor.update(state, rate: 48000)
        func play(_ amplitude: Double, _ blocks: Int) -> Double {
            let tone = (0..<480).map { Float(amplitude*sin(Double($0)*Double.pi/8)) }
            for _ in 0..<blocks {
                var l = tone, r = tone
                l.withUnsafeMutableBufferPointer { a in r.withUnsafeMutableBufferPointer { b in processor.process(a.baseAddress!, b.baseAddress!, 480) } }
            }
            return processor.readout(band.id)!
        }
        let start = play(0.05,100), peak = play(0.5,5), recovery = play(0.5,600)
        print("Auto threshold baseline/burst/settled:",start,peak,recovery)
        precondition(abs(start)<0.25 && peak < -5.5 && abs(recovery)<0.2)
    }
}

extension AutoThresholdBurstTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Auto threshold burst")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { AutoThresholdBurstTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AutoThresholdBurstTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AutoThresholdBurstTests-stderr.txt")
        }
    }
}
