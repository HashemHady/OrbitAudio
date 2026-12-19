import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Equalizer panel

// Plot and drag read the same scaled chain, including the channel preamp.
extension EQState {
    func plottedDB(_ hz:Double,rate:Double,channel:EQChannel,side:Bool=false)->Double {
        guard enabled else { return 0 }
        let chain = channel == .right || side ? chains.1 : chains.0
        let offset = EQLimits.clamp(chain.preamp,EQLimits.preamp)
        if phase != .minimum { return offset + chain.targetDB([hz],rate:rate,includeDynamic:true)[0] }
        return chain.coefficients(rate:rate,includeDynamic:true).reduce(offset){ $0 + $1.db(hz:hz,rate:rate) }
    }
    func dragging(_ index:Int,channel:EQChannel,hz:Double,db:Double,rate:Double) -> EQChannelSettings {
        var copy=self, settings=self[channel]
        let graphic=settings.mode == .tenBand
        var gain:Double
        var side=false
        if graphic {
            var centers=settings.centers
            centers[index]=hz
            settings.customCenters=centers
            gain=settings.fixedGain(index,mode:.tenBand)
        } else {
            settings.expert[index].frequency=hz
            let band=settings.expert[index]
            guard band.enabled && band.kind.usesGain else {return settings}
            gain=band.gain
            side=midSide && band.routing == .side
            if band.kind == .tilt { return settings }
        }
        guard intensity > 0 else {return settings}
        let range=graphic ? -15.0...15.0 : EQLimits.gain
        for _ in 0..<5 {
            copy[channel]=settings
            let error=db-copy.plottedDB(hz,rate:rate,channel:channel,side:side)
            if abs(error)<0.04 || !error.isFinite { break }
            gain=EQLimits.clamp(((gain+error*100/intensity)*10).rounded()/10,range)
            if graphic {settings.setFixedGain(gain,at:index,mode:.tenBand)} else {settings.expert[index].gain=gain}
        }
        return settings
    }
}

/// Continuous vertical fader. Uses a drag gesture on the whole lane so trackpad movement is not quantized by the control.
struct VerticalFader: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var tint: Color = .accentColor
    var reset: Double = 0
    var selectedCap = false
    @State private var live: Double?
    @State private var lastCommit = Date.distantPast
    var body: some View {
        GeometryReader { proxy in
            let shown = live ?? value
            let h = max(1, proxy.size.height - 22), span = range.upperBound - range.lowerBound
            let frac = min(1, max(0, (shown - range.lowerBound) / span)), zero = (0 - range.lowerBound) / span
            let thumbY = 11 + h * (1 - frac), zeroY = 11 + h * (1 - zero)
            ZStack(alignment: .top) {
                Canvas { ctx, size in
                    let mid = size.width / 2
                    let divisions = range.upperBound == 15 ? 6 : 8
                    for i in 0...divisions {
                        let yy = 11 + h * CGFloat(i) / CGFloat(divisions)
                        let major = i == divisions/2
                        let half:CGFloat = major ? 16 : (i % 2 == 0 ? 11 : 8)
                        for sign:CGFloat in [-1,1] {
                            var tick = Path()
                            tick.move(to: CGPoint(x:mid + sign*5,y:yy))
                            tick.addLine(to: CGPoint(x:mid + sign*half,y:yy))
                            ctx.stroke(tick,with:.color(.white.opacity(major ? 0.56 : 0.23)),lineWidth:1)
                        }
                    }
                }.allowsHitTesting(false)
                Capsule().fill(Color(white:0.055)).frame(width:5).overlay(Capsule().stroke(.white.opacity(0.12))).padding(.vertical,11)
                Capsule().fill(selectedCap ? ConsoleColor.mint : tint.opacity(0.58))
                    .frame(width:3,height:abs(thumbY-zeroY)).offset(y:min(thumbY,zeroY))
                RoundedRectangle(cornerRadius:4).fill(Color(white:live == nil ? 0.275 : 0.36)).frame(width:34,height:17)
                    .overlay(RoundedRectangle(cornerRadius:4).stroke(.white.opacity(selectedCap ? 0.38 : 0.16)))
                    .overlay(Rectangle().fill(selectedCap ? ConsoleColor.mint : tint).frame(width:28,height:selectedCap ? 2 : 1))
                    .shadow(color:.black.opacity(0.32),radius:1.5,y:2).offset(y:thumbY-8.5)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let f = 1 - min(1, max(0, (g.location.y - 11) / h))
                let raw = range.lowerBound + f * span
                let v = abs(raw) < 0.25 ? 0 : (raw * 10).rounded() / 10
                live = v
                if Date().timeIntervalSince(lastCommit) > 1.0 / 30 { value = v; lastCommit = Date() }
            }.onEnded { _ in
                if let live { value = live }
                live = nil
            })
            .onTapGesture(count: 2) { self.value = reset }
        }
        .accessibilityElement()
        .accessibilityValue(Text("\(((live ?? value) * 10).rounded() / 10) \(reset == 100 ? "percent" : "decibels")"))
        .accessibilityAdjustableAction { d in value = min(range.upperBound, max(range.lowerBound, value + (d == .increment ? 0.5 : -0.5))) }
    }
}

struct EqualizerView: View {
    @AppStorage("bandwidthDisplay") private var octaves = false
    @Binding var state: EQState
    var compact = false
    @State private var showInspector = false
    var sampleRate: Double = 48_000
    var session: EQSession? = nil
    /// Live gain change (dB) of a dynamic band, when processing is running.
    var dynamicReadout: ((EQBand.ID, EQChannel) -> Double?)? = nil
    /// The owner's current EQ. A binding read straight after a write inside a control action can still return the old
    /// value, which made accepted slot/undo/restore writes look rejected; the owner is the source of truth when given.
    var live: (() -> EQState)? = nil
    /// Pre/post spectrum source (T09). nil hides the overlay and peak grab.
    var analyzer: Analyzer? = nil
    /// Momentary listening (T11). nil disables the Hold buttons.
    var audition: Audition? = nil
    var monitorDetector: ((UUID?,Int)->Void)? = nil
    @GestureState private var listenHeld = false
    @State private var channel: EQChannel = .left
    @State private var selectedID: EQBand.ID?
    @State private var showImport = false
    @State private var showFiles = false
    @State private var paste = ""
    @State private var importError: String?
    @State private var fileError: String?
    @State private var groupWarning: String?
    @State private var group: Set<EQBand.ID> = []
    @State private var view = EQViewOptions()
    @State private var editMode = EQEditMode.adjust
    @State private var clipboard: [EQBand] = []
    @State private var pendingFit: (fit: CurveEditor.Fit, count: Int)?
    @State private var showView = false
    @State private var showEdit = false
    @State private var selectedFader:Int?
    @State private var showIntensity = false
    @State private var heldMode: Audition.Mode = .off

