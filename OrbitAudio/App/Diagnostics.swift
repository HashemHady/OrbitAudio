#if !ORBIT_DIAGNOSTICS_HARNESS
import SwiftUI
import AppKit

extension Studio {
    func diagnose() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--check-rules") {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-rules.txt")
            var wide = SceneState(); wide.angle = 80; wide.volume = 0.5
            saved = ["Wide":wide]
            let name = "device:"+Taps.normalized(Taps.output())
            rules = [name:"Wide"]; activeRule = ""; ruleApplied = false; state = SceneState(); state.volume = 0.3
            refresh(); let applied = state.angle
            rules = [:]; activeRule = ""; refresh(); let reverted = state.angle
            try? "rule=\(name) applied=\(applied) reverted=\(reverted) volumeKept=\(state.volume) outputs=\(outputs)".write(to:log,atomically:true,encoding:.utf8)
            return
        }
        guard args.contains("--check-preview") || args.contains("--check-live") else {return}
        let live = args.contains("--check-live")
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-check.txt")
        func record(_ text:String) {try? text.write(to:log,atomically:true,encoding:.utf8)}
        record("starting")
        holdRules = true
        let originalEQ = state.eq
        if args.contains("--linear") { state.eq.phase = .linear }
        run(live ? .live : .preview)
        guard let s = space else {record("Start failed: " + error); return}
        let start = Date()
        var peak:Float = 0
        Timer.scheduledTimer(withTimeInterval:0.05,repeats:true){ [weak self] timer in
            guard let self, self.space === s else {timer.invalidate(); return}
            peak = max(peak,s.meter.values(s.stereo.sampleRate).max() ?? 0)
            if Date().timeIntervalSince(start) >= (live ? 6.0 : 1.4) {
                timer.invalidate()
                let (input,cross,frames) = s.feed.captureStats
                let result = "device=\(self.device) live=\(live) rate=\(s.stereo.sampleRate) capturePeak=\(input) crossings=\(cross) frames=\(frames) estHz_at_device_rate=\(Double(cross)/2/(Double(frames)/s.stereo.sampleRate)) spectrumPeak=\(peak) running=\(s.engine.isRunning) limiter=\(self.state.limiter.enabled ? "on" : "off") ceiling=\(self.state.limiter.ceiling) limiterLatencyMs=\(s.limiterKernel.latencySeconds*1000) limiterGR=\(s.limiterKernel.reduction) eqDesign=\(self.state.eq.left.design.rawValue) eqOffset=\(self.state.eq.analysis(rate:s.stereo.sampleRate).offset)"
                let phase = self.state.eq.phase
                self.stop(); record(result+" phase=\(phase.rawValue) linearLatencyMs=\(Double(s.feed.linear?.latencySamples ?? 0)/s.stereo.sampleRate*1000) stopped=\(self.mode == .idle)")
                if self.state.eq != originalEQ { self.state.eq = originalEQ; self.stop() }
                self.holdRules = false
            }
        }
    }
}
#endif

// MARK: - T01 offline baseline harness
// Standalone: never starts Studio or Taps or writes the app defaults. Build and run with the command in README.md.
#if ORBIT_DIAGNOSTICS_HARNESS
import Foundation
import AVFoundation
import CryptoKit

@main struct OrbitBaseline {
    struct Signal { let name: String; let l: [Float]; let r: [Float] }
    struct Scene { let name: String; let state: SceneState; let dry: Bool }
    struct Timing: Codable { var blocks = 0, budgetUs = 0.0, minUs = 0.0, medianUs = 0.0, p99Us = 0.0, maxUs = 0.0, realtimeFactor = 0.0 }
    struct Entry: Codable {
        var signal = "", scene = "", dry = true, file = "", frames = 0, sha256 = "", replaySha256 = "", identical = false, peak: Float = 0
        var finite = true, timing = Timing()
    }

    static let rate = 48_000.0
    static let suiteName = "local.hashem.OrbitAudio.T01-baseline.\(UUID().uuidString)"

    // Deterministic seeded noise (xorshift64*), independent of the system RNG.
    static func noise(count: Int, seed: UInt64, amp: Float) -> [Float] {
        var x = seed
        return (0..<count).map { _ in
            x ^= x >> 12; x ^= x << 25; x ^= x >> 27
            let v = Double((x &* 2685821657736338717) >> 11) / Double(1 << 53)
            return Float(v * 2 - 1) * amp
        }
    }

