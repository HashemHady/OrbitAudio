import Testing
import Foundation
enum LoudnessTests {
    static func main() {
        let m = Loudness(rate:48000)
        for _ in 0..<24000 { m.add(0,0) }
        precondition(m.integrated == nil && m.momentary == nil && m.truePeak == nil)
        for i in 0..<384000 {
            let x = (i<192000 ? 0.1:0.025)*sin(2*Double.pi*1000*Double(i)/48000)
            m.add(x,x)
            if i==191999 { print("Steady",m.momentary!,m.short!,m.truePeak!); precondition(abs(m.short!+20)<0.2 && abs(m.truePeak!+20)<0.1) }
        }
        for _ in 0..<192000 { m.add(0,0) }
        print("Step integrated",m.integrated!,"LRA",m.range!,"silence",m.momentary as Any)
        precondition(abs(m.integrated!+22.8)<0.2)
        precondition(m.momentary == nil && m.short == nil)
        if HarnessArguments.current.contains("--ffmpeg") { compare() }
    }

    // MARK: T27 · independent meter (ffmpeg ebur128)

    static let rate = 48000
    typealias Fixture = (name:String, l:[Float], r:[Float])

    static func fixtures() -> [Fixture] {
        func tone(_ amp:Double, _ hz:Double, _ n:Int, phase:Int = 0) -> [Float] {
            (0..<n).map { Float(amp*sin(2*Double.pi*hz*Double($0+phase)/Double(rate))) }
        }
        let silence = [Float](repeating:0, count:rate*10)
        // 1 kHz step: 4 s at 0.1, 4 s at 0.025, 4 s silence (the existing case).
        let step = tone(0.1,1000,rate*4) + tone(0.025,1000,rate*4,phase:rate*4) + [Float](repeating:0,count:rate*4)
        // Seeded pink noise (Paul Kellet filter), left about 6 dB louder than right, 20 s.
        var seed: UInt64 = 0x5EED
        func white() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(Int64(seed >> 11) - (1 << 52)) / Double(1 << 52) }
        func pink(_ n:Int, _ gain:Double) -> [Float] {
            var b = [Double](repeating:0,count:7)
            return (0..<n).map { _ in
                let w = white()
                b[0] = 0.99886*b[0]+w*0.0555179; b[1] = 0.99332*b[1]+w*0.0750759; b[2] = 0.96900*b[2]+w*0.1538520
                b[3] = 0.86650*b[3]+w*0.3104856; b[4] = 0.55000*b[4]+w*0.5329522; b[5] = -0.7616*b[5]-w*0.0168980
                let p = b[0]+b[1]+b[2]+b[3]+b[4]+b[5]+b[6]+w*0.5362; b[6] = w*0.115926
                return Float(p*gain)
            }
        }
        let pl = pink(rate*20, 0.05), pr = pink(rate*20, 0.025)
        let gap = silence + tone(0.1,1000,rate*10)
        return [("step",step,step), ("pink",pl,pr), ("silence-then-tone",gap,gap), ("silence",silence,silence)]
    }

    static func writeWAV(_ path:String, _ l:[Float], _ r:[Float]) {
        var d = Data()
        func u32(_ v:UInt32) { withUnsafeBytes(of:v.littleEndian) { d.append(contentsOf:$0) } }
        func u16(_ v:UInt16) { withUnsafeBytes(of:v.littleEndian) { d.append(contentsOf:$0) } }
        let bytes = UInt32(l.count*8)
        d.append(contentsOf:Array("RIFF".utf8)); u32(36+bytes); d.append(contentsOf:Array("WAVEfmt ".utf8))
        u32(16); u16(3); u16(2); u32(UInt32(rate)); u32(UInt32(rate*8)); u16(8); u16(32)
        d.append(contentsOf:Array("data".utf8)); u32(bytes)
        for i in l.indices { u32(l[i].bitPattern); u32(r[i].bitPattern) }
        FileManager.default.createFile(atPath:path, contents:d)
    }

    static func ffmpeg(_ path:String) -> (i:Double, lra:Double, tp:Double)? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath:"/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-nostdin","-nostats","-hide_banner","-i",path,"-filter_complex","ebur128=peak=true","-f","null","-"]
        p.standardError = pipe; p.standardOutput = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let text = String(decoding:pipe.fileHandleForReading.readDataToEndOfFile(), as:UTF8.self); p.waitUntilExit()
        guard let summary = text.range(of:"Summary:") else { return nil }
        let tail = String(text[summary.upperBound...])
        func value(_ key:String) -> Double? {
            guard let r = tail.range(of:key) else { return nil }
            let rest = tail[r.upperBound...].drop { $0 == " " }
            return Double(rest.prefix { "-0123456789.inf".contains($0) })
        }
        guard let i = value("I:"), let lra = value("LRA:"), let tp = value("Peak:") else { return nil }
        return (i, lra, tp)
    }

    static func compare() {
        guard FileManager.default.isExecutableFile(atPath:"/opt/homebrew/bin/ffmpeg") else { print("SKIP: ffmpeg not found"); return }
        let dir = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        var failures = [String]()
        print("| fixture | Orbit I | ffmpeg I | Orbit LRA | ffmpeg LRA | Orbit TP | ffmpeg TP |")
        print("|---|---|---|---|---|---|---|")
        for f in fixtures() {
            let m = Loudness(rate:Double(rate))
            for i in f.l.indices { m.add(Double(f.l[i]),Double(f.r[i])) }
            let path = (dir as NSString).appendingPathComponent("orbit-levels-\(f.name).wav")
            writeWAV(path,f.l,f.r)
            guard let ref = ffmpeg(path) else { failures.append("\(f.name): ffmpeg output not parsed"); continue }
            func s(_ v:Double?) -> String { v.map { String(format:"%.2f",$0) } ?? "nil" }
            print("| \(f.name) | \(s(m.integrated)) | \(s(ref.i)) | \(s(m.range)) | \(s(ref.lra)) | \(s(m.truePeak)) | \(s(ref.tp)) |")
            if f.name == "silence" {
                if m.integrated != nil || m.momentary != nil || m.truePeak != nil { failures.append("silence: Orbit reported a level") }
                continue
            }
            guard let i = m.integrated, let lra = m.range, let tp = m.truePeak else { failures.append("\(f.name): Orbit reported nil"); continue }
            if abs(i-ref.i) > 0.2 { failures.append("\(f.name): integrated off by \(i-ref.i) LU") }
            if abs(lra-ref.lra) > 1 { failures.append("\(f.name): LRA off by \(lra-ref.lra) LU") }
            if abs(tp-ref.tp) > 0.2 { failures.append("\(f.name): true peak off by \(tp-ref.tp) dB") }
        }
        if failures.isEmpty { print("PASS: Orbit loudness matches ffmpeg ebur128") }
        else { failures.forEach { print("FAIL:",$0) }; exit(1) }
    }
}

extension LoudnessTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Loudness")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { LoudnessTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "LoudnessTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "LoudnessTests-stderr.txt")
        }
    }
}