    private var target: EQChannel { state.separated ? channel : .left }
    private var settings: Binding<EQChannelSettings> {
        let destination = target
        return Binding(get: { state[destination] }, set: { state[destination] = $0 })
    }
    private var activeBand: EQBand? {
        let bands = settings.wrappedValue.expert
        return bands.first(where: { $0.id == selectedID }) ?? bands.first
    }
    private var accent: Color { target == .left ? EQTheme.primaryTrace : EQTheme.secondaryTrace }

    var body: some View {
        VStack(spacing: 8) {
            header.tint(.gray)
            if pendingFit != nil { fitActions }
            Divider()
            HStack(spacing:0) {
                VStack(spacing:10) {
            EQResponsePanel(state: state, rate: sampleRate, channel: target,
                            selected: activeBand?.id, group: groupIDs, select: selectBand, move: moveBand,
                            analyzer: analyzer, opts: view, mode: editMode, editable: editable,
                            addAt: addAt, groupSelect: { group = $0; if let f = $0.first { selectedID = f } },
                            freehand: freehand, scroll: scrollQ, fixedSelection:$selectedFader,
                            adjustFixed:{ i,hz,db in settings.wrappedValue=state.dragging(i,channel:target,hz:hz,db:db,rate:sampleRate) })
                .frame(minHeight: 190, maxHeight: .infinity)
                    switch settings.wrappedValue.mode {
                    case .basic: basicControls
                    case .tenBand: graphicControls.frame(minHeight:185,maxHeight:300)
                    case .expert:
                        if settings.wrappedValue.expert.contains(where:{$0.kind.usesGain}) {expertFaders}
                    }
                }.padding(.trailing,14)
                if !compact { Divider(); inspector }
            }.frame(minHeight:compact ? 395 : 435)
            if settings.wrappedValue.mode == .expert {
                Divider()
                ScrollView(.horizontal) {
                    expertControls.grayscale(1).frame(minHeight:activeBand?.dynamics.enabled == true ? 260:190)
                        .containerRelativeFrame(.horizontal) { width,_ in max(884,width) }
                }
            }
        }
        .padding(14)
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .tint(accent)
        .onAppear { syncAnalyzer() }
        .onChange(of: view.pre) { _, _ in syncAnalyzer() }
        .onChange(of: view.post) { _, _ in syncAnalyzer() }
        .onChange(of: analyzer.map { ObjectIdentifier($0) }) { _, _ in syncAnalyzer() }   // new engine, new analyzer
        .onDisappear { analyzer?.lease("eq", false); releaseListening() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in releaseListening() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in releaseListening() }
        .onChange(of: state.enabled) { _, on in if !on { releaseListening() } }
        .sheet(isPresented: $showImport) { importSheet.tint(ConsoleColor.active).grayscale(1) }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.plainText]) { result in
            do {
                let url = try result.get()
                let hasScope = url.startAccessingSecurityScopedResource()
                defer { if hasScope { url.stopAccessingSecurityScopedResource() } }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: 65_537) ?? Data()
                guard data.count <= 65_536 else { throw EQAutoEQ.ImportError.tooLarge }
                guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                try state.importAutoEQ(text, channel: target)
                selectedID = nil
            } catch { fileError = error.localizedDescription }
        }
        .alert("Couldn’t import AutoEQ", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK") { fileError = nil }
        } message: { Text(fileError ?? "") }
    }

    private var inspector:some View {
                VStack(alignment:.leading,spacing:15) {
                    toolbar.tint(.gray).grayscale(1)
                    Divider()
                    precisionStrip.tint(.gray)
                    Divider()
                    auditionStrip
                    Spacer(minLength:0)
                }.padding(16).frame(width:286).background(ConsoleColor.side)
    }

    private var header: some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)) : AnyLayout(HStackLayout(spacing:10))
        return layout {
            if let session {
                EQSessionControls(session: session, state: $state, live: live)
            }
            HStack(spacing:10) {
            if compact {
                Button("Inspector",systemImage:"sidebar.right") { showInspector.toggle() }
                    .popover(isPresented:$showInspector) { ScrollView { inspector }.frame(width:286,height:420) }
            }
            Spacer(minLength:8)
            tools
            Divider().frame(height:18)
            Button("Reset") {
                releaseListening()
                if let session {
                    let accepted = session.reset(current: live?() ?? state) { value in
                        state = value
                        return (live?() ?? state) == value
                    }
                    guard accepted else { return }
                } else { state = EQState() }
                channel = .left
                selectedID = nil
                selectedFader = nil
                group.removeAll()
                groupWarning = nil
                pendingFit = nil
                editMode = .adjust
                view = EQViewOptions()
            }
            .disabled(state == EQState())
            .help("Restore all EQ defaults, including filter types, frequencies, Q and channel settings. Undo EQ changes with ⌘Z.")
            Menu {
                Button("Paste AutoEQ Text…") { paste = ""; importError = nil; showImport = true }
                Button("Open AutoEQ Text File…") { showFiles = true }
                Divider()
                Button("Copy as Equalizer APO Text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state[target].apoText(), forType: .string)
                }
                Button("Export Equalizer APO Text…") { exportAPO() }
            } label: { Label("Import / Export", systemImage: "arrow.up.arrow.down.square").labelStyle(.iconOnly) }
            .fixedSize()
            .help("Import an AutoEQ parametric profile into the selected channel, or export this channel as Equalizer APO text")
            }
        }.frame(minHeight:30).controlSize(.small)
    }

    private func exportAPO() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Orbit EQ\(state.separated ? " " + target.rawValue : "") ParametricEQ.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try state[target].apoText().write(to: url, atomically: true, encoding: .utf8) }
        catch { fileError = error.localizedDescription }
    }

    private var analysis: EQAnalysis { state.analysis(rate: sampleRate) }

    /// Design law, headroom and level matching: the "precision" controls.
    private var precisionStrip: some View {
        let a = analysis
        return VStack(alignment:.leading,spacing:12) {
            Text("Filter").font(.headline)
            Picker("Filter design", selection: settings.design) {
                ForEach(EQDesign.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .frame(width: 196)
            .help("Filter design. Analog-matched: accurate up to Nyquist. Classic: Equalizer APO bilinear biquads. AutoEq reference: reproduces AutoEq's 44.1 kHz fit at any device rate.")
            Toggle("Auto headroom", isOn: $state.autoHeadroom)
                .toggleStyle(.checkbox).fixedSize().disabled(state.levelMatch)
                .help("Lower the output so the highest boost never exceeds 0 dBFS")
            Toggle("Level match", isOn: $state.levelMatch)
                .toggleStyle(.checkbox).fixedSize()
                .help("Remove the EQ's average loudness (pink-weighted, 20 Hz–20 kHz) so A/B and bypass compare fairly. With dynamic boost bands the worst-case boost is reserved as well, so the match reads quieter than the average alone suggests.")
            Divider()
            VStack(alignment:.leading,spacing:8) {
                readout("PEAK", a.peak, warn: a.peak > 0.05 && a.offset == 0)
                readout("AVG", a.average)
                readout("GAIN", a.offset, highlight: abs(a.offset) > 0.05)
            }
            .help("Peak and pink-weighted average of the response (preamp included), and the gain Orbit applies for headroom or level matching")
        }
        .font(.system(size: 12))
        .controlSize(.small)
    }

    private func readout(_ title: String, _ value: Double, warn: Bool = false, highlight: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(title.capitalized).foregroundStyle(EQTheme.dim); Spacer()
            Text(Self.dbLabel(abs(value) < 0.05 ? 0 : value)).font(.system(size: 11))
                .foregroundStyle(warn ? EQTheme.secondaryTrace : highlight ? accent : EQTheme.text)
        }
    }

    private var toolbar: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("Equalizer").font(.headline)
                Spacer()
                Toggle("Enabled",isOn:$state.enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel("Equalizer enabled").help(state.enabled ? "Bypass equalizer" : "Enable equalizer")
            }
            Picker("EQ mode", selection: settings.mode) {
                ForEach(EQMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 236)
            Picker("Phase", selection: $state.phase) {
                ForEach(EQPhase.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .frame(width: 150)
            .help("Minimum phase: zero latency. Linear phase: symmetric FIR approximation; dynamic bands remain minimum phase (adds latency; processing restarts briefly when you switch).")
            if state.phase != .minimum {
                Text("\(Int((Double(EQPhase.block + state.effectiveLength(sampleRate)/2) * 1000/sampleRate).rounded())) ms")
                    .font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                    .help("Added latency")
            }
            HStack { Text("Preamp").font(.system(size: 11, weight: .medium)).foregroundStyle(EQTheme.dim)
            numberField("Preamp in decibels", value: settings.preamp, limits: EQLimits.preamp, digits: 1, width: 54)
                .help("Preamp: −60 to +24 dB. Reduce it to leave headroom for boosts.")
            Text("dB").font(.system(size: 11)).foregroundStyle(EQTheme.dim)
            }
            Toggle("Separate L/R", isOn: Binding(get: { state.separated }, set: { state.setSeparated($0); channel = .left; selectedID = nil }))
                .toggleStyle(.checkbox)
                .fixedSize()
            if state.separated {
                Picker("Edit channel", selection: $channel) {
                    Text("L").accessibilityLabel("Left").tag(EQChannel.left)
                    Text("R").accessibilityLabel("Right").tag(EQChannel.right)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 68)
                .onChange(of: channel) { _, _ in selectedID = nil }
            }
        }
    }

    private func gain(_ index: Int, for mode: EQMode) -> Binding<Double> {
        let binding = settings
        return Binding(get: { binding.wrappedValue.fixedGain(index, mode: mode) }, set: {
            binding.wrappedValue.setFixedGain($0, at: index, mode: mode)
        })
    }

    private var basicControls: some View {
        HStack(spacing: 12) {
            ForEach(0..<3) { i in
                let band = ["Bass", "Midrange", "Treble"][i]
                let value = gain(i, for: .basic)
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text(band).font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text(Self.dbLabel(value.wrappedValue)).font(.system(size: 11)).foregroundStyle(accent)
                    }
                    Slider(value: value, in: EQLimits.gain) { Text(band) }
                        .labelsHidden()
                        .help("Double-click the frequency label to reset")
                    Text("\(EQResponsePanel.frequencyDescription(EQChannelSettings.basicFrequencies[i]))  ·  \(i == 1 ? "Bell" : "Shelf")")
                        .font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                        .onTapGesture(count: 2) { value.wrappedValue = 0 }
                        .accessibilityAction(named: Text("Reset gain")) { value.wrappedValue = 0 }
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(EQTheme.outer, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var graphicControls: some View {
        VStack(spacing:6) {
            HStack {
                Text("Bands").font(.headline); Text("Peak, Q 1.41").font(.callout).foregroundStyle(.secondary); Spacer()
                if settings.wrappedValue.customCenters != nil { Button("Reset frequencies") { settings.wrappedValue.customCenters=nil } }
            }
            HStack(spacing:0) {
                VStack(spacing:6) {
                    Text("Hz").fontWeight(.medium)
                    GeometryReader { geo in
                        ForEach(0...6,id:\.self) { i in
                            let gain=15-i*5
                            Text(gain > 0 ? "+\(gain)" : "\(gain)").font(.system(size:11))
                                .position(x:geo.size.width/2,y:11 + max(1,geo.size.height-22)*CGFloat(i)/6)
                        }
                    }
                    Text("dB")
                }.monospacedDigit().padding(.vertical,6).frame(width:38).foregroundStyle(.secondary).accessibilityHidden(true)
                ForEach(settings.wrappedValue.sliderOrder,id:\.self) { i in
                fader(settings.wrappedValue.centers[i],gain(i,for:.tenBand),selectedFader == i) {selectedFader=i}
            } }
        }
    }
    private static func consoleHz(_ f:Double)->String {
        if f >= 1000 { return String(format:"%.3gk",f/1000) }
        return String(format:f < 100 ? "%.4g" : "%.0f",f)
    }
    private func fader(_ hz:Double,_ value:Binding<Double>,_ active:Bool,range:ClosedRange<Double> = -15...15,_ action:@escaping ()->Void)->some View {
        VStack(spacing:6) {
            Text(Self.consoleHz(hz)).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.75)
                .onTapGesture(count:2){value.wrappedValue=0}
            VerticalFader(value:value,range:range,tint:active ? accent : .white.opacity(0.8),selectedCap:active)
                .accessibilityLabel("\(hz) hertz gain")
            Text(Self.dbLabel(value.wrappedValue,suffix:false)).foregroundStyle(active ? ConsoleColor.mint : Color.primary)
        }.monospacedDigit().padding(.vertical,6).frame(maxWidth:.infinity)
        .background(active ? ConsoleColor.raised : .clear,in:RoundedRectangle(cornerRadius:8))
        .contentShape(Rectangle()).simultaneousGesture(DragGesture(minimumDistance:0).onChanged{_ in if !active { action() } })
    }
    private var expertFaders:some View {
        let bands=settings.wrappedValue.expert.filter{$0.kind.usesGain}.sorted{$0.frequency<$1.frequency}
        return ScrollView(.horizontal) {
            HStack(spacing:0) { ForEach(bands) { band in
                fader(band.frequency,bandBinding(band).gain,band.id == activeBand?.id,range:EQLimits.gain) {selectBand(band.id)}.frame(width:76).disabled(!band.enabled)
            } }
        }.frame(height:150)
    }

    private var expertControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !settings.wrappedValue.expert.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 5) {
                            ForEach(settings.wrappedValue.expert.enumerated().sorted { $0.element.frequency < $1.element.frequency }, id: \.element.id) { index, band in
                                Button {
                                    selectedID = band.id
                                } label: {
                                    Text("\(EQResponsePanel.frequencyDescription(band.frequency))\(band.routing == .stereo || state.separated ? "" : "  " + band.routing.short)\(band.group.map { "  G\($0)" } ?? "")\(band.isDynamic ? "  D" : "")")
                                        .font(.system(size: 11, weight: .medium))
                                        .padding(.horizontal, 8).padding(.vertical, 4)
                                        .foregroundStyle(activeBand?.id == band.id ? accent : EQTheme.dim)
                                        .background(activeBand?.id == band.id ? accent.opacity(0.14) : EQTheme.outer, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Band \(index + 1), \(EQResponsePanel.frequencyDescription(band.frequency))")
                                .accessibilityAddTraits(activeBand?.id == band.id ? .isSelected : [])
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                } else {
                    Text("Parametric bands").font(.system(size: 11, weight: .semibold)).foregroundStyle(EQTheme.dim)
                    Spacer(minLength: 0)
                }
                Button(action: addBand) { Image(systemName: "plus") }
                    .accessibilityLabel("Add band").help("Add band")
                Button(action: removeBand) { Image(systemName: "minus") }
                    .disabled(activeBand == nil)
                    .accessibilityLabel("Remove selected band").help("Remove selected band")
            }
            .frame(height: 24)
            if let band = activeBand {
                let edit = bandBinding(band)
                HStack(spacing: 11) {
                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel("FILTER")
                        Picker("Filter type", selection: edit.kind) {
                            ForEach(EQFilterKind.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                        .labelsHidden().frame(width: 99)
                    }
                    if !state.separated {
                        VStack(alignment: .leading, spacing: 5) {
                            fieldLabel("CHANNEL")
                            Picker("Channel", selection: edit.routing) {
                                ForEach(EQRouting.allCases, id: \.self) { Text($0.label).tag($0) }
                            }
                            .labelsHidden().frame(width: 78)
                            .help("Stereo processes both channels. Mid processes what L and R share (vocals, bass); Side processes the difference (width, ambience).")
                        }
                    }
                    parameter(band.kind == .tilt ? "PIVOT" : "FREQ", unit: "Hz", digits: 1, value: edit.frequency, limits: EQLimits.frequency, logarithmic: true)
                    if band.kind.usesGain {
                        parameter(band.kind == .tilt ? "TILT" : "GAIN", unit: "dB", digits: 1, value: edit.gain, limits: EQLimits.gain)
                    }
                    if band.kind.usesSlope {
                        VStack(alignment: .leading, spacing: 5) {
                            fieldLabel("SLOPE")
                            Picker("Slope", selection: Binding(get: { Self.cutTag(edit.wrappedValue) }, set: { tag in
                                var b = edit.wrappedValue
                                if tag == "wall" { b.cutDesign = .brickwall; b.fractionalSlope = nil }
                                else if tag.hasPrefix("f"), let v = Double(tag.dropFirst()) { b.cutDesign = .fractional; b.fractionalSlope = v }
                                else if let v = Int(tag) { b.cutDesign = nil; b.fractionalSlope = nil; b.slope = v }
                                edit.wrappedValue = b
                            })) {
                                ForEach(EQLimits.slopes, id: \.self) { Text("\($0) dB/oct").tag(String($0)) }
                                ForEach(EQLimits.fractionalSlopes, id: \.self) { value in
                                    let ok = band.supportsCut(.fractional, slope: value, rate: sampleRate, design: settings.wrappedValue.design)
                                    Text("\(Int(value)) dB/oct" + (ok ? "" : " · over 1.5 dB error here")).tag("f\(Int(value))").disabled(!ok)
                                        .help(ok ? "" : "Fractional slope exceeds 1.5 dB error here; use FIR or an integer slope")
                                }
                                let wallOK = band.supportsCut(.brickwall, slope: nil, rate: sampleRate, design: settings.wrappedValue.design)
                                Text(wallOK ? "Finite brickwall" : "Brickwall · stopband outside range").tag("wall").disabled(!wallOK)
                            }
                            .labelsHidden().frame(width: 104)
                        }
                    }
                    if band.kind != .tilt && !(band.kind.usesSlope && (band.slope != 12 || band.activeCut != nil)) {
                        if octaves {
                            parameter("OCTAVES", unit: "", digits: 3, value: Binding(get:{ 2*asinh(0.5/edit.q.wrappedValue)/log(2.0) },set:{ edit.q.wrappedValue = EQLimits.clamp(0.5/sinh($0*log(2.0)/2), EQLimits.q) }), limits: 0.048...8.652, logarithmic: true)
                        } else { parameter("Q", unit: "", digits: 2, value: edit.q, limits: EQLimits.q, logarithmic: true) }
                        Button(octaves ? "Q" : "Oct") { octaves.toggle() }
                            .help(octaves ? "Show bandwidth as Q" : "Show bandwidth in octaves")
                    } else if band.kind.usesSlope {
                        Text(band.activeCut == .brickwall ? "Chebyshev II" : band.activeCut == .fractional ? "Pole/zero ladder" : "Butterworth").font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                    }
                    Toggle("On", isOn: edit.enabled).toggleStyle(.checkbox).fixedSize()
                        .accessibilityLabel("Band on")
                }
                if band.kind == .tilt {
                    Toggle("Flat tilt · approximate dB change from 20 Hz to 20 kHz", isOn: edit.flatTilt)
                        .toggleStyle(.checkbox).font(.system(size: 11))
                        .help("Off uses the original tilt shelf. Flat tilt holds the pivot at 0 dB and spreads the change across the spectrum.")
                }
                if band.kind.usesSlope {
                    Text(band.cutPreview(rate: sampleRate, design: settings.wrappedValue.design, phase: state.phase))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(EQTheme.dim)
                }
                if [.peak, .lowShelf, .highShelf].contains(band.kind) {
                    if band.kind == .peak {
                        HStack(spacing: 10) {
                            Toggle("Proportional Q", isOn: edit.proportionalQ).toggleStyle(.checkbox)
                                .help("Narrow the bell as boost or cut increases. Q doubles at ±12 dB, up to 30. The detector keeps the base Q.")
                            if band.proportionalQ {
                                Text(String(format: "Q at stored gain: %.2f", band.effectiveQ)).monospacedDigit().foregroundStyle(EQTheme.dim)
                            }
                        }.font(.system(size: 11))
                    }
                    dynamicsRow(band, edit)
                    if band.dynamics.enabled {
                        HStack(spacing: 12) {
                            Toggle("Auto threshold", isOn: edit.dynamics.automaticThreshold).toggleStyle(.checkbox).font(.caption)
                                .help("Follow the detector level slowly. Offset sets the threshold relative to that level. Silence holds the last baseline.")
                            Text("Hold · detector").font(.caption).padding(5).background(.quaternary,in:Capsule())
                                .gesture(DragGesture(minimumDistance:0).updating($listenHeld) { _,held,_ in held = true })
                                .onChange(of:listenHeld) { _,down in monitorDetector?(down ? band.id : nil,channel == .right && state.separated ? 1:0) }
                                .onDisappear { monitorDetector?(nil,0) }.disabled(monitorDetector == nil)
                            Toggle("Custom detector", isOn: edit.dynamics.customDetector).toggleStyle(.checkbox).font(.caption)
                            if band.dynamics.customDetector {
                                compactField("DETECT HZ", unit: "Hz", digits: 1, value: edit.dynamics.detectorHz, limits: 10...max(10,min(20000,sampleRate * 0.489)))
                                compactField("DETECT Q", unit: "", digits: 2, value: edit.dynamics.detectorQ, limits: 0.3...20)
                            }
                            Toggle("Adaptive timing", isOn: edit.dynamics.adaptiveTiming).toggleStyle(.checkbox).font(.caption)
                            .help("Respond faster to sudden peaks and recover more slowly after sustained gain changes. Attack and release set the starting times.")
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No bands yet").font(.system(size: 13, weight: .semibold))
                    Text("Add a band to shape the response, or load a headphone profile from AutoEQ.")
                        .font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                }
                .frame(maxWidth: .infinity, minHeight: 55, alignment: .leading)
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder private func dynamicsRow(_ band: EQBand, _ edit: Binding<EQBand>) -> some View {
        let d = edit.dynamics
        HStack(spacing: 11) {
            Toggle("Dynamic", isOn: d.enabled).toggleStyle(.checkbox).fixedSize()
                .help("Make this band react to level: its gain moves when the music in its frequency range crosses the threshold." + (state.phase == .minimum ? "" : " Dynamic bands stay minimum phase in linear-phase mode."))
            if band.dynamics.enabled {
                Picker("Direction", selection: d.boost) {
                    Text("Cut above").tag(false); Text("Boost above").tag(true)
                }
                .labelsHidden().frame(width: 104)
                if band.dynamics.automaticThreshold {
                    compactField("OFFSET", unit: "dB", digits: 1, value: d.thresholdOffset, limits: -24...24)
                } else {
                    compactField("THRESHOLD", unit: "dB", digits: 1, value: d.threshold, limits: EQDynamics.thresholdRange)
                }
                compactField("RATIO", unit: ": 1", digits: 1, value: d.ratio, limits: EQDynamics.ratioRange)
                compactField("KNEE", unit: "dB", digits: 1, value: d.knee, limits: 0...24)
                compactField("RANGE", unit: "dB", digits: 1, value: d.range, limits: EQDynamics.rangeRange)
                compactField("ATTACK", unit: "ms", digits: 1, value: d.attack, limits: EQDynamics.attackRange)
                compactField("RELEASE", unit: "ms", digits: 0, value: d.release, limits: EQDynamics.releaseRange)
                Spacer(minLength: 0)
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    let live = dynamicReadout?(band.id, channel)
                    VStack(alignment: .leading, spacing: 3) {
                        fieldLabel("NOW")
                        Text(live.map { Self.dbLabel($0) } ?? "—")
                            .font(.system(size: 11))
                            .foregroundStyle(abs(live ?? 0) > 0.05 ? EQTheme.secondaryTrace : EQTheme.dim)
                    }
                    .frame(width: 62, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Current dynamic gain change")
                }
            } else {
                Text("Static band").font(.system(size: 11)).foregroundStyle(EQTheme.dim)
                Spacer()
            }
        }
    }

    private func parameter(_ name: String, unit: String, digits: Int, value: Binding<Double>, limits: ClosedRange<Double>, logarithmic: Bool = false) -> some View {
        let slider = logarithmic ? Binding<Double>(
            get: { log(EQLimits.clamp(value.wrappedValue, limits)) },
            set: { value.wrappedValue = exp($0) }
        ) : value
        let sliderRange = logarithmic ? log(limits.lowerBound)...log(limits.upperBound) : limits
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                fieldLabel(name)
                Spacer(minLength: 1)
                numberField("\(name.capitalized) \(unit)", value: value, limits: limits, digits: digits, width: name == "FREQ" || name == "PIVOT" ? 60 : 46)
                if !unit.isEmpty { Text(unit).font(.system(size: 11)).foregroundStyle(EQTheme.dim) }
            }
            Slider(value: slider, in: sliderRange) { Text(name.capitalized) }
                .labelsHidden()
                .accessibilityValue(Text("\(value.wrappedValue.formatted(.number.precision(.fractionLength(0...digits)))) \(unit)"))
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title.count > 2 ? title.capitalized : title).font(.system(size: 11, weight: .semibold)).foregroundStyle(EQTheme.dim)
            .lineLimit(1).fixedSize()
    }

    /// Label over a numeric field, no slider: for dense rows.
    private func compactField(_ name: String, unit: String, digits: Int, value: Binding<Double>, limits: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            fieldLabel(name)
            HStack(spacing: 3) {
                numberField("\(name.capitalized) \(unit)", value: value, limits: limits, digits: digits, width: 50)
                Text(unit).font(.system(size: 11)).foregroundStyle(EQTheme.dim).fixedSize()
            }
        }
        .help("\(name.capitalized): \(limits.lowerBound.formatted())–\(limits.upperBound.formatted()) \(unit)")
    }

    private func numberField(_ label: String, value: Binding<Double>, limits: ClosedRange<Double>, digits: Int, width: CGFloat) -> some View {
        let constrained = Binding(get: { EQLimits.clamp(value.wrappedValue, limits) },
                                  set: { value.wrappedValue = EQLimits.clamp($0, limits) })
        return TextField(label, value: constrained, format: .number.grouping(.never).precision(.fractionLength(0...digits)))
            .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
            .font(.system(size: 11)).frame(width: width)
    }

    /// Picker tag: legacy slopes keep their integer string; opt-in designs use distinct "f<dB>" / "wall" values.
    static func cutTag(_ b: EQBand) -> String {
        switch b.activeCut {
        case .brickwall?: return "wall"
        case .fractional?: return "f\(Int((b.fractionalSlope ?? 0).rounded()))"
        case nil: return String(b.slope)
        }
    }

    private func bandBinding(_ band: EQBand) -> Binding<EQBand> {
        let binding = settings
        return Binding(get: { binding.wrappedValue.expert.first { $0.id == band.id } ?? band }, set: { edited in
            if let index = binding.wrappedValue.expert.firstIndex(where: { $0.id == band.id }) {
                binding.wrappedValue.expert[index] = edited
            }
        })
    }

    private func moveBand(_ id: EQBand.ID, _ frequency: Double, _ gain: Double) {
        guard let band = settings.wrappedValue.expert.first(where: { $0.id == id }) else { return }
        let ids = groupIDs
        if ids.count > 1, ids.contains(id) {
            // Whole selection moves by the dragged band's delta; the shared delta is clamped to keep every member in range.
            let moved = CurveEditor.dragGroup(settings.wrappedValue.expert, ids: ids, octaves: log2(max(1, frequency) / band.frequency),
                                              gainDB: band.kind.usesGain ? gain - band.gain : 0)
            settings.wrappedValue.expert = moved.bands
            return
        }
        guard let index=settings.wrappedValue.expert.firstIndex(where:{$0.id == id}) else {return}
        var edited=state.dragging(index,channel:target,hz:frequency.rounded(),db:gain,rate:sampleRate).expert[index]
        if band.kind == .tilt { edited.gain=EQLimits.clamp((gain*10).rounded()/10,EQLimits.gain) }
        bandBinding(band).wrappedValue = edited
        if heldMode == .solo || heldMode == .sweep { listen(heldMode) }
    }

    // MARK: T10 editing

    private var editable: Bool { state.enabled && settings.wrappedValue.mode == .expert }
    private var groupIDs: Set<EQBand.ID> {
        let ids = group.intersection(Set(settings.wrappedValue.expert.map(\.id)))
        return ids.isEmpty ? (activeBand.map { [$0.id] } ?? []) : ids
    }

    private func selectBand(_ id: EQBand.ID) {
        if NSEvent.modifierFlags.contains(.shift) {
            var g = groupIDs
            if g.contains(id) { g.remove(id) } else { g.insert(id) }
            group = g
        } else { group = [id] }
        selectedID = id
    }

    /// Double-click: new Peak band at the pointer; snaps to a nearby analyzer peak when one is within 1/3 octave.
    private func addAt(_ hz: Double, _ db: Double) {
        guard editable else { return }
        var band = EQBand(kind: .peak, frequency: min(sampleRate * 0.49, max(EQLimits.frequency.lowerBound, hz.rounded())),
                          gain: EQLimits.clamp((db * 10).rounded() / 10, EQLimits.gain), q: 1.4)
        if let snap = spectrumPeaks().min(by: { abs(log2($0.frequency / hz)) < abs(log2($1.frequency / hz)) }), abs(log2(snap.frequency / hz)) < 1.0 / 3 {
            band.frequency = snap.frequency.rounded(); band.q = snap.q
        }
        settings.wrappedValue.expert.append(band)
        selectedID = band.id; group = [band.id]
    }

    private func spectrumPeaks() -> [CurveEditor.Peak] {
        guard let a = analyzer else { return [] }
        let snap = a.snapshot(), src = view.post || !view.pre ? snap.post : snap.pre
        guard snap.frequencies.count == src.count else { return [] }
        return CurveEditor.peaks(hz: snap.frequencies.map(Double.init), db: src.map(Double.init), minProminence: 3, limit: 8)
    }

    /// Peak grab: a cutting band on the strongest spectral peak (undoable as one edit).
    private func grabPeak() {
        guard editable, let peak = spectrumPeaks().first else { return }
        var band = CurveEditor.band(for: peak)
        band.frequency = min(sampleRate * 0.49, band.frequency).rounded()
        settings.wrappedValue.expert.append(band)
        selectedID = band.id; group = [band.id]
    }

    private func scrollQ(_ delta: Double, _ fine: Bool) -> Bool {
        guard editable, let band = activeBand, delta.isFinite, delta != 0 else { return false }
        var edited = band
        edited.q = EQLimits.clamp(band.q * exp(max(-12, min(12, delta)) * (fine ? 0.004 : 0.03)), EQLimits.q, fallback: 1)
        edited.q = fine ? (edited.q * 100).rounded() / 100 : (edited.q * 10).rounded() / 10
        bandBinding(band).wrappedValue = edited
        return true
    }

    /// Freehand: the drawn curve is the wanted TOTAL response; fit what is missing relative to the current curve.
    private func freehand(_ points: [(hz: Double, db: Double)]) {
        guard editable, points.count >= 3 else { return }
        let current = settings.wrappedValue.targetDB(points.map(\.hz), rate: sampleRate)
        let residual = zip(points, current).map { (hz: $0.hz, db: $0.db - $1) }
        let room = max(0, 32 - settings.wrappedValue.expert.count)
        guard room > 0, let fit = CurveEditor.fit(points: residual, maxBands: min(8, room), rate: sampleRate, design: settings.wrappedValue.design) else { return }
        pendingFit = (fit, fit.bands.count)
    }

    private func applyFit() {
        guard let f = pendingFit?.fit else { return }
        pendingFit = nil
        guard !f.bands.isEmpty else { return }
        settings.wrappedValue.expert += f.bands          // single state write = single undo step
        group = Set(f.bands.map(\.id)); selectedID = f.bands.first?.id
    }

    private func routeSelection(_ parallel: Bool) {
        var candidate = state
        groupWarning = candidate.setParallelGroup(ids: groupIDs, grouped: parallel)
        if groupWarning == nil { state = candidate }
    }

    private func copyGroup() { clipboard = settings.wrappedValue.expert.filter { groupIDs.contains($0.id) } }
    private func pasteGroup() {
        guard editable, !clipboard.isEmpty else { return }
        let merged = CurveEditor.paste(clipboard, into: settings.wrappedValue.expert)
        settings.wrappedValue.expert = merged.bands
        group = Set(merged.newIDs); selectedID = merged.newIDs.first
    }

    // MARK: T09 / T11 plumbing

    private func syncAnalyzer() {
        guard let a = analyzer else { return }
        a.lease("eq", view.pre || view.post)
    }

    private func listen(_ mode: Audition.Mode) {
        guard let a = audition else { return }
        let band = activeBand
        let hz = band?.frequency ?? 1_000, q = band.map { EQLimits.clamp($0.effectiveQ, 0.5...20, fallback: 4) } ?? 4
        heldMode = mode
        switch mode {
        case .solo: a.solo(hz: hz, q: q)
        case .sweep: band == nil ? a.sweep(lo: 100, hi: 8_000, q: q) : a.sweep(lo: max(20, hz / 4), hi: min(sampleRate * 0.45, hz * 4), q: q)
        case .delta: a.delta()
        case .dry: a.dry()
        case .off: releaseListening()
        }
    }

    private func releaseListening() {
        guard heldMode != .off else { return }
        heldMode = .off
        audition?.release()
    }

    private var tools: some View {
        HStack(spacing: 8) {
            Button { showView.toggle() } label: { Label("View", systemImage: "waveform.path") }
                .popover(isPresented: $showView, arrowEdge: .bottom) { viewPopover.tint(ConsoleColor.active).grayscale(1) }
                .help("Spectrum overlay, note labels, piano, zoom and dB range")
            Button { showEdit.toggle() } label: { Label(editMode == .freehand ? "Edit · Freehand" : "Edit", systemImage: "scribble.variable") }
                .popover(isPresented: $showEdit, arrowEdge: .bottom) { editPopover.tint(ConsoleColor.active).grayscale(1) }
                .disabled(!editable).help("Editing tools (expert mode)")
            Button { showIntensity.toggle() } label: {
                Label("Intensity \(Int(state.intensity.rounded()))%", systemImage: "dial.medium")
                    .foregroundStyle(state.intensity == 100 ? EQTheme.text : accent)
            }
            .popover(isPresented: $showIntensity, arrowEdge: .bottom) { intensityPopover.tint(ConsoleColor.active).grayscale(1) }
            .help("Scale the whole profile's gains from 0 to 150% without changing the saved curve")
        }
        .font(.system(size: 12)).buttonStyle(.borderless).controlSize(.regular).fixedSize()
    }

    private var fitActions:some View {
        HStack(spacing:10) {
            if let pending = pendingFit {
                Divider().frame(height: 14)
                Text(pending.count == 0 ? "Nothing to fit" : "\(pending.count) bands · max \(String(format: "%.1f", pending.fit.maxError)) dB · rms \(String(format: "%.1f", pending.fit.rmsError)) dB\(pending.fit.withinTolerance ? "" : " (approx.)")")
                    .font(.system(size: 11)).foregroundStyle(pending.fit.withinTolerance ? EQTheme.text : EQTheme.secondaryTrace).lineLimit(1)
                Button("Add") { applyFit() }.disabled(pending.count == 0)
                Button("Discard") { pendingFit = nil }
            }
        }
    }

    private var auditionStrip:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack { Text("Audition").font(.headline); Spacer(); Text("Hold to listen").font(.callout).foregroundStyle(.secondary) }
            HStack(spacing:4) {
            ForEach([(Audition.Mode.solo, "Solo", "Hear only the band around the selected band's frequency while held"),
                     (.sweep, "Sweep", "Hear a sweeping band around the selected band (or 100 Hz–8 kHz) while held"),
                     (.delta, "Delta", "Hear only what the EQ adds or removes while held"),
                     (.dry, "Dry", "Hear the level-matched unprocessed signal while held")], id: \.1) { item in
                EQHoldButton(title: item.1, help: item.2, enabled: audition != nil && state.enabled, active: heldMode == item.0,
                             press: { listen(item.0) }, release: { releaseListening() })
            }
            }
        }
    }

    private var viewPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            if analyzer != nil {
                Toggle("Input spectrum (pre)", isOn: $view.pre)
                Toggle("Output spectrum (post)", isOn: $view.post)
            } else { Text("Spectrum unavailable until audio is running").font(.caption).foregroundStyle(EQTheme.dim) }
            Toggle("Note labels", isOn: $view.notes)
            Toggle("Piano strip", isOn: $view.piano)
            Divider()
            Picker("dB range", selection: $view.dbSpan) {
                Text("±6").tag(6.0); Text("±15").tag(15.0); Text("±30").tag(30.0)
            }.pickerStyle(.segmented)
            Picker("Frequency", selection: Binding(get: { EQViewOptions.zoomIndex(view) }, set: { view.lo = EQViewOptions.zooms[$0].1; view.hi = EQViewOptions.zooms[$0].2 })) {
                ForEach(EQViewOptions.zooms.indices, id: \.self) { Text(EQViewOptions.zooms[$0].0).tag($0) }
            }
        }
        .toggleStyle(.checkbox).padding(12).frame(width: 240)
    }

    private var editPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Drag on graph", selection: $editMode) {
                Text("Select").tag(EQEditMode.adjust); Text("Freehand").tag(EQEditMode.freehand)
            }.pickerStyle(.segmented)
            Button("Grab strongest spectrum peak") { grabPeak() }.disabled(analyzer == nil || !(view.pre || view.post))
            HStack {
                Button("Select all") { group = Set(settings.wrappedValue.expert.map(\.id)) }
                Button("Copy") { copyGroup() }.disabled(groupIDs.isEmpty)
                Button("Paste") { pasteGroup() }.disabled(clipboard.isEmpty)
            }
            if editable && !state.separated {
                HStack {
                    Button("Group in parallel") { routeSelection(true) }.disabled(groupIDs.count < 2)
                    Button("Ungroup") { routeSelection(false) }.disabled(groupIDs.isEmpty)
                }.help("Select adjacent static bands to share one input. Ungroup restores serial processing for the entire group.")
                if let groupWarning { Label(groupWarning,systemImage:"exclamationmark.triangle").font(.caption).foregroundStyle(.white).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true) }
            }
            Text("Double-click adds a band (snaps to a peak). Scroll over the graph: Q; ⌥-scroll: fine Q. ⇧-click or drag a box to select several, then drag one to move all.")
                .font(.caption).foregroundStyle(EQTheme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(width: 280)
    }

    private var intensityPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Slider(value: Binding(get: { state.intensity }, set: { state.intensity = min(150, max(0, $0.rounded())) }), in: 0...150)
                Text("\(Int(state.intensity.rounded()))%").font(.system(size: 11)).frame(width: 40, alignment: .trailing)
            }
            Toggle("Scale dynamic range too", isOn: $state.intensityRange).toggleStyle(.checkbox)
            HStack { Button("Reset to 100%") { state.intensity = 100 }.disabled(state.intensity == 100) }
            Text("Scales boosts and cuts of shelves, peaks and tilt. Filters, Q and preamp are unchanged; the saved curve is not rewritten.")
                .font(.caption).foregroundStyle(EQTheme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(width: 280)
    }

    private func addBand() {
        let band = EQBand()
        settings.wrappedValue.expert.append(band)
        selectedID = band.id
    }

    private func removeBand() {
        guard let id = activeBand?.id, let i = settings.wrappedValue.expert.firstIndex(where: { $0.id == id }) else { return }
        settings.wrappedValue.expert.remove(at: i)
        let remaining = settings.wrappedValue.expert
        selectedID = remaining.isEmpty ? nil : remaining[min(i, remaining.count - 1)].id
    }

    private var importSheet: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Import AutoEQ").font(.title2.bold())
            Text("Paste an Equalizer APO parametric profile (PK, LSC, HSC). Applies to \(state.separated ? (target == .left ? "the left channel" : "the right channel") : "both channels").")
                .foregroundStyle(EQTheme.dim).font(.system(size: 12))
            TextEditor(text: $paste)
                .font(.system(size: 12)).padding(5)
                .frame(height: 184)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(EQTheme.line).allowsHitTesting(false))
                .accessibilityLabel("AutoEQ profile text")
            if let importError { Label(importError,systemImage:"exclamationmark.triangle").font(.footnote).foregroundStyle(.white) }
            HStack {
                Spacer()
                Button("Cancel") { showImport = false }.keyboardShortcut(.cancelAction)
                Button("Import") {
                    do {
                        try state.importAutoEQ(paste, channel: target)
                        selectedID = nil
                        showImport = false
                    } catch { importError = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private static func dbLabel(_ value: Double, suffix: Bool = true) -> String {
        let label = (value > 0 ? "+" : "") + value.formatted(.number.precision(.fractionLength(1)))
        return suffix ? "\(label) dB" : label
    }
}

struct EQViewOptions {
    var pre = true, post = true, notes = true, piano = false
    var dbSpan = 15.0
    var lo = 20.0, hi = 24_000.0
    static let zooms: [(String, Double, Double)] = [("Full", 20, 24_000), ("Low 20–500 Hz", 20, 500), ("Mid 200 Hz–5 kHz", 200, 5_000), ("High 2–24 kHz", 2_000, 24_000)]
    static func zoomIndex(_ o: EQViewOptions) -> Int { zooms.firstIndex { $0.1 == o.lo && $0.2 == o.hi } ?? 0 }
}

enum EQEditMode { case adjust, freehand }

/// Momentary control: engages on mouse-down, releases on mouse-up, view removal, app/window deactivation or disable.
struct EQHoldButton: View {
    let title: String, help: String, enabled: Bool, active: Bool
    let press: () -> Void, release: () -> Void
    @State private var held = false
    /// Set when a release trigger (focus loss, disable, disappear) cancels a press whose mouse-up has not arrived.
    /// The same physical drag keeps delivering `onChanged`; without this it would re-engage the audition.
    /// Cleared by the gesture's own end, or by a fresh press (first value with zero translation).
    @State private var cancelled = false

    var body: some View {
        Text(title).font(.system(size:12,weight:.medium))
            .frame(maxWidth:.infinity,minHeight:28)
            .background(active ? Color.white.opacity(0.26) : Color.primary.opacity(0.085), in:RoundedRectangle(cornerRadius:5))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    if cancelled { if v.translation == .zero { cancelled = false } else { return } }
                    if enabled, !held { held = true; press() }
                }
                .onEnded { _ in end(); cancelled = false })
            .onDisappear { end() }
            .onChange(of: enabled) { _, on in if !on { end() } }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in end() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in end() }
            .help(help)
            .accessibilityElement().accessibilityLabel("Hold to hear \(title)").accessibilityAddTraits(.isButton)
            .accessibilityAction { press(); DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { release() } }
    }

    private func end() { if held { held = false; cancelled = true; release() } }
}