    static func signals(rate: Double) -> [Signal] {
        let n = Int(rate)
        let impulse = (0..<n).map { $0 == 1024 ? Float(1) : 0 }
        let f0 = 20.0, f1 = 20_000.0, T = Double(n) / rate, k = log(f1 / f0)
        let sweep = (0..<n).map { i -> Float in
            let t = Double(i) / rate
            return Float(0.25 * sin(2 * .pi * f0 * T / k * (exp(t / T * k) - 1)))
        }
        let burst = (0..<n).map { i -> Float in
            let period = Int(rate * 0.1), on = Int(rate * 0.01)
            return i % period < on ? Float(0.5 * sin(2 * .pi * 1000 * Double(i) / rate)) : 0
        }
        let tone: (Double, Double) -> [Float] = { f, a in (0..<n).map { Float(a * sin(2 * .pi * f * Double($0) / rate)) } }
        let anti = tone(997, 0.4)
        return [
            .init(name: "impulse", l: impulse, r: impulse),
            .init(name: "sweep", l: sweep, r: sweep),
            .init(name: "silence", l: [Float](repeating: 0, count: n), r: [Float](repeating: 0, count: n)),
            .init(name: "bursts", l: burst, r: burst),
            .init(name: "noise-seed1", l: noise(count: n, seed: 0x9E3779B97F4A7C15, amp: 0.25), r: noise(count: n, seed: 0xD1B54A32D192ED03, amp: 0.25)),
            .init(name: "stereo", l: tone(440, 0.4), r: tone(660, 0.2)),
            .init(name: "antiphase", l: anti, r: anti.map { -$0 }),
        ]
    }

