import Testing
import AVFoundation
struct SignalChainTests {
 @MainActor static func main() async throws {
    var scene = SceneState(); scene.levels = ["local.hashem.OrbitPilot":0.55];scene.angle = -72
    let decoded = try JSONDecoder().decode(SceneState.self,from:JSONEncoder().encode(scene)); precondition(decoded == scene)
    for i in 1...2 {
      let s = try Space(rate:48000,state:decoded,preview:previewSound(rate:48000),offline:true)
      let b = AVAudioPCMBuffer(pcmFormat:s.stereo,frameCapacity:1024)!
      var peak:Float = 0
      for _ in 0..<24 {let status = try s.engine.renderOffline(1024,to:b);precondition(status == .success); for j in 0..<1024 {peak=max(peak,abs(b.floatChannelData![0][j]))}}
      s.stop();precondition(peak>0); print("Preset to limiter render",i,peak)
    }
 }
}

extension SignalChainTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Signal chain")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try await SignalChainTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SignalChainTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SignalChainTests-stderr.txt")
        }
    }
}
