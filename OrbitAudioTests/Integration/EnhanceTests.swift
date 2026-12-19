import Testing
import Foundation
enum EnhanceTests {
    static func main() throws {
        let legacy = try JSONDecoder().decode(SceneState.self,from:Data("{}".utf8))
        precondition(!legacy.usesFFT && !legacy.bodyEQ.enabled)
        var st = legacy
        st.spectral.enabled = true; st.spectral.lowHz = 2200; st.spectral.highHz = 3900
        st.spectral.thresholdDB = -45; st.spectral.ratio = 10; st.spectral.rangeDB = 6
        let restored = try JSONDecoder().decode(SceneState.self,from:JSONEncoder().encode(st))
        precondition(restored.spectral == st.spectral)
        let f = Feed(spectralEnabled:true)
        f.pendingMask = restored.spectral
        var block = 0
        func measure(_ hz: Double) -> Double {
            var x = [Float](repeating:0,count:512), l = x, r = x
            var sum = 0.0
            for j in 0..<70 {
                for k in x.indices { x[k] = Float(0.25*sin(2*Double.pi*hz*Double(block*512+k)/48000)) }
                x.withUnsafeBufferPointer { f.push($0.baseAddress!, $0.baseAddress!,512) }
                f.pull(Double(block*512),512,0,&l); f.pull(Double(block*512),512,1,&r); block += 1
                if j >= 60 { precondition(l == r); for v in l { sum += Double(v*v) } }
            }
            return 10*log10(sum/160)
        }
        let target = measure(3000), outside = measure(750)
        f.pendingMask.enabled = false; f.pendingCut.depthDB = 9
        let cut = measure(3000)
        f.pendingCut.protectLowHz = 2700; f.pendingCut.protectHighHz = 3300
        let safe = measure(3000)
        f.pendingBody.enabled = true; f.pendingBody.sustainDB = 6
        let body = measure(3000)
        print("target, outside, resonance, protected, sustain dB",target,outside,cut,safe,body)
        if abs(target+6)>0.3 || abs(outside)>0.1 || cut > -3 || abs(safe)>0.1 || body<4 { exit(1) }
        print("PASS: Enhance through stereo Feed")
    }
}

extension EnhanceTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Enhance")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try EnhanceTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "EnhanceTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "EnhanceTests-stderr.txt")
        }
    }
}
