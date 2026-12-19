import Testing
import Foundation
enum BodyMovementTests {
    static func main() {
        let n = 48000
        if !HarnessArguments.current.contains("--fft") {
            var src = (0..<n).map { Float(0.03*sin(Double($0)*2*Double.pi*440/48000)) }
            for i in 20000..<21700 { src[i] += Float(0.8*exp(-Double(i-20000)/460)*sin(Double(i)*0.71)) }
            func render(_ attack:Double,_ body:Double) -> [Float] {
                let p = BodyEQ(rate:48000); p.settings = .init(enabled:true,attackDB:attack,sustainDB:body)
                var l = src,r = src; p.process(&l,&r,n); precondition(l==r); return l
            }
            let dry = render(0,0), a = render(6,0), b = render(0,6)
            let error = zip(dry,src).map{abs($0-$1)}.max()!
            func change(_ y:[Float],_ range:Range<Int>) -> Double {
                func power(_ x:[Float])->Double { range.reduce(0.0){$0+Double(x[$1]*x[$1])} }
                return 10*log10(power(y)/power(src))
            }
            let onset = 20000..<20500, pad = 36000..<40000
            print("Recombine peak error",error,"attack",change(a,onset),change(a,pad),"body",change(b,onset),change(b,pad))
            precondition(error<0.00001 && change(a,onset)>change(a,pad)+2 && change(b,pad)>change(b,onset)+2)
        }
        if HarnessArguments.current.contains("--body") { return }
        let p = SpectralOLA()!
        p.dynamics = .init(enabled:true,lowHz:1700,highHz:5000,thresholdDB:-45,ratio:10,rangeDB:8,attackMS:1,releaseMS:20)
        for f in [2250.0,3000,4125] {
            var l = (0..<n).map { i -> Float in
                let t = Double(i)*2*Double.pi/48000
                return Float(0.25*sin(f*t)+0.1*sin(750*t))
            }, r = l
            p.process(&l,&r,n); precondition(l==r)
            func gain(_ hz:Double,_ amp:Double) -> Double {
                var s = 0.0
                for i in 24000..<n { s += Double(l[i])*sin(Double(i-2048)*2*Double.pi*hz/48000) }
                return 20*log10(abs(s/12000/amp))
            }
            print("Moving",f,gain(f,0.25),"neighbor",gain(750,0.1))
            precondition(abs(gain(f,0.25)+8)<0.25 && abs(gain(750,0.1))<0.1)
        }
        p.reset(); var l = [Float](repeating:0,count:8192); l[3000] = 1; var r = l
        p.dynamics.thresholdDB = -80; p.process(&l,&r,8192)
        let peak = l.indices.max { abs(l[$0]) < abs(l[$1]) }!
        let pre = l[..<peak].reduce(0.0){$0+Double($1*$1)}
        print("Transient peak",peak,"pre-energy dB",10*log10(max(pre,1e-16)))
        precondition(peak==5048 && pre<0.1 && l==r)
    }
}

extension BodyMovementTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Body movement")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { BodyMovementTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "BodyMovementTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "BodyMovementTests-stderr.txt")
        }
    }
}
