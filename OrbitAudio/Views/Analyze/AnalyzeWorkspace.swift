import SwiftUI

/// T09 analyzer preferences. View-only (never part of SceneState, so changing them cannot affect the render or saved scenes);
/// stored in `defaults` and re-applied to each new engine's analyzer.
enum AnalyzePrefs {
    static func settings() -> Analyzer.Settings {
        var s = Analyzer.Settings()
        let d = defaults
        if d.object(forKey: "analyzeFFT") != nil { s.fftSize = d.integer(forKey: "analyzeFFT") }
        if d.object(forKey: "analyzeSpeed") != nil { s.updatesPerSecond = d.double(forKey: "analyzeSpeed") }
        if d.object(forKey: "analyzeSmoothing") != nil { s.smoothing = d.double(forKey: "analyzeSmoothing") }
        if d.object(forKey: "analyzePeakHold") != nil { s.peakHold = d.double(forKey: "analyzePeakHold") }
        if d.object(forKey: "analyzePeakFall") != nil { s.peakFall = d.double(forKey: "analyzePeakFall") }
        s.freeze = false   // a new engine never starts frozen
        return s
    }
    static func apply(to analyzer: Analyzer) { analyzer.settings = settings() }
}

/// T09: live pre-EQ vs post-dynamics spectrum with peak hold, freeze and resolution/speed/smoothing controls.
struct AnalyzeWorkspace: View {
    @ObservedObject var m: Studio
    @AppStorage("analyzeFFT", store: defaults) private var fft = 4096
    @AppStorage("analyzeSpeed", store: defaults) private var speed = 30.0
    @AppStorage("analyzeSmoothing", store: defaults) private var smoothing = 0.15
    @AppStorage("analyzePeakHold", store: defaults) private var peakHold = 1.5
    @AppStorage("analyzePeakFall", store: defaults) private var peakFall = 20.0
    @AppStorage("analyzeShowDifference", store: defaults) private var showDifference = true
    @State private var freeze = false
    @GestureState private var monoHeld = false
    @State private var inspect = false

    private var current: Analyzer.Settings {
        var s = Analyzer.Settings()
        s.fftSize = fft; s.updatesPerSecond = speed; s.smoothing = smoothing; s.peakHold = peakHold; s.peakFall = peakFall; s.freeze = freeze
        return s
    }
    private func push() { m.space?.analyzer.settings = current }

