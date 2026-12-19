import Testing
import Foundation
enum AcousticTests {
    static func main() throws {
        let rate = 48000.0, n = 48000
        let z = [Float](repeating:0,count:n)
        let wanted = HarnessArguments.current.dropFirst()
        func run(_ k:String) -> Bool { wanted.isEmpty || wanted.contains(k) }
        if run("ir") {
            let asset = try ImpulseAsset([[1,0.25,-0.5],[1,-0.25,0.125]],rate:rate)
            let ir = RoomIR(asset:asset,mix:1,trim:0)
            let conv = LinearPhaseEQ(phase:.minimum,rate:rate,impulseCapacity:ImpulseAsset.limit)
            conv.publish(try ir.filters(rate:rate))
            var l = z,r = z
            l[0] = 1; l[511] = 0.5; r = l
            conv.process(&l,&r,2048)
            var worst:Float = 0
            for (ch,y) in [l,r].enumerated() {
                var ref = z
                for k in 0..<3 { ref[512+k] += asset.channels[ch][k]; ref[1023+k] += asset.channels[ch][k]*0.5 }
                for k in 0..<2048 { worst = max(worst,abs(y[k]-ref[k])) }
            }
            let invalid = try? ImpulseAsset([[.nan]],rate:rate)
            let converted = try asset.render(at:96000)
            print("IR error",worst,"resampled frames",converted[0].count)
            precondition(worst<1e-5 && invalid == nil && converted[0].count == 6)
            conv.publish([[1]]); l = z; r = z; l[1200] = 1; r[1200] = 1; conv.process(&l,&r,3072)
            precondition(abs(l[1712]-1)<1e-5 && abs(r[1712]-1)<1e-5)
        }
        if run("room") {
            let room = Reflections(rate:rate); var x = z, y = z
            room.settings = .init(mix:1,preMS:10,earlyMS:10,spread:0.5,earlyDB:0,low:1,mid:1,high:1)
            room.process(&x,&y,1024) // settle the wet ramp before injecting the probe
            x[0] = 1; y[0] = 1; room.process(&x,&y,n)
            print("Arrivals",x.firstIndex(where:{abs($0)>0.1}) as Any,y.firstIndex(where:{abs($0)>0.1}) as Any)
            precondition(x.firstIndex(where:{abs($0)>0.1}) == 960 && y.firstIndex(where:{abs($0)>0.1}) == 1152)
            precondition(x[960] == 1 && y[1152] == 1 && x.allSatisfy{$0.isFinite})
        }
        if run("quiet") {
            let q = QuietCurve.Settings(enabled:true,reference:0.8,bass:6,treble:4,span:20)
            let values = [1,0.8,0.4,0.2,0.08,0,0.8].map(q.amount)
            print("Quiet",values); precondition(values.prefix(6).sorted() == Array(values.prefix(6)) && values[1]==0 && values[5]==1 && values.last==0)
        }
        if run("color") {
            var alias = [Double](), totals = [Double]()
            for up in [1,2,4] {
                let tone = ToneColor(rate:rate,factor:up)
                tone.settings = .init(mode:.softClip,quality:up,drive:14,mix:1,trim:0)
                var x = (0..<n).map { Float(0.7*sin(Double($0)*2*Double.pi*10000/rate)) }, y = x
                let start = DispatchTime.now().uptimeNanoseconds
                tone.process(&x,&y,n)
                let spent = Double(DispatchTime.now().uptimeNanoseconds-start)/1e7
                func level(_ hz:Double) -> Double {
                    var a = 0.0,b = 0.0
                    for i in 24000..<n { let t = 2*Double.pi*hz*Double(i)/rate; a += Double(x[i])*cos(t); b += Double(x[i])*sin(t) }
                    return 20*log10(max(1e-12,hypot(a,b)/12000))
                }
                // Total aliasing: everything left after removing the 10 kHz fundamental (no true harmonic lies below 24 kHz).
                var fa = 0.0, fb = 0.0
                for i in 24000..<n { let t = 2*Double.pi*10000*Double(i)/rate; fa += Double(x[i])*cos(t); fb += Double(x[i])*sin(t) }
                fa /= 12000; fb /= 12000
                var res = 0.0
                for i in 24000..<n { let t = 2*Double.pi*10000*Double(i)/rate; let e = Double(x[i])-fa*cos(t)-fb*sin(t); res += e*e }
                let total = 10*log10(max(1e-24,res/24000))
                totals.append(total)
                alias.append(level(18000)); print("Quality",up,"CPU %",spent,"fundamental",level(10000),"alias 18k",alias.last!,"total alias dB",total)
                let clean = ToneColor(rate:rate,factor:up); var a = z, b = z; a[0] = 1; clean.process(&a,&b,1000)
                precondition(a[clean.latency]==1 && a.reduce(0,+)==1)
            }
            precondition(alias[1]<alias[0]-20 && alias[2]<alias[0]-20)
            precondition(totals[2]<totals[1]-3, "4x must alias at least 3 dB less than 2x in total")
        }
        if run("fifo") {
            let f = Feed(); var x = z, y = z
            for i in x.indices { x[i] = 0.125; y[i] = -0.125 }
            f.push(x,y,48000); f.push(x,y,48000)
            precondition(f.dropped.load(ordering:.relaxed) == 48000)
            var a = z, b = z
            for j in 0..<90 { f.pull(Double(j*512),512,0,&a); f.pull(Double(j*512),512,1,&b) }
            f.push(x,y,32000); f.pull(50000,512,0,&a); f.pull(50000,512,1,&b)
            precondition(a[511]==0.125 && b[511] == -0.125 && f.captureStats.2==80000)
            print("FIFO full rejection and wrap passed")
        }
        print("PASS: AcousticTests")
    }
}

extension AcousticTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Acoustic")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try AcousticTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "AcousticTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "AcousticTests-stderr.txt")
        }
    }
}
