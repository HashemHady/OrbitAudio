import Testing
import Foundation
struct LongProfileTests {
    static func main() throws {
        let txt = try String(contentsOfFile:Fixtures.path("Profile.txt"), encoding:.utf8)
        let reference = try EQState.parse(txt)
        var st = EQState(); st.left.mode = .expert; st.autoHeadroom = false
        st.left.expert = (1...96).map { EQBand(frequency:Double($0*100),gain:0.1) }
        let fx = EQProcessor(capacity:st.bandCapacity); fx.update(st,rate:48000)
        var l = [Float](repeating:0,count:1024); l[0] = 0.1; var r = l
        fx.process(&l,&r,1024); precondition(l[0] > 0.1 && l == r && l.allSatisfy{$0.isFinite});print("96-band PASS; AutoEq profile filters:",reference.left.expert.count)
    }
}

extension LongProfileTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Long profile")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try LongProfileTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "LongProfileTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "LongProfileTests-stderr.txt")
        }
    }
}