    static func render(_ sig: Signal, _ state: SceneState, block: Int) throws -> (l: [Float], r: [Float], timing: Timing) {
        let frames = sig.l.count + 4096 // tail covers the limiter's 104-sample delay
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let input = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = input.frameCapacity
        for i in 0..<frames {
            input.floatChannelData![0][i] = i < sig.l.count ? sig.l[i] : 0
            input.floatChannelData![1][i] = i < sig.r.count ? sig.r[i] : 0
        }
        let space = try Space(rate: rate, state: state, preview: input, offline: true)
        defer { space.stop() }
        let out = AVAudioPCMBuffer(pcmFormat: space.engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(block))!
        var l = [Float](), r = [Float](), us = [Double]()
        l.reserveCapacity(frames); r.reserveCapacity(frames)
        while l.count < frames {
            let want = AVAudioFrameCount(min(block, frames - l.count))
            let t0 = DispatchTime.now().uptimeNanoseconds
            let status = try space.engine.renderOffline(want, to: out)
            us.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000)
            guard status == .success else { throw NSError(domain: "OrbitBaseline", code: Int(status.rawValue), userInfo: [NSLocalizedDescriptionKey: "renderOffline status \(status.rawValue)"]) }
            guard out.frameLength == want else { throw NSError(domain: "OrbitBaseline.shortRender", code: Int(out.frameLength)) }
            let c = Int(out.frameLength)
            l += UnsafeBufferPointer(start: out.floatChannelData![0], count: c)
            r += UnsafeBufferPointer(start: out.floatChannelData![1], count: c)
        }
        let sorted = us.sorted(), budget = Double(block) / rate * 1e6
        let t = Timing(blocks: us.count, budgetUs: budget, minUs: sorted.first ?? 0, medianUs: sorted[sorted.count / 2],
                       p99Us: sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.99))], maxUs: sorted.last ?? 0,
                       realtimeFactor: budget / max(sorted[sorted.count / 2], 1e-9))
        return (l, r, t)
    }

    static func bytes(_ l: [Float], _ r: [Float]) -> Data {
        var d = Data(capacity: l.count * 8)
        for i in 0..<l.count { withUnsafeBytes(of: l[i].bitPattern.littleEndian) { d.append(contentsOf: $0) }; withUnsafeBytes(of: r[i].bitPattern.littleEndian) { d.append(contentsOf: $0) } }
        return d
    }
    static func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
    static func energy(_ x: [Float]) -> Double { x.reduce(0) { $0 + Double($1) * Double($1) } }

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        func option(_ name: String) -> String? { if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }; return nil }
        let outDir = URL(fileURLWithPath: option("--out") ?? "build/baseline/run", isDirectory: true)
        let block = Int(option("--block") ?? "512") ?? 0
        let buildID = ProcessInfo.processInfo.environment["ORBIT_BUILD_ID"] ?? "unknown"
        guard (1...1024).contains(block) else { print("FAIL: --block must be 1...1024 (Space offline maximumFrameCount)"); exit(2) }
        var failures = [String]()
        func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); if !ok { failures.append(what) } }

        do {
            try FileManager.default.createDirectory(at: outDir.appendingPathComponent("raw"), withIntermediateDirectories: true)

            // Isolated defaults: a private suite seeded with synthetic legacy JSON. The user's domain is only read, to prove it is untouched.
            let userDomain = "local.hashem.OrbitAudio"
            func userSnapshot() -> String {
                let d = UserDefaults.standard.persistentDomain(forName: userDomain) ?? [:]
                let blob = (try? JSONSerialization.data(withJSONObject: ["keys": d.keys.sorted(),
                    "saved": (d["saved"] as? Data)?.base64EncodedString() ?? "", "rules": (d["rules"] as? Data)?.base64EncodedString() ?? "",
                    "current": (d["current"] as? Data)?.base64EncodedString() ?? ""], options: [.sortedKeys])) ?? Data()
                return sha(blob)
            }
            let userBefore = userSnapshot()
            let suite = UserDefaults(suiteName: suiteName)!
            defer { suite.removePersistentDomain(forName: suiteName) }
            let legacySaved = """
            {"Legacy Default":{"spatial":false},
             "Legacy EQ":{"spatial":false,"volume":0.6,"eq":{"left":{"mode":"10-Band","tenBand":[0,0,0,3,0,0,-3,0,0,0]}}},
             "Legacy Mono":{"spatial":false,"mono":true},
             "Legacy Wide":{"spatial":true,"angle":80,"room":5,"mix":30,"volume":0.5}}
            """.data(using: .utf8)!
            let legacyRules = #"{"device:legacy-usb":"Legacy EQ","device:legacy-speakers":"Legacy Wide"}"#.data(using: .utf8)!
            let legacyCurrent = #"{"spatial":false}"#.data(using: .utf8)!
            suite.set(legacySaved, forKey: "saved"); suite.set(legacyRules, forKey: "rules"); suite.set(legacyCurrent, forKey: "current")
            func keySnapshot() -> [String: String] {
                ["saved", "rules", "current"].reduce(into: [:]) { $0[$1] = sha(suite.data(forKey: $1) ?? Data()) }
            }
            let seeded = keySnapshot()
            let seededSaved = try JSONDecoder().decode([String: SceneState].self, from: legacySaved)
            let seededRules = try JSONDecoder().decode([String: String].self, from: legacyRules)
            let current = try JSONDecoder().decode(SceneState.self, from: legacyCurrent)

            var wet = SceneState(); wet.spatial = true
            var dryDefault = SceneState(); dryDefault.spatial = false
            let scenes: [Scene] = [
                .init(name: "default-dry", state: dryDefault, dry: true),
                .init(name: "legacy-current-dry", state: current, dry: true),
                .init(name: "legacy-eq10-dry", state: seededSaved["Legacy EQ"]!, dry: true),
                .init(name: "legacy-mono-dry", state: seededSaved["Legacy Mono"]!, dry: true),
                .init(name: "legacy-wide-spatial", state: seededSaved["Legacy Wide"]!, dry: false),
                .init(name: "default-spatial", state: wet, dry: false),
            ]
            check(current == dryDefault, "legacy {spatial:false} scene decodes to current defaults")
            check(seededSaved["Legacy EQ"]!.eq.left.design == .classic, "legacy EQ without design key loads as Classic")
            check(seededRules.values.allSatisfy { seededSaved[$0] != nil }, "every rule target names an existing preset")

            var entries = [Entry](), results = [String: (l: [Float], r: [Float])]()
            let sigs = signals(rate: rate)
            for sig in sigs {
                try bytes(sig.l, sig.r).write(to: outDir.appendingPathComponent("raw/input-\(sig.name).f32"))
                for scene in scenes {
                    let a = try render(sig, scene.state, block: block)
                    let b = try render(sig, scene.state, block: block)
                    let da = bytes(a.l, a.r), db = bytes(b.l, b.r)
                    let file = "raw/\(sig.name)__\(scene.name).f32"
                    try da.write(to: outDir.appendingPathComponent(file))
                    var e = Entry(signal: sig.name, scene: scene.name, dry: scene.dry, file: file, frames: a.l.count,
                                  sha256: sha(da), replaySha256: sha(db), identical: da == db,
                                  peak: max(a.l.map { abs($0) }.max() ?? 0, a.r.map { abs($0) }.max() ?? 0), timing: a.timing)
                    e.finite = (a.l + a.r).allSatisfy { $0.isFinite }
                    entries.append(e); results["\(sig.name)|\(scene.name)"] = (a.l, a.r)
                    print("rendered \(sig.name) / \(scene.name): peak \(e.peak) identical=\(e.identical) median block \(Int(e.timing.medianUs)) µs of \(Int(e.timing.budgetUs)) µs")
                }
            }

            check(entries.allSatisfy { $0.finite }, "all renders finite")
            check(entries.filter { $0.dry }.allSatisfy { $0.identical }, "dry renders: two replays are bit-identical (\(entries.filter { $0.dry }.count) renders)")
            let wetEntries = entries.filter { !$0.dry }
            print("INFO: spatial (HRTF/reverb) renders bit-identical across replays: \(wetEntries.filter { $0.identical }.count)/\(wetEntries.count) (informational, not asserted)")
            check(entries.filter { $0.signal == "silence" && $0.dry }.allSatisfy { $0.peak == 0 }, "silence renders exactly zero in dry scenes")
            check(entries.filter { $0.signal == "impulse" }.allSatisfy { $0.peak > 1e-3 }, "impulse produces output in every scene")
            check(entries.filter { $0.signal == "sweep" }.allSatisfy { $0.peak > 1e-2 }, "sweep produces output in every scene")
            check(entries.filter { $0.dry && $0.scene != "legacy-mono-dry" }.allSatisfy { $0.signal == "silence" || $0.peak > 0 }, "no dry non-silent signal renders silent")
            let a = results["stereo|default-dry"]!
            check(zip(a.l, a.r).contains { abs($0 - $1) > 1e-3 }, "stereo render keeps L and R distinct")
            check(results["antiphase|legacy-mono-dry"]!.l.allSatisfy { $0 == 0 } && results["antiphase|legacy-mono-dry"]!.r.allSatisfy { $0 == 0 }, "anti-phase input cancels exactly under the mono option")
            let ap = results["antiphase|default-dry"]!
            check(energy(ap.l) > 1 && energy(ap.r) > 1, "anti-phase renders audible in stereo (L \(energy(ap.l)), R \(energy(ap.r)))")
            let ref = results["noise-seed1|default-dry"]!, legacy = results["noise-seed1|legacy-current-dry"]!
            let sameScene = ref.l == legacy.l && ref.r == legacy.r
            check(sameScene, "legacy-decoded scene renders identically to current defaults")

            // Keys and bytes in the isolated suite are unchanged; the user's own domain is untouched.
            let after = keySnapshot()
            check(after == seeded, "preset/rule/current bytes unchanged in isolated suite")
            let keysSaved = try JSONDecoder().decode([String: SceneState].self, from: suite.data(forKey: "saved") ?? Data()).keys.sorted()
            let keysRules = try JSONDecoder().decode([String: String].self, from: suite.data(forKey: "rules") ?? Data()).keys.sorted()
            check(keysSaved == seededSaved.keys.sorted() && keysRules == seededRules.keys.sorted(), "preset names \(keysSaved) and rule keys \(keysRules) unchanged")
            let extra = suite.persistentDomain(forName: suiteName)?.keys.filter { !["saved", "rules", "current"].contains($0) } ?? []
            check(extra.isEmpty, "no extra keys written to isolated suite \(extra)")
            check(userSnapshot() == userBefore, "user domain \(userDomain) unchanged (saved/rules/current/key set hashed before and after)")
            let exe = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[0]))).map(sha) ?? "unavailable"

            struct Manifest: Codable {
                var task = "T01", buildID = "", executableSha256 = "", os = "", device = "", sampleRate = 0.0, blockSize = 0
                var engineMaxFrames = 1024, format = "raw little-endian Float32, interleaved L,R; tail of 4096 zero frames after the signal"
                var timingNote = "", defaultsSuite = "", seededKeys: [String: String] = [:], failures: [String] = [], entries: [Entry] = []
                var inputs: [String: String] = [:]
            }
            var m = Manifest(buildID: buildID, executableSha256: exe, os: ProcessInfo.processInfo.operatingSystemVersionString,
                             device: "offline: AVAudioEngine manual rendering (.offline); no audio hardware, no taps, no live capture",
                             sampleRate: rate, blockSize: block, timingNote: "Per-block wall time of AVAudioEngine.renderOffline (includes the source-node pull callbacks, EQ, dynamics, HRTF/reverb, limiter); offline wall time, not Core Audio IO-thread deadlines",
                             defaultsSuite: suiteName, seededKeys: seeded, failures: failures, entries: entries)
            for s in sigs { m.inputs[s.name] = sha(bytes(s.l, s.r)) }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(m).write(to: outDir.appendingPathComponent("manifest.json"))
            print("manifest: \(outDir.appendingPathComponent("manifest.json").path)")
        } catch {
            print("FAIL: \(error)"); exit(1)
        }
        print(failures.isEmpty ? "T01 BASELINE PASS" : "T01 BASELINE FAIL (\(failures.count))")
        exit(failures.isEmpty ? 0 : 1)
    }
}
#endif