import Testing
import Foundation
struct ResponseTargetTests {
 static func main() {
    var s = EQState(); s.left.mode = .expert; s.autoHeadroom = false; s.levelMatch = false
    func db(_ i: Int, _ o: Int) -> Double? { ResponseTarget.magnitudeDB(state:s,rate:48000,input:i,output:o,frequencies:[1000])?.first }
    s.enabled = false; precondition(db(0,0)==0 && db(0,1) == -200)
    s.enabled = true; s.left.expert = [EQBand(kind:.peak,frequency:1000,gain:12,q:1)]
    s.intensity = 50; s.left.preamp = -2
    precondition(abs(db(0,0)!-4)<0.01)
    s.left.expert[0].routing = .mid; precondition(db(0,1)==nil)
    s.phase = .linear
    precondition(abs(db(0,1)! - (20*log10((pow(10.0,0.3)-1)/2)-2))<0.01)
    print("PASS target: bypass, intensity/preamp, M/S interference mask and linear cross path")
 }
}

extension ResponseTargetTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Response target")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ResponseTargetTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ResponseTargetTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ResponseTargetTests-stderr.txt")
        }
    }
}
