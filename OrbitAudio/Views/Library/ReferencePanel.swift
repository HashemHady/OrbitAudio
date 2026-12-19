import SwiftUI
import AVFoundation

struct ReferencePanel:View {
    @ObservedObject var m:Studio
    @State private var pair:[AVAudioPCMBuffer] = []
    @State private var trial = BlindTrial()
    @State private var engine = AVAudioEngine()
    @State private var issue = ""
    @State private var busy = false
    @State private var score = 0
    @State private var attempts = 0
    private func choose() {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scene = m.state
        engine.stop(); pair = []; busy = true; issue = ""; score = 0; attempts = 0
        Task {
            defer { busy = false }
            do {
                pair = try await Task.detached { try Compare.pair(Compare.read(url),scene:scene) }.value
                trial = BlindTrial()
            } catch { issue = error.localizedDescription }
        }
    }
    private func play(_ choice:Int) {
        guard m.mode == .idle, pair.count == 2 else { return }
        engine.stop(); engine = AVAudioEngine()
        let p = AVAudioPlayerNode(), buffer = pair[trial.index(choice)]
        engine.attach(p); engine.connect(p,to:engine.mainMixerNode,format:buffer.format)
        p.scheduleBuffer(buffer)
        do { try engine.start(); p.play() } catch { issue = error.localizedDescription }
    }
    private func answer(_ b:Bool) {
        guard trial.result == nil else { return }; trial.guess(b); attempts += 1; if trial.result == true { score += 1 }
    }
    var body:some View {
        Section("Blind comparison · loudness matched") {
            Text("Stop processing first. A is the original, B is the current scene. The first 10 seconds are rendered once and attenuated to match.").font(.caption)
            HStack {
                Button(busy ? "Rendering…" : "Load reference…",action:choose).disabled(busy || m.mode != .idle)
                if pair.count == 2 {
                    ForEach(0..<3,id:\.self) { i in Button(["A","B","X"][i]) { play(i) }.disabled(m.mode != .idle) }
                    Button("Stop") { engine.stop() }
                }
            }
            if pair.count == 2 {
                HStack {
                    if let result = trial.result {
                        Text(result ? "Correct" : "Incorrect"); Text(trial.index(2)==1 ? "X was B" : "X was A")
                        Button("New trial") { trial = BlindTrial() }
                    } else { Button("X is A") { answer(false) }; Button("X is B") { answer(true) } }
                    Text("Score: \(score)/\(attempts)")
                }
            }
            if !issue.isEmpty { Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.white) }
        }.onDisappear { engine.stop() }.onChange(of:m.mode) { _,_ in engine.stop() }
    }
}