    var body: some View {
        HStack(spacing:0) {
        VStack(alignment: .leading, spacing: 12) {
            Text("Spectrum").font(.system(size:15,weight:.semibold))
            if m.space == nil {
                Text("Start Preview or Process System Audio to see the input and output spectrum.").foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: .now, by: 1.0 / 30)) { _ in
                let snap = m.space?.analyzer.snapshot()
                HStack {
                    SpectrumPlot(snapshot:snap, showDifference:showDifference)
                    VStack(spacing:8) {
                        ImageScope(image:snap?.image)
                        Text("Hold for mono").padding(8).background(.quaternary,in:Capsule())
                            .gesture(DragGesture(minimumDistance:0).updating($monoHeld) { _,held,_ in held = true })
                            .onChange(of:monoHeld) { _,on in m.space?.feed.auditionMono.store(on,ordering:.relaxed) }
                            .onDisappear { m.releaseAudition() }
                            .disabled(m.space == nil)
                    }.frame(width:165)
                }
            }
            .frame(minHeight: 260).accessibilityLabel("Input and output spectrum")
            HStack(spacing: 14) {
                legend(.secondary, "Input (pre-EQ)"); legend(Color.accentColor, "Output (post-dynamics)"); if showDifference { legend(Color(white:0.8), "Difference", dashed:true) }
            }.font(.caption)
            }.padding(16)
            Divider()
            VStack {
            Form {
                Picker("Resolution", selection: $fft) {
                    ForEach([1024, 2048, 4096, 8192, 16384], id: \.self) { Text("\($0) points").tag($0) }
                }
                LabeledContent("Speed") { Slider(value: $speed, in: 5...60, step: 5) { Text("Speed") }.labelsHidden().frame(maxWidth: 115); Text("\(Int(speed))/s").monospacedDigit() }
                LabeledContent("Smoothing") { Slider(value: $smoothing, in: 0...2) { Text("Smoothing") }.labelsHidden().frame(maxWidth: 115); Text(String(format: "%.2f s", smoothing)).monospacedDigit() }
                LabeledContent("Peak hold") { Slider(value: $peakHold, in: 0...10) { Text("Peak hold") }.labelsHidden().frame(maxWidth: 115); Text(peakHold == 0 ? "off" : String(format: "%.1f s", peakHold)).monospacedDigit() }
                LabeledContent("Peak fall") { Slider(value: $peakFall, in: 5...100, step: 5) { Text("Peak fall") }.labelsHidden().frame(maxWidth: 115); Text("\(Int(peakFall)) dB/s").monospacedDigit() }
                Toggle("Show difference", isOn: $showDifference)
                Toggle("Freeze", isOn: $freeze).keyboardShortcut("f", modifiers: [.command, .shift])
                HStack {
                    Button("Reset peaks") { m.space?.analyzer.resetPeaks() }
                    Button("Inspect EQ…") { inspect = true }
                        .sheet(isPresented: $inspect) {
                            ResponseInspector(state: m.state.eq, rate: m.space?.stereo.sampleRate ?? (m.taps.rate > 0 ? m.taps.rate : 48_000)).grayscale(1)
                        }
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
            Text("Freeze holds the display only; audio keeps running. Latency compensation: the input trace is aligned to the processed output.")
                .font(.caption).foregroundStyle(.secondary)
            }.padding(12).frame(width:340).background(ConsoleColor.side)
        }
        .onAppear { m.space?.analyzer.lease("analyze", true); push() }
        .onDisappear { m.space?.analyzer.lease("analyze", false); freeze = false; if var s = m.space?.analyzer.settings { s.freeze = false; m.space?.analyzer.settings = s } }
        .onChange(of: fft) { _, _ in push() }
        .onChange(of: speed) { _, _ in push() }
        .onChange(of: smoothing) { _, _ in push() }
        .onChange(of: peakHold) { _, _ in push() }
        .onChange(of: peakFall) { _, _ in push() }
        .onChange(of: freeze) { _, _ in push() }
        .onChange(of: m.space.map { ObjectIdentifier($0) }) { _, _ in m.space?.analyzer.lease("analyze", true); push() }   // new engine: carry the settings over
    }
    private func legend(_ c: Color, _ t: String, dashed:Bool = false) -> some View {
        HStack(spacing:5) {
            Path { p in p.move(to:CGPoint(x:0,y:4)); p.addLine(to:CGPoint(x:20,y:4)) }
                .stroke(c,style:StrokeStyle(lineWidth:2,dash:dashed ? [4,3] : [])).frame(width:20,height:8)
            Text(t)
        }
    }
}

struct SpectrumPlot: View {
    let snapshot: Analyzer.Snapshot?
    var showDifference = true
    private static let top: Float = 0, bottom: Float = -100

