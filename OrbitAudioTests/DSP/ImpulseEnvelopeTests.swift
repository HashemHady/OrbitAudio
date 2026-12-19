import Testing
import Foundation
struct ImpulseEnvelopeTests {
    static func main() {
        let points = ImpulseEnvelope.reduce(samples: [1,-2,0,7,-5,2,4], rate: 1000, origin: 2, columns: 3)
        precondition(points.map(\.low) == [-2,0,-5] && points.map(\.high) == [1,7,4])
        precondition(points.map(\.startMS) == [-2,0,2] && points.last!.endMS == 5)
        var impulse = [Float](repeating: 0, count: 131072); impulse[4608] = -1; impulse[131071] = 0.5
        let bins = ImpulseEnvelope.reduce(samples: impulse, rate: 48000, origin: 4608, columns: 7000)
        precondition(bins.count == 4096 && bins[144].startMS == 0 && bins[144].low == -1 && bins.last!.high == 0.5)
        precondition(ImpulseEnvelope.reduce(samples: [.nan], rate: 48000, origin: 0, columns: 1).isEmpty)
        print("PASS: uneven bins, signed peaks, delay origin, final frame, invalid input")
    }
}

extension ImpulseEnvelopeTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Impulse envelope")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ImpulseEnvelopeTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ImpulseEnvelopeTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ImpulseEnvelopeTests-stderr.txt")
        }
    }
}
