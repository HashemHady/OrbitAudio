import SwiftUI

struct ResponseInspector: View {
    let state: EQState
    let rate: Double
    @Environment(\.dismiss) private var dismiss
    @State private var path = 0
    @State private var render: ResponseImpulse.Result?
    @State private var metrics: PhaseMetrics.Result?
    @State private var failed = false
    @State private var span = 20
    @State private var page = 0
    @State private var curve: [ResponseSpectrum.Point] = []
    @State private var target: [Double]?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("EQ response").font(.headline)
                Spacer()
                Text(String(format: "%.1f kHz", rate / 1000)).foregroundStyle(.secondary)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("Input → output", selection: $path) {
                ForEach(0..<4, id: \.self) { i in Text(["L → L", "L → R", "R → L", "R → R"][i]).tag(i) }
            }.pickerStyle(.segmented)
            Picker("Plot", selection: $page) {
                Text("Impulse").tag(0); Text("Magnitude").tag(1); Text("Phase").tag(2); Text("Group delay").tag(3)
            }.pickerStyle(.segmented)
            if let capture = render {
                if let m = metrics {
                    Text(String(format: "Latency %.2f ms   ·   Energy before peak %.1f dB   ·   After %.1f dB", m.latencyMS, m.preEnergyDB, m.postEnergyDB)).monospacedDigit()
                    if page == 0 {
                    waveform(capture)
                    Picker("Time around delay", selection: $span) {
                        ForEach([5,20,100,500], id: \.self) { Text("±\($0) ms").tag($0) }
                    }.pickerStyle(.segmented)
                    } else { frequencyPlot }
                } else { Text("No signal on this path.").frame(maxHeight: .infinity) }
                Text(capture.dynamicSnapshot ? "Dynamic snapshot at nominal gain · 0 ms marks algorithmic delay" : "Offline EQ only · 0 ms marks algorithmic delay").font(.caption).foregroundStyle(.secondary)
            } else if failed { Text("This routing or sample rate cannot be rendered.") }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.padding(22).frame(width: 640, height: 410)
        .task(id: path) {
            render = nil; metrics = nil; failed = false
            let job = Task.detached(priority: .userInitiated) { [state, rate, path] in
                let result = ResponseImpulse.render(state: state, rate: rate, input: path/2, output: path%2)
                let bins = result.map { ResponseSpectrum.analyze(impulse: $0.samples, rate: rate, latencyFrames: $0.latencyFrames) } ?? []
                var points: [ResponseSpectrum.Point] = []
                var previous = -1
                for (i, point) in bins.enumerated() where point.hz >= 10 {
                    let bucket = Int(log2(point.hz / 10) * 160)
                    if bucket != previous || i == bins.count - 1 { points.append(point); previous = bucket }
                }
                let desired = ResponseTarget.magnitudeDB(state: state, rate: rate, input: path/2, output: path%2, frequencies: points.map(\.hz))
                return (result, result.flatMap { PhaseMetrics.measure(impulse: $0.samples, rate: rate, latencyFrames: $0.latencyFrames) }, points, desired)
            }
            let pair = await job.value
            guard !Task.isCancelled else { return }
            curve = pair.2; target = pair.3; metrics = pair.1; render = pair.0; failed = pair.0 == nil
        }
    }

    private var frequencyPlot: some View {
        let values: [Double?] = curve.map { page == 1 ? $0.db : (page == 2 ? $0.phaseRadians : $0.groupDelayMS) }
        let extent = max(1, values.compactMap { $0 }.map { abs($0) }.max() ?? 0)
        let top = page == 1 ? 36.0 : extent, bottom = page == 1 ? -96.0 : -extent
        let unit = page == 1 ? "dB" : (page == 2 ? "rad" : "ms")
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(String(format: "%.2f to %.2f %@", bottom, top, unit))
                Spacer(); Text("Rendered").foregroundStyle(Color.accentColor)
                if page == 1 { Text(target == nil ? "Target unavailable for this route" : "Target · dashed").foregroundStyle(Color(white:0.8)) }
                else { Text("Algorithmic delay removed · gaps at nulls") }
            }.font(.caption)
            Canvas { ctx, size in
                func x(_ f: Double) -> CGFloat { size.width * log(f/10) / log(rate/20) }
                func y(_ v: Double) -> CGFloat { size.height * (top-v)/(top-bottom) }
                var grid = Path(); grid.move(to: CGPoint(x:0,y:y(0))); grid.addLine(to: CGPoint(x:size.width,y:y(0)))
                for f in [100.0, 1000, 10000] where f < rate/2 {
                    grid.move(to: CGPoint(x:x(f),y:0)); grid.addLine(to: CGPoint(x:x(f),y:size.height))
                    ctx.draw(Text(f == 100 ? "100" : (f == 1000 ? "1k" : "10k")).font(.caption2), at: CGPoint(x:x(f),y:size.height-10))
                }
                ctx.stroke(grid, with: .color(.secondary.opacity(0.35)))
                func trace(_ samples: [Double?]) -> Path {
                    var line = Path(), connect = false
                    for (i,value) in samples.enumerated() {
                        guard let v = value, v.isFinite else { connect = false; continue }
                        let p = CGPoint(x:x(curve[i].hz),y:y(v))
                        if connect { line.addLine(to:p) } else { line.move(to:p) }; connect = true
                    }
                    return line
                }
                ctx.stroke(trace(values), with:.color(.accentColor), lineWidth:1.6)
                if page == 1, let target, target.count == curve.count {
                    ctx.stroke(trace(target.map { Optional($0) }), with:.color(Color(white:0.8)), style:StrokeStyle(lineWidth:1.2,dash:[4,4]))
                }
            }.clipped().background(Color.secondary.opacity(0.07))
            Text(String(format: "10 Hz – %.1f kHz · logarithmic", rate / 2000)).font(.caption)
        }
    }

    private func waveform(_ data: ResponseImpulse.Result) -> some View {
        let n = Int(rate * Double(span) / 1000), start = max(0, data.latencyFrames-n)
        let end = min(data.samples.count, data.latencyFrames+n+1)
        let values = ImpulseEnvelope.reduce(samples: Array(data.samples[start..<end]), rate: rate, origin: data.latencyFrames-start, columns: 1152)
        let peak = max(1e-12, Double(values.reduce(Float.zero) { max($0, abs($1.low), abs($1.high)) }))
        return Canvas { ctx, size in
            let mid = size.height / 2
            func x(_ ms: Double) -> CGFloat { size.width * (0.5 + ms / (2 * Double(span))) }
            var axes = Path(); axes.move(to: CGPoint(x: 0,y: mid)); axes.addLine(to: CGPoint(x: size.width,y: mid))
            axes.move(to: CGPoint(x: x(0),y: 0)); axes.addLine(to: CGPoint(x: x(0),y: size.height))
            ctx.stroke(axes, with: .color(.secondary.opacity(0.5)))
            var line = Path()
            for (i, v) in values.enumerated() {
                let px = x((v.startMS + v.endMS)/2)
                let a = CGPoint(x: px, y: mid - 0.94 * mid * Double(v.high) / peak)
                if i == 0 { line.move(to: a) } else { line.addLine(to: a) }
                line.addLine(to: CGPoint(x: px, y: mid - 0.94 * mid * Double(v.low) / peak))
            }
            ctx.stroke(line, with: .color(.accentColor), lineWidth: 1.2)
        }.background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8)).accessibilityLabel("Peak-normalized impulse, milliseconds relative to processing delay")
    }
}
