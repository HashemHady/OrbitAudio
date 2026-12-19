import Testing
import Foundation
struct ResetEQTests {
    static func main() {
        var eq = EQState()
        eq.left.basic = [3, -4, 6]
        eq.left.design = .classic
        eq.intensity = 60
        eq.levelMatch = true
        eq.autoHeadroom = false
        eq.left.mode = .tenBand
        eq.left.tenBand[1] = -6
        var centers = EQChannelSettings.tenFrequencies
        centers[1] = 569
        eq.left.customCenters = centers
        eq.left.preamp = -4
        eq.setSeparated(true)
        eq.right?.mode = .expert
        var bell = EQBand(kind:.peak,frequency:430,gain:6,q:2.4)
        bell.dynamics.enabled = true
        eq.right?.expert = [bell, EQBand(kind:.notch,frequency:2100)]
        let before = eq
        let session = EQSession(defaults:nil)
        session.record(EQState(),new:before)
        func commit(_ v:EQState)->Bool { let old=eq; eq=v; session.record(old,new:v); return true }
        precondition(session.reset(current:eq,commit:commit))
        let flat=eq
        precondition(flat == EQState())
        precondition(flat.left.centers == EQChannelSettings.tenFrequencies && flat.left.design == .matched)
        precondition(!flat.separated && flat.right == nil && flat.left.expert.isEmpty)
        for channel in EQChannel.allCases {
            for f in [31.25,430,569,2100,16000] { precondition(abs(flat.plottedDB(f,rate:48000,channel:channel)) < 0.0001) }
        }
        precondition(session.reset(current:eq,commit:commit))
        precondition(session.undo(current:eq,commit:commit) && eq == before)
        precondition(!session.reset(current:eq,commit:{_ in false}))
        precondition(session.redo(current:eq,commit:commit) && eq == flat)
        var filtersOnly = EQState()
        filtersOnly.left.mode = .expert
        filtersOnly.left.expert = [EQBand(kind:.highPass, frequency:90, q:2)]
        filtersOnly.left.design = .classic
        precondition(session.reset(current:filtersOnly) { $0 == EQState() })
        print("PASS: factory EQ, filter-only reset, split channels, custom centers, undo/rejection/redo")
    }
}

extension ResetEQTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Reset EQ")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ResetEQTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ResetEQTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ResetEQTests-stderr.txt")
        }
    }
}
