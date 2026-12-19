import Testing
import AVFoundation
struct SpatialRenderTests {
 static func render(_ st: SceneState, _ rate:Double = 48000) throws -> [Double] {
    let input = previewSound(rate:rate)
    let s = try Space(rate:rate,state:st,preview:input,offline:true); defer { s.stop() }
    let out = AVAudioPCMBuffer(pcmFormat:s.stereo,frameCapacity:1024)!
    var result = [Double](repeating:0,count:4)
    for i in 0..<22 {
        let status = try s.engine.renderOffline(1024,to:out); precondition(status == .success)
        for c in 0...1 { for j in 0..<Int(out.frameLength) { let x = Double(out.floatChannelData![c][j]); precondition(x.isFinite); result[(i<12 ? 0:2)+c] += x*x } }
    }; return result
 }
 static func main() throws {
    setbuf(stdout,nil); var s = SceneState(); s.spatial = false
    let dry = try render(s); print("dry",dry); precondition(dry[0]>0 && dry[1]<0.0001)
    s.spatial = true; s.mix = 0
    let left = try render(s); s.angle = 84; let right = try render(s); print("left",left,"right",right)
    precondition(left[0]>left[1] && right[1]>right[0] && left[1]>0)
    s.mix = 50
    var tails = Set<Double>()
    for i in rooms.indices { s.room = i; let v = try render(s); print(rooms[i],v); tails.insert(v[2]+v[3]) }
    precondition(tails.count == rooms.count); print("44.1k",try render(s,44100))
    print("Spatial PASS")
 }
}

extension SpatialRenderTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Spatial render")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try SpatialRenderTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SpatialRenderTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SpatialRenderTests-stderr.txt")
        }
    }
}
