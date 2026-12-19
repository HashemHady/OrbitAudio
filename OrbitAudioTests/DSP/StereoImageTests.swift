import Testing
import Foundation
enum StereoImageTests {
    static func main() {
        let n = 4096, a = Analyzer(rate:48000)
        let x = (0..<n).map { Float(sin(Double($0)*Double.pi/64)) }
        let z = [Float](repeating:0,count:n), inv = x.map { -$0 }
        let q = (0..<n).map { Float(cos(Double($0)*Double.pi/64)) }
        if !HarnessArguments.current.contains("--imaging-only") {
        for (l,r,expected) in [(x,x,1.0),(x,inv,-1.0),(x,q,0.0),(z,z,2.0)] {
            a.writePre(l,r,n); a.writePost(l,r,n); a.update(dt:0.1)
            let snap = a.snapshot().image!
            if expected == 2 { precondition(snap.silent && snap.correlation == nil) }
            else { precondition(abs(snap.correlation!-expected)<0.00001) }
            if expected == 1 { precondition(snap.points.allSatisfy { $0.x == 0 }) }
            if expected == -1 { precondition(snap.points.allSatisfy { $0.y == 0 }) }
            print("correlation",snap.correlation as Any,"silent",snap.silent)
        }
        }
        func render(_ input:[Float], _ config:(inout Imaging.Settings)->Void) -> ([Float],[Float]) {
            let im = Imaging(rate:48000); im.settings.enabled = true; config(&im.settings)
            var l = input, r = input.map { -$0 }; im.process(&l,&r,n); return (l,r)
        }
        let split = render(x){ $0.bassWidth = 0.5; $0.midWidth = 0.5; $0.highWidth = 0.5; $0.highPan = 0.5; $0.midPan = 0.5; $0.bassPan = 0.5 }
        let error = zip(split.0,x).map { abs($0-$1*0.25) }.max()!
        precondition(error < 1e-7 && zip(split.1,x).allSatisfy { abs($0+$1*0.5)<1e-7 })
        print("Active split peak error",error)
        if HarnessArguments.current.contains("--split-only") { return }
        let flat = render(x){_ in}; precondition(flat.0 == x && flat.1 == inv)
        let tone = (0..<n).map { Float(sin(Double($0)*2*Double.pi*40/48000)) }
        let bass = render(tone){ $0.monoBassHz = 200 }
        let peak = bass.0.suffix(2048).map(abs).max()!
        precondition(peak < 0.05)
        var impulse = z; impulse[0] = 1
        let delay = render(impulse){ $0.leftMS = 2.5/48 }
        precondition(delay.0[2] == 0.5 && delay.0[3] == 0.5 && delay.1[0] == -1)
        let phase = render(x){ $0.leftPhaseHz = 500 }
        let power = phase.0.suffix(2048).reduce(0.0){$0+Double($1*$1)}/1024
        precondition(abs(power-1)<0.0001 && phase.0 != x)
        let f = Feed(); f.auditionMono.store(true,ordering:.relaxed)
        f.push(x,inv,512); var l = z, r = z; f.pull(0,512,0,&l); f.pull(0,512,1,&r)
        precondition(l[128..<512].allSatisfy{$0==0} && r[128..<512].allSatisfy{$0==0})
        f.auditionMono.store(false,ordering:.relaxed); f.push(x,inv,512); f.pull(512,512,0,&l); f.pull(512,512,1,&r)
        precondition(l[128..<512] == x[128..<512] && r[128..<512] == inv[128..<512])
        print("PASS: stereo fold and release, unity, bass peak dB",20*log10(peak),"delay 2.5 frames; allpass power",power)
    }
}

extension StereoImageTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Stereo image")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { StereoImageTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "StereoImageTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "StereoImageTests-stderr.txt")
        }
    }
}
