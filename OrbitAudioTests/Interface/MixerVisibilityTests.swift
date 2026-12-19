import Testing
import AppKit

struct MixerVisibilityTests {
    static func main() {
        let hidden:Set<String> = ["com.apple.controlcenter", "com.apple.CoreSpeech", "systemsoundserverd", "com.apple.quicklook.QuickLookUIService"]
        let shown:Set<String> = ["com.apple.Music", "com.apple.Safari", "com.apple.WebKit.GPU", "com.spotify.client", "com.google.Chrome.helper"]
        let all = hidden.union(shown)
        precondition(AppIdentity.mixerIDs(all,showSystem:false) == shown)
        precondition(AppIdentity.mixerIDs(all,showSystem:true) == all)
        AppIdentity.refresh()
        precondition(AppIdentity.mixerIDs(hidden,showSystem:false).isEmpty)
        let live = Set(Taps.apps())
        let visible = AppIdentity.mixerIDs(live,showSystem:false)
        print("Visible:",visible.sorted()); print("Hidden:",live.subtracting(visible).sorted())
    }
}

extension MixerVisibilityTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Mixer visibility")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { MixerVisibilityTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "MixerVisibilityTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "MixerVisibilityTests-stderr.txt")
        }
    }
}