    var body: some View {
        Canvas { ctx, size in
            let grid = GraphicsContext.Shading.color(.secondary.opacity(0.25))
            for db in stride(from: Int(Self.bottom), through: 0, by: 20) {
                let y = yPos(Float(db), size)
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                ctx.stroke(p, with: grid, lineWidth: 0.5)
                ctx.draw(Text("\(db)").font(.system(size:11)).foregroundStyle(.secondary), at: CGPoint(x: 14, y: y - 7))
            }
            guard let s = snapshot, s.frequencies.count > 1 else { return }
            let lo = log10(s.frequencies.first!), hi = log10(s.frequencies.last!)
            func x(_ i: Int) -> CGFloat { CGFloat((log10(s.frequencies[i]) - lo) / max(hi - lo, 1e-6)) * size.width }
            for f in [100, 1000, 10000] as [Float] where log10(f) > lo && log10(f) < hi {
                let px = CGFloat((log10(f) - lo) / (hi - lo)) * size.width
                var p = Path(); p.move(to: CGPoint(x: px, y: 0)); p.addLine(to: CGPoint(x: px, y: size.height))
                ctx.stroke(p, with: grid, lineWidth: 0.5)
                ctx.draw(Text(f >= 1000 ? "\(Int(f / 1000)) kHz" : "\(Int(f)) Hz").font(.system(size:11)).foregroundStyle(.secondary), at: CGPoint(x: px + 20, y: size.height - 8))
            }
            func line(_ v: [Float], _ color: Color, _ width: CGFloat, fill: Bool = false, dash:[CGFloat] = [], _ map: (Float) -> CGFloat) {
                guard v.count == s.frequencies.count else { return }
                var p = Path()
                for i in v.indices { let pt = CGPoint(x: x(i), y: map(v[i])); i == 0 ? p.move(to: pt) : p.addLine(to: pt) }
                if fill {
                    var f = p; f.addLine(to: CGPoint(x: size.width, y: size.height)); f.addLine(to: CGPoint(x: 0, y: size.height)); f.closeSubpath()
                    ctx.fill(f, with: .color(color.opacity(0.12)))
                }
                ctx.stroke(p, with: .color(color), style:StrokeStyle(lineWidth:width,dash:dash))
            }
            let level: (Float) -> CGFloat = { yPos($0, size) }
            line(s.prePeak, .secondary.opacity(0.5), 1, level)
            line(s.postPeak, Color.accentColor.opacity(0.5), 1, level)
            line(s.pre, .secondary, 1.5, fill: true, level)
            line(s.post, Color.accentColor, 2, fill: true, level)
            if showDifference {   // ±24 dB around the vertical middle
                line(s.difference, Color(white:0.8), 1.5, dash:[4,3]) { size.height * (0.5 - CGFloat(min(24, max(-24, $0))) / 48) }
            }
            if s.frozen { ctx.draw(Text("Frozen").font(.caption).bold().foregroundStyle(.white), at: CGPoint(x: size.width - 36, y: 12)) }
        }
        .background(.black.opacity(0.15), in: .rect(cornerRadius: 10))
    }
    private func yPos(_ db: Float, _ size: CGSize) -> CGFloat {
        size.height * CGFloat((Self.top - min(Self.top, max(Self.bottom, db))) / (Self.top - Self.bottom))
    }
}
private struct ImageScope: View {
    let image: StereoMeter.Snapshot?
    var body: some View {
        VStack {
            Text("STEREO · PRE-SPACE").font(.system(size:11)).foregroundStyle(.secondary)
            Canvas { ctx, size in
                let center = CGPoint(x:size.width/2,y:size.height/2)
                let radius = min(center.x,center.y)-2
                ctx.translateBy(x:center.x,y:center.y)
                var axes = Path(ellipseIn:CGRect(x:-radius,y:-radius,width:2*radius,height:2*radius))
                axes.move(to:CGPoint(x:0,y:-radius)); axes.addLine(to:CGPoint(x:0,y:radius))
                axes.move(to:CGPoint(x:-radius,y:0)); axes.addLine(to:CGPoint(x:radius,y:0))
                ctx.stroke(axes,with:.color(.secondary.opacity(0.45)))
                guard let image, !image.silent else { return }
                var dots = Path()
                for p in image.points { dots.addEllipse(in:CGRect(x:p.x*radius-1,y: -p.y*radius-1,width:2,height:2)) }
                ctx.fill(dots,with:.color(.white))
            }.aspectRatio(1,contentMode:.fit)
            Text(image == nil ? "No signal yet" : image!.silent ? "Silence" : image!.correlation.map { String(format:"Correlation %+.2f",$0) } ?? "One channel").font(.caption.monospacedDigit())
        }
    }
}