/// ⌘Z / ⇧⌘Z for the EQ session. One key-down monitor decides by the event's real Shift flag, because two SwiftUI
/// buttons sharing the Z key equivalent were observed to send a plain ⌘Z to Redo right after Redo became enabled.
/// Text editing keeps its own undo: events aimed at an active field editor pass through untouched.
final class EQUndoKeyMonitor {
    private var token: Any?
    func install(undo: @escaping () -> Void, redo: @escaping () -> Void) {
        guard token == nil else { return }
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            guard mods == .command || mods == [.command, .shift],
                  event.charactersIgnoringModifiers?.lowercased() == "z",
                  !(event.window?.firstResponder is NSTextView) else { return event }
            if mods.contains(.shift) { redo() } else { undo() }
            return nil
        }
    }
    func remove() { if let t = token { NSEvent.removeMonitor(t); token = nil } }
    deinit { remove() }
}

final class EQScrollMonitor {
    private var token: Any?
    func install(_ handler: @escaping (NSEvent) -> NSEvent?) {
        guard token == nil else { return }
        token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: handler)
    }
    func remove() { if let t = token { NSEvent.removeMonitor(t); token = nil } }
    deinit { remove() }
}

#if ORBIT_UI_HARNESS
// Expose only the rendered hit target, not the gesture or editing logic.
struct EQMarkerProbe:NSViewRepresentable {
    let index:Int
    final class Anchor:NSView {
        var index = -1
        override func hitTest(_ point:NSPoint)->NSView? { nil }
    }
    func makeNSView(context:Context)->Anchor { Anchor(frame:.zero) }
    func updateNSView(_ v:Anchor,context:Context) { v.index=index }
}
#endif
