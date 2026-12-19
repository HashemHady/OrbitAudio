import Testing
import Foundation
enum ToneColorTests {
    static func main() {
        let rate = 48000.0,n = 48000
        func level(_ x:[Float],_ hz:Double) -> Double {
            var a = 0.0, b = 0.0
            for i in n/2..<n { let t = Double(i)*2*Double.pi*hz/rate; a += Double(x[i])*cos(t); b += Double(x[i])*sin(t) }
            return 20*log10(max(1e-12,hypot(a,b)/(hz==0 ? 24000:12000)))
        }
        func tone(_ hz:Double) -> [Float] { (0..<n).map{Float(sin(Double($0)*2*Double.pi*hz/rate))} }
        if !HarnessArguments.current.contains("--decay") {
            for q in [1,2,4] {
                var db = [Double]()
                for hz in [100.0,1000,8000,14000,18000,20000] {
                    let color = ToneColor(rate:rate,factor:q); color.settings = .init(mode:.softClip,quality:q,drive:0,mix:1,trim:0)
                    var x = tone(hz).map{$0*0.001}, y = x; color.process(&x,&y,n); db.append(level(x,hz)+60)
                }
                print("Ripple 100Hz to 20k",q,db)
                if q > 1 { precondition(db.allSatisfy { abs($0) < 0.1 }, "passband ripple over 0.1 dB at \(q)x") }
            }
            for mode in [ToneColor.Mode.tube,.transformer,.excite] {
                let p = ToneColor(rate:rate,factor:4); p.settings = .init(mode:mode,quality:4,drive:12,mix:1,trim:0)
                var l = zip(tone(1000),tone(1300)).map{($0+$1)*0.2}, r = l; p.process(&l,&r,n)
                print(mode,"DC, IM300, H2, H3",[0,300,2000,3000].map{level(l,$0)}); precondition(level(l,0)<(-75))
            }
            let curve = QuietCurve(rate:rate); curve.settings.enabled = true
            for volume in [1.0,0.25,0.025,1] {
                curve.volume = volume; var l = tone(1000),r = l; curve.process(&l,&r,n)
                print("Quiet 1 kHz",volume,level(l,1000)); if volume==1 { precondition(abs(level(l,1000))<0.01) }
            }
        }
        let room = Reflections(rate:rate); room.settings = .init(mix:1,preMS:0,earlyMS:5,spread:0,earlyDB:0,low:1.6,mid:1,high:0.6)
        var l = [Float](repeating:0,count:n), r = l; room.process(&l,&r,1024); l[0] = 1; r[0] = 1; room.process(&l,&r,n)
        for (period,expected) in [(1776,1.6),(1488,1.0),(1104,0.6)] {
            let db = 20*log10(abs(Double(l[240+period*8]/l[240+period])))
            let rt = -60*7*Double(period)/rate/db; print("Decay s",rt,expected); precondition(abs(rt-expected)<0.03)
        }
        room.settings.mix = 0; room.process(&l,&r,n); precondition(l.allSatisfy{$0.isFinite && abs($0)<2})
        var x = tone(200), y = x; room.process(&x,&y,n); precondition(x==tone(200))
    }
}

extension ToneColorTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Tone color")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { ToneColorTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ToneColorTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ToneColorTests-stderr.txt")
        }
    }
}
