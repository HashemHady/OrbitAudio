import AppKit
import SwiftUI

struct EQResponsePanel: View {
    let state: EQState
    let rate: Double
    let channel: EQChannel
    let selected: EQBand.ID?
    let group: Set<EQBand.ID>
    let select: (EQBand.ID) -> Void
    let move: (EQBand.ID, Double, Double) -> Void
    let analyzer: Analyzer?
    let opts: EQViewOptions
    let mode: EQEditMode
    let editable: Bool
    let addAt: (Double, Double) -> Void
    let groupSelect: (Set<EQBand.ID>) -> Void
    let freehand: ([(hz: Double, db: Double)]) -> Void
    let scroll: (Double, Bool) -> Bool
    @Binding var fixedSelection:Int?
    let adjustFixed:(Int,Double,Double)->Void
    @State private var dragOrigin: CGPoint?
    @State private var path: [CGPoint] = []
    @State private var hover: CGPoint?
    @State private var monitor = EQScrollMonitor()
    @Namespace private var chartSpace

    private var validRate: Double { EQLimits.rateIsValid(rate) ? rate : 48_000 }
    private var maxHz: Double { max(minHz * 1.5, min(opts.hi, EQLimits.frequency.upperBound, validRate * 0.5)) }
    private var minHz: Double { max(EQLimits.frequency.lowerBound, opts.lo) }
    private var dbRange: ClosedRange<Double> { -opts.dbSpan...opts.dbSpan }
    private func hzAt(_ px: CGFloat, _ rect: CGRect) -> Double { minHz * pow(maxHz / minHz, min(1, max(0, Double((px - rect.minX) / rect.width)))) }
    private func dbAt(_ py: CGFloat, _ rect: CGRect) -> Double { dbRange.upperBound - min(1, max(0, Double((py - rect.minY) / rect.height))) * (dbRange.upperBound - dbRange.lowerBound) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Filter response (dB)").font(.system(size: 12, weight: .semibold))
                Spacer()
                if !state.enabled {
                    legend("Bypassed", color: EQTheme.dim)
                } else if state.midSide {
                    legend("Mid", color: ConsoleColor.mint)
                    legend("Side", color: EQTheme.secondaryTrace, dashed: true)
                } else if state.separated {
                    legend("Left", color: ConsoleColor.mint)
                    legend("Right", color: EQTheme.secondaryTrace, dashed: true)
                } else {
                    legend("Linked", color: ConsoleColor.mint)
                }
                Text("\((validRate / 1_000).formatted(.number.precision(.fractionLength(0...2)))) kHz")
                    .font(.system(size: 11)).foregroundStyle(EQTheme.dim)
            }
            .foregroundStyle(EQTheme.dim)
            .padding(.horizontal, 12)
            .frame(height: 28)
            GeometryReader { proxy in
                let rect = plot(in: proxy.size)
                ZStack(alignment: .topLeading) {
                    if let analyzer, opts.pre || opts.post {
                        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
                            Canvas { canvas, size in drawSpectrum(canvas, size: size, snapshot: analyzer.snapshot()) }
                        }
                        .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Canvas { canvas, size in draw(canvas, size: size) }
                        .accessibilityHidden(true)
                    gestureOverlay(rect)
                    if state[channel].mode == .tenBand && state.enabled {
                        ForEach(0..<10,id:\.self) { i in
                            let f=state[channel].centers[i]
                            if f >= minHz && f <= maxHz { fixedMarker(i,f,rect) }
                        }
                    }
                    if state[channel].mode == .expert && state.enabled {
                        ForEach(state[channel].expert) { band in
                            if band.frequency.isFinite && band.frequency >= minHz && band.frequency <= maxHz { marker(band, rect: rect) }
                        }
                    }
                    if let hover, rect.contains(hover) {
                        let hz = hzAt(hover.x, rect)
                        Text("\(CurveEditor.frequencyLabel(hz))\(opts.notes && !CurveEditor.noteLabel(hz).isEmpty ? " · \(CurveEditor.noteLabel(hz))" : "") · \(String(format: "%+.1f", dbAt(hover.y, rect))) dB")
                            .font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                            .padding(.horizontal, 5).background(.ultraThinMaterial, in: Capsule())
                            .position(x: rect.maxX - 90, y: rect.minY + 10).allowsHitTesting(false)
                    }
                }
                .coordinateSpace(name: chartSpace)
                .onContinuousHover { phase in
                    switch phase { case .active(let p): hover = p; case .ended: hover = nil }
                }
                .onAppear {
                    monitor.install { event in
                        guard hover != nil, scroll(Double(event.scrollingDeltaY), event.modifierFlags.contains(.option)) else { return event }
                        return nil
                    }
                }
                .onDisappear { monitor.remove() }
            }
        }
        .background(Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Equalizer frequency response")
    }

    /// Empty-area gestures: double-click adds a band; drag selects a group (Select) or draws a target curve (Freehand).
    private func gestureOverlay(_ rect: CGRect) -> some View {
        ZStack {
            Color.clear.contentShape(Rectangle())
                .gesture(SpatialTapGesture(count: 2).onEnded { v in
                    guard editable, rect.contains(v.location) else { return }
                    addAt(hzAt(v.location.x, rect), dbAt(v.location.y, rect))
                })
                .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(chartSpace))
                    .onChanged { v in
                        guard editable else { return }
                        if path.isEmpty { path = [v.startLocation] }
                        let p = v.location
                        if mode == .freehand { if path.count < 800, let l = path.last, hypot(p.x - l.x, p.y - l.y) >= 2 { path.append(p) } }
                        else { path = [path[0], p] }
                    }
                    .onEnded { v in
                        defer { path = [] }
                        guard editable, path.count >= 2 else { return }
                        if mode == .freehand {
                            freehand(path.filter { rect.contains($0) }.map { (hzAt($0.x, rect), dbAt($0.y, rect)) })
                        } else {
                            let box = CGRect(x: min(path[0].x, v.location.x), y: min(path[0].y, v.location.y), width: abs(v.location.x - path[0].x), height: abs(v.location.y - path[0].y))
                            let ids = state[channel].expert.filter { b in
                                guard b.frequency >= minHz, b.frequency <= maxHz else { return false }
                                return box.contains(CGPoint(x: x(b.frequency, rect), y: ordinate(b.frequency,rect,state.midSide && b.routing == .side)))
                            }.map(\.id)
                            if !ids.isEmpty { groupSelect(Set(ids)) }
                        }
                    })
            if !path.isEmpty {
                if mode == .freehand {
                    Path { p in p.addLines(path) }.stroke(EQTheme.secondaryTrace, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                } else if path.count == 2 {
                    Rectangle().fill(Color.accentColor.opacity(0.12)).overlay(Rectangle().stroke(Color.accentColor.opacity(0.6)))
                        .frame(width: abs(path[1].x - path[0].x), height: abs(path[1].y - path[0].y))
                        .position(x: (path[0].x + path[1].x) / 2, y: (path[0].y + path[1].y) / 2).allowsHitTesting(false)
                }
            }
        }
    }

    private func drawSpectrum(_ canvas: GraphicsContext, size: CGSize, snapshot s: Analyzer.Snapshot) {
        let rect = plot(in: size)
        var c = canvas
        c.clip(to: Path(rect))
        func line(_ v: [Float]) -> Path? {
            guard v.count == s.frequencies.count, v.count > 1 else { return nil }
            var p = Path(), started = false
            for i in v.indices where v[i].isFinite && Double(s.frequencies[i]) > 0 {
                let t = min(1, max(0, (Double(v[i]) + 100) / 100))
                let pt = CGPoint(x: x(Double(s.frequencies[i]), rect), y: rect.maxY - rect.height * t)
                if started { p.addLine(to: pt) } else { p.move(to: pt); started = true }
            }
            return started ? p : nil
        }
        if opts.post, let p = line(s.post) {
            var fill = p
            fill.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)); fill.addLine(to: CGPoint(x: rect.minX, y: rect.maxY)); fill.closeSubpath()
            c.fill(fill, with: .color(EQTheme.primaryTrace.opacity(0.16)))
            c.stroke(p, with: .color(EQTheme.primaryTrace.opacity(0.55)), lineWidth: 1)
            if let pk = line(s.postPeak) { c.stroke(pk, with: .color(EQTheme.primaryTrace.opacity(0.3)), lineWidth: 0.7) }
        }
        if opts.pre, let p = line(s.pre) { c.stroke(p, with: .color(EQTheme.dim.opacity(0.75)), style: StrokeStyle(lineWidth: 1, dash: [3, 2])) }
    }

    private func drawPiano(_ c: GraphicsContext, rect: CGRect) {
        let black: Set<Int> = [1, 3, 6, 8, 10]
        for m in 21...108 {
            let f = 440 * pow(2, Double(m - 69) / 12)
            let lo = f * pow(2, -1.0 / 24), hi = f * pow(2, 1.0 / 24)
            guard hi > minHz, lo < maxHz else { continue }
            let x0 = max(rect.minX, x(lo, rect)), x1 = min(rect.maxX, x(hi, rect))
            guard x1 - x0 > 0.5 else { continue }
            let isBlack = black.contains(m % 12)
            let key = CGRect(x: x0, y: rect.maxY - (isBlack ? 5 : 8), width: x1 - x0 - 0.5, height: isBlack ? 5 : 8)
            c.fill(Path(key), with: .color(isBlack ? Color.primary.opacity(0.55) : Color.primary.opacity(0.25)))
            if m % 12 == 0, x1 - x0 > 5 { c.draw(Text("C\(m / 12 - 1)").font(.system(size: 7)).foregroundStyle(EQTheme.dim), at: CGPoint(x: x0 + 1, y: rect.maxY - 13), anchor: .leading) }
        }
    }

    private func legend(_ label: String, color: Color, dashed: Bool = false) -> some View {
        HStack(spacing: 5) {
            Path { path in path.move(to: .init(x: 0, y: 1)); path.addLine(to: .init(x: 13, y: 1)) }
                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: dashed ? [3, 3] : []))
                .frame(width: 13, height: 2)
            Text(label).font(.system(size: 11, weight: .semibold))
        }
    }

    private func plot(in size: CGSize) -> CGRect {
        CGRect(x: 40, y: 9, width: max(1, size.width - 56), height: max(1, size.height - 30))
    }

    private func x(_ hz: Double, _ rect: CGRect) -> CGFloat { rect.minX + rect.width * log(hz/minHz) / log(maxHz/minHz) }
    private func y(_ db: Double, _ rect: CGRect) -> CGFloat { rect.minY + rect.height * (1 - (db - dbRange.lowerBound) / (dbRange.upperBound - dbRange.lowerBound)) }

    private func draw(_ canvas: GraphicsContext, size: CGSize) {
        let rect = plot(in: size)
        let font = Font.system(size: 12).monospacedDigit()
        for db in stride(from: -opts.dbSpan, through: opts.dbSpan, by: opts.dbSpan / 3) {
            let yy = y(db, rect)
            let line = Path { p in p.move(to: CGPoint(x: rect.minX, y: yy)); p.addLine(to: CGPoint(x: rect.maxX, y: yy)) }
            canvas.stroke(line, with: .color(Color.primary.opacity(db == 0 ? 0.25 : 0.1)), style: StrokeStyle(lineWidth: 1, dash: db == 0 ? [4, 4] : []))
            let value = db > 0 ? "+\(Int(db.rounded()))" : "\(Int(db.rounded()))"
            canvas.draw(Text(value).font(font).foregroundStyle(EQTheme.dim), at: CGPoint(x: rect.minX - 7, y: yy), anchor: .trailing)
        }
        for hz in [20.0, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 20_000] where hz < maxHz && hz > minHz {
            let xx = x(hz, rect)
            let line = Path { p in p.move(to: CGPoint(x: xx, y: rect.minY)); p.addLine(to: CGPoint(x: xx, y: rect.maxY)) }
            canvas.stroke(line, with: .color(Color.primary.opacity(0.09)), lineWidth: 1)
            canvas.draw(Text(Self.frequencyLabel(hz)).font(font).foregroundStyle(EQTheme.dim), at: CGPoint(x: xx, y: rect.maxY + 10))
        }

        if opts.piano { drawPiano(canvas, rect: rect) }
        var clipped = canvas
        clipped.clip(to: Path(rect.insetBy(dx: 0, dy: -1)))
        let left = curve(state.chains.0, rect: rect)
        let color = state.enabled ? ConsoleColor.mint : EQTheme.dim
        if state.enabled {
            var fill = left
            fill.addLine(to: CGPoint(x: rect.maxX, y: y(0, rect)))
            fill.addLine(to: CGPoint(x: rect.minX, y: y(0, rect)))
            fill.closeSubpath()
            clipped.fill(fill, with: .color(ConsoleColor.mint.opacity(0.10)))
        }
        clipped.stroke(left, with: .color(color), style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        if (state.separated || state.midSide) && state.enabled {
            clipped.stroke(curve(state.chains.1, rect: rect), with: .color(EQTheme.secondaryTrace), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: [4, 4]))
        }
    }

    private func curve(_ settings: EQChannelSettings, rect: CGRect) -> Path {
        let coefficients = state.enabled && state.phase == .minimum ? settings.coefficients(rate: validRate, includeDynamic: true) : []
        let preamp = state.enabled ? EQLimits.clamp(settings.preamp, EQLimits.preamp) : 0
        let grid = (0...512).map { minHz * pow(maxHz / minHz, Double($0) / 512) }
        let anchors = state[channel].effectiveBands.map(\.frequency).filter { $0 >= minHz && $0 <= maxHz }
        let freqs = (grid + anchors).sorted()
        // Linear phase plays the design target exactly; draw that instead of the biquad approximation.
        let target = state.enabled && state.phase != .minimum ? settings.targetDB(freqs, rate: validRate, includeDynamic: true) : nil
        return Path { p in
            for i in freqs.indices {
                let t = log(freqs[i]/minHz)/log(maxHz/minHz)
                let hz = freqs[i]
                let w = 2 * Double.pi * hz / validRate
                let c = cos(w), s = sin(w), c2 = c*c - s*s, s2 = 2*c*s
                let db = target.map { preamp + $0[i] } ?? coefficients.reduce(preamp) { $0 + $1.db(c: c, s: s, c2: c2, s2: s2) }
                let point = CGPoint(x: rect.minX + t * rect.width, y: y(EQLimits.clamp(db, dbRange), rect))
                if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
            }
        }
    }

    private func ordinate(_ hz:Double,_ rect:CGRect,_ side:Bool=false)->CGFloat {
        y(EQLimits.clamp(state.plottedDB(hz,rate:validRate,channel:channel,side:side),dbRange),rect)
    }
    private func dot(_ active:Bool)->some View {
        Circle().fill(.white).frame(width:active ? 13:11,height:active ? 13:11)
            .frame(width:24,height:24).overlay(Circle().stroke(active ? ConsoleColor.mint : Color.clear,lineWidth:1.5)).contentShape(Rectangle())
    }
    private func fixedMarker(_ i:Int,_ f:Double,_ rect:CGRect)->some View {
        let center=CGPoint(x:x(f,rect),y:ordinate(f,rect))
        return dot(fixedSelection == i)
            #if ORBIT_UI_HARNESS
            .background(EQMarkerProbe(index:i))
            #endif
            .onTapGesture { fixedSelection=i }
            .gesture(DragGesture(minimumDistance:2,coordinateSpace:.named(chartSpace)).onChanged { v in
                if dragOrigin == nil {dragOrigin=center;fixedSelection=i}
                guard let start=dragOrigin else{return}
                let hz = v.translation.width == 0 ? f : min(validRate/2-1,hzAt(start.x+v.translation.width,rect))
                adjustFixed(i,hz,dbAt(start.y+v.translation.height,rect))
            }.onEnded {_ in dragOrigin=nil})
            .accessibilityLabel("Band at \(f) hertz").position(center).zIndex(fixedSelection == i ? 1:0)
    }
    private func marker(_ band: EQBand, rect: CGRect) -> some View {
        let active = band.id == selected || group.contains(band.id)
        let center = CGPoint(x:x(band.frequency,rect),y:ordinate(band.frequency,rect,state.midSide && band.routing == .side))
        return Button { select(band.id) } label: {
            dot(active)
                .opacity(band.enabled ? 1 : 0.55)
                .overlay(alignment: .top) {
                    if band.id == selected && opts.notes {
                        Text("\(CurveEditor.frequencyLabel(band.frequency)) \(CurveEditor.noteLabel(band.frequency))")
                            .font(.system(size: 11)).foregroundStyle(EQTheme.dim).fixedSize().offset(y: -12).allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Select \(band.kind.label) band at \(Self.frequencyDescription(band.frequency))")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help("Drag to adjust frequency and gain")
        .simultaneousGesture(DragGesture(minimumDistance: 3, coordinateSpace: .named(chartSpace))
            .onChanged { value in
                if dragOrigin == nil { dragOrigin = center; if !group.contains(band.id) { select(band.id) } }
                guard let origin = dragOrigin else { return }
                let px = min(1, max(0, (origin.x + value.translation.width - rect.minX) / rect.width))
                let py = min(1, max(0, (origin.y + value.translation.height - rect.minY) / rect.height))
                let hz = min(maxHz, validRate * 0.5 - 1, minHz * pow(maxHz / minHz, px))
                move(band.id, hz, dbRange.upperBound - py * (dbRange.upperBound - dbRange.lowerBound))
            }
            .onEnded { _ in dragOrigin = nil })
        .position(center)
        .zIndex(active ? 1 : 0)
    }

    static func frequencyLabel(_ hz: Double) -> String {
        guard hz.isFinite else { return "—" }
        if hz >= 1_000 { return (hz / 1_000).formatted(.number.precision(.fractionLength(0...2))) + "k" }
        return hz.formatted(.number.precision(.fractionLength(0...2)))
    }

    static func frequencyDescription(_ hz: Double) -> String {
        let compact = frequencyLabel(hz)
        return hz.isFinite && hz >= 1_000 ? "\(compact.dropLast()) kHz" : "\(compact) Hz"
    }
}
