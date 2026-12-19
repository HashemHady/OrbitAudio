import Testing
import Foundation
import AVFoundation
enum ScenePassTests {
    static func main() throws {
        let args = HarnessArguments.current.dropFirst()
        func run(_ key:String) -> Bool { args.isEmpty || args.contains(key) }
        if run("detector") {
            var b = EQBand(kind:.peak,frequency:500,gain:0,q:1)
            b.dynamics.enabled = true; b.dynamics.customDetector = true; b.dynamics.detectorHz = 6000; b.dynamics.detectorQ = 5
            var st = EQState(); st.left.mode = .expert; st.left.expert = [b]
            let d = DynamicEQ(); d.update(st,rate:48000); d.listen(b.id)
            var src = [Float]()
            for i in 0..<4800 { let t = Double(i)*2*Double.pi/48000; src.append(Float(0.15*(sin(t*6000)+sin(t*500)))) }
            func measure(_ x:[Float],_ hz:Double)->Double {
                var s = 0.0
                for i in 2400..<4800 { s += Double(x[i])*sin(Double(i)*2*Double.pi*hz/48000) }
                return abs(s/1200)
            }
            var l = src,r = src; d.process(&l,&r,4800)
            print("Listen amplitudes",measure(l,6000),measure(l,500))
            precondition(measure(l,6000)>0.13 && measure(l,500)<0.01)
            d.listen(nil); l = src; r = src; d.process(&l,&r,4800); precondition(measure(l,500)>0.05)
            let p = SpectralOLA()!; p.suppression.depthDB = 8; p.process(&l,&r,4800)
            print("Overlay peak",p.reductionDB().max()!); precondition(p.reductionDB().max()!>5)
        }
        var scene = SceneState(); scene.spatial = false; scene.volume = 0.6; scene.mix = 19
        scene.roomIR = RoomIR(asset:try ImpulseAsset([[1,0.1]],rate:48000),mix:0.25,trim:-6)
        scene.color = .init(mode:.tube,quality:2,drive:3,mix:0.2,trim:-3)
        scene.eq.left.basic = [1,-2,2]
        if run("library") {
            let data = try SceneFile(scene:scene).encode(), other = SceneState()
            let full = try SceneFile.decode(data,into:other,part:.full)
            let room = try SceneFile.decode(data,into:other,part:.reverb)
            precondition(full==scene && room.eq==other.eq && room.limiter==other.limiter && room.roomIR==scene.roomIR)
            precondition((try? SceneFile.decode(data.dropLast(),into:other,part:.full)) == nil)
            var future = try JSONSerialization.jsonObject(with:data) as! [String:Any]; future["version"] = 2
            let futureData = try JSONSerialization.data(withJSONObject:future)
            precondition((try? SceneFile.decode(futureData,into:other,part:.full)) == nil)
            var target = scene; target.eq.left.basic[0] = 9
            for t in [0.0,1,0.5,0.1,0.9,0] {
                let v = try SceneFile.morph(scene,target,t); precondition(abs(v.eq.left.basic[0]-(1+8*t))<0.00001)
            }
            precondition((try? SceneFile.morph(scene,other,0.5)) == nil)
            print("Library roundtrip, reverb-only, corrupt/future refusal, morph endpoints and reversal passed")
        }
        if run("portable") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let file = folder.appendingPathComponent("portable.scene")
            scene.colorFirst = true
            try SceneFile(scene:scene).encode().write(to:file,options:.atomic)
            let restored = try SceneFile.decode(Data(contentsOf:file),into:SceneState(),part:.full)
            precondition(restored.colorFirst && restored == scene)
            var missing = scene; missing.roomIR.asset = nil
            precondition((try? SceneFile(scene:missing).encode()) == nil)
            let fmt = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
            let src = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:96000)!; src.frameLength = 96000
            for c in 0..<2 {
                src.floatChannelData![c].update(repeating:0,count:96000)
                for i in stride(from:12000, to:94000, by:12000) { src.floatChannelData![c][i] = 0.2 }
            }
            let a = try Compare.render(src,scene:scene), b = try Compare.render(src,scene:restored)
            var e:Float = 0
            for c in 0..<2 { for i in 0..<96000 { e = max(e,abs(a.floatChannelData![c][i]-b.floatChannelData![c][i])) } }
            print("Portable render max error",e); precondition(e<1e-5)
        }
        if run("alignment") {
            var flat = SceneState(); flat.spatial = false; flat.mix = 0; flat.volume = 1
            flat.eq.phase = .linear; flat.eq.labLength = 4096
            flat.roomIR = RoomIR(asset:try ImpulseAsset([[1]],rate:48000),mix:1,trim:0)
            let fmt = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
            let src = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:96000)!; src.frameLength = 96000
            for c in 0..<2 {
                for i in 0..<96000 { src.floatChannelData![c][i] = Float(0.03*sin(Double(i)*0.17)) }
                src.floatChannelData![c][17777] = 0.4
            }
            let pair = try Compare.pair(src,scene:flat)
            for b in pair {
                let x = b.floatChannelData![0]; let peak = (0..<96000).max { abs(x[$0])<abs(x[$1]) }!
                print("Aligned peak",peak,x[peak]); precondition(peak == 17777 && abs(x[peak])<=0.40001)
            }
            var seed:UInt64 = 42, correct = 0
            for i in 0..<32 {
                seed = seed &* 6364136223846793005 &+ 1
                let bit = (seed >> 63) == 1; var t = BlindTrial(xIsB:bit)
                precondition(t.result == nil); t.guess(i%2==0 ? bit : !bit)
                if t.result == true { correct += 1 }
            }
            precondition(correct == 16); print("Seeded score",correct)
        }
        if run("compare") {
            let fmt = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
            let src = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:96000)!; src.frameLength = 96000
            for c in 0..<2 { src.floatChannelData![c].update(repeating:0,count:96000) }
            precondition((try? Compare.measure(src)) == nil)
            for c in 0..<2 { for i in 0..<96000 { src.floatChannelData![c][i] = Float(0.15*sin(Double(i)*2*Double.pi*1000/48000)) } }
            let pair = try Compare.pair(src,scene:scene)
            let a = try Compare.measure(pair[0]), b = try Compare.measure(pair[1]); print("ABX integrated, true peak",a,b)
            precondition(abs(a.0-b.0)<0.3)
            for bit in [true,false,true,true,false] { var t = BlindTrial(xIsB:bit); precondition(t.result==nil && t.index(2)==(bit ? 1:0)); t.guess(bit); t.guess(!bit); precondition(t.result==true) }
        }
        if run("reorder") {
            // Stage order is part of the scene: it persists, and morphing across different orders is refused.
            var a = SceneState(); a.color.mode = .tube; a.color.mix = 0.5
            var b = a; b.colorFirst = true
            let data = try SceneFile(scene:b).encode()
            let reloaded = try SceneFile.decode(data,into:a,part:.full); precondition(reloaded.colorFirst)
            do { _ = try SceneFile.morph(a,b,0.5); preconditionFailure("morph across stage orders must throw") }
            catch SceneFile.Problem.incompatible {}
        }
        print("PASS: ScenePassTests")
    }
}

extension ScenePassTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Scene pass")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try ScenePassTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "ScenePassTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "ScenePassTests-stderr.txt")
        }
    }
}
