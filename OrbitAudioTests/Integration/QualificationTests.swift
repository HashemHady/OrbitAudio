import Testing
import AVFoundation
import Foundation
enum QualificationTests {
    static func main() throws {
        // Render timing is compared between runs, so measure at the audio thread's priority (performance cores).
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        let args = HarnessArguments.current.dropFirst()
        func run(_ name:String)->Bool { args.isEmpty || args.contains(name) }
        if run("routes") {
            let a = Taps.Source(buffer:0,planar:false,gain:1), b = Taps.Source(buffer:1,planar:false,gain:1)
            var eq = EQState(); eq.left.preamp = -6; eq.autoHeadroom = false
            b.eq = EQProcessor(capacity:64); b.eq!.update(eq,rate:48000)
            var output = [Float]()
            let mixer = Taps.Mixer(sources:[a,b],bufferCount:2,firstTapBuffer:0) { l,r,n in output = [l[n-1],r[n-1]] }
            let buffers = AudioBufferList.allocate(maximumBuffers:2)
            defer { free(buffers.unsafeMutablePointer) }
            buffers.unsafeMutablePointer.pointee.mNumberBuffers = 2
            var x = [Float](repeating:0,count:4096),y = x
            for i in 0..<2048 { x[2*i] = 0.2; y[2*i+1] = 0.4 }
            x.withUnsafeMutableBytes { p in y.withUnsafeMutableBytes { q in
                buffers[0] = AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(p.count),mData:p.baseAddress)
                buffers[1] = AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(q.count),mData:q.baseAddress)
                mixer.render(UnsafePointer(buffers.unsafeMutablePointer))
            } }
            print("Two streams",output); precondition(abs(output[0]-0.2)<0.00001 && abs(output[1]-0.200475)<0.0001)
            var over = SceneState(); for i in 0..<5 { over.appEQ[String(i)] = eq }; precondition(over.routeError != nil)
        }
        let rate = 48000.0, n = 48000, markdown = args.contains("--markdown")
        var dry = SceneState(); dry.spatial = false; dry.volume = 1; dry.mix = 0
        var lab = dry; lab.eq.phase = .linear; lab.eq.labLength = 8192; lab.eq.labWindow = "hann"
        var dynamic = dry
        var band = EQBand(kind:.peak,frequency:1000,gain:-6,q:1); band.dynamics.enabled = true; band.dynamics.threshold = -30
        dynamic.eq.left.mode = .expert; dynamic.eq.left.expert = [band]
        var spectral = dry; spectral.spectral.enabled = true
        var suppression = dry; suppression.suppression.depthDB = 3
        var body = dry; body.bodyEQ.enabled = true; body.bodyEQ.attackDB = 1
        var imaging = dry; imaging.imaging.enabled = true; imaging.imaging.midWidth = 1.3
        var ir = dry; ir.roomIR = RoomIR(asset:try ImpulseAsset([[1,0,0.2]],rate:rate),mix:0.2,trim:-3)
        var reflections = dry; reflections.reflections.mix = 0.15
        var quiet = dry; quiet.quiet.enabled = true; quiet.quiet.reference = 1; quiet.volume = 0.5
        func color(_ q:Int) -> SceneState { var c = dry; c.color = .init(mode:.tube,quality:q,drive:6,mix:0.3,trim:-6); return c }
        var stack = lab; stack.color = .init(mode:.tube,quality:4,drive:6,mix:0.3,trim:-6)
        stack.reflections.mix = 0.15; stack.spectral.enabled = true; stack.suppression.depthDB = 3
        stack.imaging.enabled = true; stack.bodyEQ.enabled = true; stack.bodyEQ.attackDB = 1
        stack.roomIR = RoomIR(asset:try ImpulseAsset([[1,0,0.2]],rate:rate),mix:0.2,trim:-3)
        var reverse = stack; reverse.colorFirst = true
        let scenes:[(String,SceneState,Bool)] = [("clean",dry,false),("dynamic EQ",dynamic,false),("spectral",spectral,false),
            ("suppression",suppression,false),("body",body,false),("imaging",imaging,false),("IR",ir,false),
            ("reflections",reflections,false),("color 1x",color(1),true),("color 2x",color(2),true),("color 4x",color(4),true),
            ("quiet",quiet,false),("hann",lab,false),("combined",stack,true),("reordered",reverse,true)]
        let fmt = AVAudioFormat(standardFormatWithSampleRate:rate,channels:2)!
        /// Renders 288 blocks of 512 frames from a fresh Space fed by `input`; returns output (left) and per-block µs.
        func render(_ scene:SceneState,_ input:(Int)->Float) throws -> (out:[Double], us:[Double], latency:Int) {
            let src = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:UInt32(n))!; src.frameLength = UInt32(n)
            for c in 0..<2 { for i in 0..<n { src.floatChannelData![c][i] = input(i) } }
            let s = try Space(rate:rate,state:scene,preview:src,offline:true)
            defer { s.stop() }
            let latency = s.feed.analyzer.latency+s.limiterKernel.latencySamples
            let tmp = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:512)!
            var times = [Double](), values = [Double]()
            for _ in 0..<288 {
                let start = DispatchTime.now().uptimeNanoseconds
                guard try s.engine.renderOffline(512,to:tmp) == .success else { throw Compare.Failure.offline }
                times.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1000)
                for i in 0..<512 { values.append(Double(tmp.floatChannelData![0][i])) }
            }
            return (values, Array(times.dropFirst(8)).sorted(), latency)
        }
        func tone(_ amp:Double) -> (Int)->Float { { i in Float(amp*sin(Double(i)*2*Double.pi*1000/rate)) } }
        var seed:UInt64 = 1
        func tiny(_ i:Int) -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(seed >> 33) - (1 << 30))/Float(1 << 30)*1e-30 }
        if markdown {
            print("# Orbit Audio · full-chain qualification (T33)\n")
            print("Offline render at 48 kHz, 288 blocks of 512 frames (3.07 s) per measurement, first 8 blocks excluded from timing. Residual is everything except the 1 kHz fundamental for a −20 dBFS tone (last second, after 2 s of settling). Peak is the true peak with a full-scale 1 kHz tone into the chain and its limiter. Denormal is the p99 render time with 1e-30 noise divided by the p99 with the −20 dBFS tone (must stay ≤ 2). Generated by `build/QualificationTests --markdown`; timings vary with machine load.\n")
            print("| scene | delay frames | delay ms | residual dBc | peak dBTP (0 dBFS in) | p99 µs | max µs | denormal ratio | note |")
            print("|---|---|---|---|---|---|---|---|---|")
        }
        var failures = [String]()
        for (name,scene,deliberate) in scenes where args.isEmpty || markdown || run(name) {
            let quietRun = try render(scene,tone(0.1))
            let values = quietRun.out
            var re = 0.0, im = 0.0, energy = 0.0
            let m = Loudness(rate:rate)
            for i in 0..<n {
                let x = values[values.count-n+i], t = Double(i)*2*Double.pi*1000/rate
                re += x*cos(t); im += x*sin(t); energy += x*x; m.add(x,x)
            }
            let main = 2*(re*re+im*im)/Double(n)
            precondition(main>0 && energy.isFinite, "\(name): silent or non-finite output")
            let residual = 10*log10(max(1e-15,(energy-main)/main))
            let loud = try render(scene,tone(1.0)), meter = Loudness(rate:rate)
            for x in loud.out.suffix(n) { meter.add(x,x) }
            let tinyRun = try render(scene,tiny)
            let p99 = quietRun.us[Int(Double(quietRun.us.count)*0.99)]
            // Denormals slow every block, while scheduling noise only moves the tail, so compare medians.
            let median = quietRun.us[quietRun.us.count/2], tinyMedian = tinyRun.us[tinyRun.us.count/2]
            let ratio = tinyMedian/median
            if name == "hann" && quietRun.latency != 104+512+4096 { failures.append("hann latency \(quietRun.latency) != 104 + 512 + 8192/2") }
            if !deliberate && residual > -60 { failures.append("\(name): residual \(residual) dBc above −60") }
            if let tp = meter.truePeak, tp > 0.05 { failures.append("\(name): true peak \(tp) dBTP over 0") }
            if ratio > 2 { failures.append("\(name): denormal input slows render \(ratio)×") }
            if markdown {
                print(String(format:"| %@ | %d | %.2f | %.1f | %.2f | %.0f | %.0f | %.2f | %@ |",name,quietRun.latency,Double(quietRun.latency)*1000/rate,residual,meter.truePeak ?? -.infinity,p99,quietRun.us.last!,ratio,deliberate ? "deliberate distortion" : ""))
            } else {
                print(name,"delay frames",quietRun.latency,"residual dBc",residual,"peak dBTP",meter.truePeak ?? -.infinity,"p99 us",p99,"max us",quietRun.us.last!,"denormal ratio",ratio)
            }
        }
        if !failures.isEmpty { failures.forEach { print("FAIL:",$0) }; exit(1) }
        if !markdown { print("PASS: QualificationTests") }
    }
}

extension QualificationTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Qualification")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try QualificationTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "QualificationTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "QualificationTests-stderr.txt")
        }
    }
}
