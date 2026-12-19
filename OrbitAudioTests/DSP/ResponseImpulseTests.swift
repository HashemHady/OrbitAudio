import Testing
import Foundation
struct ResponseImpulseTests {
    static func main() {
        let rate = 48000.0
        for phase in [EQPhase.minimum, .linear] {
            for hz in [60.0, 22000.0] {
                var state = EQState(); state.enabled = true; state.phase = phase
                state.autoHeadroom = false; state.levelMatch = false
                state.left.mode = .expert; state.left.design = .matched
                let b = EQBand(kind: .peak, frequency: hz, gain: 6, q: 0.7)
                state.left.expert = [b]
                let result = ResponseImpulse.render(state: state, rate: rate, input: 0, output: 0)!
                let points = ResponseSpectrum.analyze(impulse: result.samples, rate: rate, latencyFrames: result.latencyFrames)
                let p = points.min { abs($0.hz-hz) < abs($1.hz-hz) }!
                var re = 0.0, im = 0.0
                for (i,x) in result.samples.enumerated() {
                    let angle = 2 * Double.pi * p.hz * Double(i-result.latencyFrames) / rate
                    re += Double(x)*cos(angle); im -= Double(x)*sin(angle)
                }
                precondition(abs(p.db - 20*log10(hypot(re, im))) < 0.001 && p.db > 3)
                precondition(abs(sin((p.phaseRadians! - atan2(im,re))/2)) < 0.001)
                print("PASS",phase,hz,p.db,result.latencyFrames)
            }
        }
    }
}

extension ResponseImpulseTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Response impulse")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ResponseImpulseTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ResponseImpulseTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ResponseImpulseTests-stderr.txt")
        }
    }
}
