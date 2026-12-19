import SwiftUI

struct EnhanceView: View {
    @ObservedObject var m: Studio
    @GestureState private var listening = false
    @State private var lane = 0
    private func row(_ title:String,_ value:Binding<Double>,_ range:ClosedRange<Double>,_ unit:String="dB") -> some View {
        ParameterStrip(title:title,value:value,range:range,unit:unit)
    }
    var body: some View {
        let s = $m.state.spectral, c = $m.state.suppression, b = $m.state.bodyEQ
        let image = $m.state.imaging
        let rate = m.space?.stereo.sampleRate ?? (m.taps.rate > 0 ? m.taps.rate : 48000)
        GeometryReader { geo in
        let narrow = geo.size.width < 1020
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:14) {
                if narrow {
                    Picker("Controls",selection:$lane) {
                        Text("Stereo").tag(0); Text("Dynamics").tag(1); Text("Acoustics").tag(2)
                    }.pickerStyle(.segmented).labelsHidden().frame(width:270)
                } else { Text("Enhance").font(.system(size:15,weight:.semibold)) }
                Spacer()
                Text(m.state.usesFFT ? String(format:"FFT latency: %.1f ms",2048000/rate) : "FFT bypassed").font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .help("Spectral dynamics and resonance suppression share 2,048 frames when active.")
                Text("Hold for delta").fontWeight(.medium).padding(.horizontal,12).frame(height:28).background(listening ? ConsoleColor.raised : ConsoleColor.side,in:RoundedRectangle(cornerRadius:5))
                    .gesture(DragGesture(minimumDistance:0).updating($listening) { _,held,_ in held = true })
                    .onChange(of:listening) { _,held in if held { m.space?.feed.audition.delta() } else { m.releaseAudition() } }
                    .disabled(m.space == nil)
            }.padding(12)
            Divider()
            HStack(spacing:0) {
            if !narrow || lane == 0 {
            EnhanceLane("Stereo",icon:"speaker.wave.2") {
                if m.state.eq.phase != .minimum {
                    ControlGroupBlock("Linear phase lab · dynamic bands remain minimum phase") {
                        Picker("FIR length",selection:$m.state.eq.labLength) {
                            Text("Phase default").tag(Int?.none)
                            ForEach(EQState.labLengths.filter { Double($0/2+512)<=rate*0.5 && EQState.labSupported(length:$0, window:m.state.eq.labWindow, rate:rate) },id:\.self) { n in
                                Text("\(n) taps").tag(Optional(n))
                            }
                        }
                        Picker("Window",selection:$m.state.eq.labWindow) {
                            Text("Original").tag(String?.none)
                            ForEach(OrbitWindow.allCases,id:\.self) { w in Text(w.rawValue).tag(Optional(w.rawValue)) }
                        }
                        Text(String(format:"Effective: %d taps · %.1f ms EQ delay · reference pre-ring %.1f dB",m.state.eq.effectiveLength(rate),Double(m.state.eq.effectiveLength(rate)/2+512)*1000/rate,EQState.labPreRingDB))
                        Text("Shorter lengths are hidden: they miss the reference EQ by more than 0.5 dB above 40 Hz.").font(.caption).foregroundStyle(.secondary)
                    }
                }

                ControlGroupBlock("Stereo image · before Space") {
                    Toggle("Enable stereo controls",isOn:image.enabled)
                    row("Bass width",image.bassWidth,0...2,"×")
                    row("Mid width",image.midWidth,0...2,"×")
                    row("High width",image.highWidth,0...2,"×")
                    row("Bass balance",image.bassPan,-1...1,"")
                    row("Mid balance",image.midPan,-1...1,"")
                    row("High balance",image.highPan,-1...1,"")
                    row("Mono bass",image.monoBassHz,0...500,"Hz")
                    Text("Bands split at 200 Hz and 3.5 kHz. Width 1 is neutral. Negative balance favors left.").font(.caption)
                }
                ControlGroupBlock("Manual alignment · zero bypasses each stage") {
                    row("Left delay",image.leftMS,0...20,"ms")
                    row("Right delay",image.rightMS,0...20,"ms")
                    row("Left all-pass",image.leftPhaseHz,0...18000,"Hz")
                    row("Right all-pass",image.rightPhaseHz,0...18000,"Hz")
                    Toggle("Invert left polarity",isOn:image.invertLeft)
                    Toggle("Invert right polarity",isOn:image.invertRight)
                    Button("Reset stereo controls") { m.state.imaging = Imaging.Settings() }
                }
            }
            }
            if !narrow { Divider() }
            if !narrow || lane == 1 {
            EnhanceLane("Dynamics",icon:"waveform.path.ecg") {
                ControlGroupBlock("Spectral dynamics") {
                    Toggle("Enable spectral dynamics",isOn:s.enabled)
                    Toggle("Boost instead of cut",isOn:s.boost)
                    row("Low edge",s.lowHz,20...20000,"Hz")
                    row("High edge",s.highHz,20...20000,"Hz")
                    if m.state.spectral.lowHz >= m.state.spectral.highHz { Label("Set low edge below high edge.",systemImage:"exclamationmark.triangle").foregroundStyle(Color(white:0.8)) }
                    row("Threshold",s.thresholdDB,-90...0)
                    row("Ratio",s.ratio,1...20," : 1")
                    row("Range",s.rangeDB,0...24)
                    row("Stereo link",s.link,0...1,"")
                    row("Attack",s.attackMS,0.1...200,"ms")
                    row("Release",s.releaseMS,5...2000,"ms")
                }
                ControlGroupBlock("Resonance suppression · zero depth disables") {
                    if let fft = m.space?.feed.fft, m.state.suppression.depthDB > 0 {
                        TimelineView(.periodic(from:.now,by:0.05)) { _ in
                            let bars = fft.reductionDB()
                            ZStack(alignment:.topLeading) {
                                Canvas { context,size in
                                    for (i,v) in bars.enumerated() {
                                        let w = size.width/64
                                        let rect = CGRect(x:CGFloat(i)*w,y:0,width:max(1,w-1),height:size.height*CGFloat(v)/24)
                                        context.fill(Path(rect),with:.color(.white.opacity(0.65)))
                                    }
                                }
                                Text(String(format:"Peak cut %.1f dB · 0–%.1f kHz",bars.max() ?? 0,rate/2000)).font(.caption.monospacedDigit())
                            }.frame(height:64)
                        }
                    }
                    row("Depth",c.depthDB,0...24)
                    row("Sharpness",c.sharpness,0...1,"")
                    row("Selectivity",c.selectivityDB,0...30)
                    row("Low edge",c.lowHz,20...20000,"Hz")
                    row("High edge",c.highHz,20...20000,"Hz")
                    row("Protect from",c.protectLowHz,0...20000,"Hz")
                    row("Protect through",c.protectHighHz,0...20000,"Hz")
                }
                ControlGroupBlock("Attack and body · tilt around 1 kHz") {
                    Toggle("Separate transients",isOn:b.enabled)
                    row("Attack gain",b.attackDB,-12...12)
                    row("Attack tilt",b.attackTilt,-12...12)
                    row("Body gain",b.sustainDB,-12...12)
                    row("Body tilt",b.sustainTilt,-12...12)
                }
            }
            }
            if !narrow { Divider() }
            EnhanceLane("Acoustics",icon:"waveform") { AcousticControls(m:m,rate:rate) }
                .frame(width:narrow && lane != 2 ? 0 : nil).clipped().disabled(narrow && lane != 2).accessibilityHidden(narrow && lane != 2)
            }
        }
        }.onDisappear { m.releaseAudition() }
    }
}
private struct AcousticControls: View {
    @ObservedObject var m:Studio
    let rate:Double
    @State private var preview:ImpulseAsset?
    @State private var issue = ""
    private func choose() {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let asset = try ImpulseAsset.load(url,rate:rate)
            _ = try asset.render(at:rate); preview = asset; issue = ""
        } catch { issue = error.localizedDescription; preview = nil }
    }
    private func dial(_ label:String,_ field:Binding<Double>,_ range:ClosedRange<Double>) -> some View {
        let parts = label.components(separatedBy:" · ")
        return ParameterStrip(title:parts[0],value:field,range:range,unit:parts.count > 1 ? parts[1] : "")
    }
    var body:some View {
        let room = $m.state.reflections, color = $m.state.color, curve = $m.state.quiet
        ControlGroupBlock("Convolution · 512 frames when active") {
            Button("Choose IR audio or FIR text…",action:choose)
            if !issue.isEmpty { Label(issue,systemImage:"exclamationmark.triangle").foregroundStyle(.white) }
            if let p = preview {
                Text("\(p.channels.count) ch · \(p.channels[0].count) taps · \(Int(p.rate)) Hz · peak \(p.peak, specifier:"%.3f")")
                Button("Use impulse") { m.state.roomIR = RoomIR(asset:p,mix:0.25,trim:-12); preview = nil }
            }
            if let a = m.state.roomIR.asset {
                Text("Embedded · \(a.id.prefix(12))")
                Stepper("Wet \(m.state.roomIR.mix,specifier:"%.2f")",value:$m.state.roomIR.mix,in:0...1,step:0.05)
                Stepper("Wet trim \(m.state.roomIR.trim,specifier:"%.1f") dB",value:$m.state.roomIR.trim,in:-48...6,step:1)
                Button("Bypass convolution") { m.state.roomIR.mix = 0 }
            }
        }
        ControlGroupBlock("Early reflections and decay") {
            dial("Wet",room.mix,0...1); dial("Pre-delay · ms",room.preMS,0...200)
            dial("First reflection · ms",room.earlyMS,1...80); dial("Early level · dB",room.earlyDB,-48...0)
            dial("Spread",room.spread,0...1); dial("Bass decay · s",room.low,0.1...5)
            dial("Mid decay · s",room.mid,0.1...5); dial("Treble decay · s",room.high,0.1...5)
        }
        ControlGroupBlock("Character · oversampling adds 24 frames") {
            Toggle("Color before imaging and reflections",isOn:$m.state.colorFirst)
            Picker("Color",selection:color.mode) { ForEach(ToneColor.Mode.allCases,id:\.self) { Text($0.rawValue).tag($0) } }
            Picker("Oversampling",selection:color.quality) { ForEach([1,2,4],id:\.self) { Text("\($0)×").tag($0) } }
            HStack {
                Button("Clean") { m.state.color = .init() }
                Button("Subtle") { m.state.color = .init(mode:.tube,quality:2,drive:3,mix:0.15,trim:-3) }
                Button("Warm") { m.state.color = .init(mode:.transformer,quality:4,drive:6,mix:0.35,trim:-6) }
            }
            dial("Drive · dB",color.drive,0...30); dial("Mix",color.mix,0...1); dial("Wet trim · dB",color.trim,-24...6)
        }
        ControlGroupBlock("Quiet listening · Orbit gain only, hardware SPL unknown") {
            Toggle("Compensate at low volume",isOn:curve.enabled)
            dial("Reference volume",curve.reference,0.01...1); dial("Range · dB",curve.span,1...60)
            dial("Bass ceiling · dB",curve.bass,0...12); dial("Treble ceiling · dB",curve.treble,0...12)
            Text("The larger boost is reserved as headroom. Hardware volume is not measured.").font(.caption)
        }
    }
}

private struct EnhanceLane<Content:View>:View {
    let title:String, icon:String
    let content:Content
    init(_ title:String,icon:String,@ViewBuilder content:()->Content) {
        self.title=title; self.icon=icon; self.content=content()
    }
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            Label(title,systemImage:icon).font(.system(size:14,weight:.semibold))
                .padding(.horizontal,16).frame(maxWidth:.infinity,minHeight:40,alignment:.leading).background(ConsoleColor.side)
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:18) { content }
                    .padding(16).frame(maxWidth:.infinity,alignment:.leading)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
            .toggleStyle(.switch).controlSize(.small).tint(.gray)
    }
}

private struct ControlGroupBlock<Content:View>:View {
    let title:String
    let content:Content
    init(_ title:String,@ViewBuilder content:()->Content) { self.title=title; self.content=content() }
    var body:some View {
        let parts=title.components(separatedBy:" · ")
        VStack(alignment:.leading,spacing:7) {
            Text(parts[0]).font(.headline).accessibilityAddTraits(.isHeader)
            if parts.count>1 { Text(parts[1]).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
            Divider().padding(.bottom,3)
            content
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}

/// Keep native continuous slider behavior, keyboard adjustment and VoiceOver.
private struct ParameterStrip:View {
    let title:String
    @Binding var value:Double
    let range:ClosedRange<Double>
    let unit:String
    @State private var editing=false
    private var display:String {
        let amount = String(format:unit == "Hz" ? "%.0f" : "%.2f",value)
        return amount + (unit.isEmpty || unit == "×" || unit.hasPrefix(" ") ? "" : " ") + unit
    }
    var body:some View {
        HStack(spacing:8) {
            Text(title).frame(width:110,alignment:.leading).fixedSize(horizontal:false,vertical:true)
            Slider(value:$value,in:range,onEditingChanged:{editing=$0}).controlSize(.small)
                .accessibilityLabel(title).accessibilityValue(display)
            Text(display).font(.system(size:12,weight:.medium)).monospacedDigit().lineLimit(1)
                .foregroundStyle(editing ? Color.white : Color(white:0.81))
                .frame(width:80,alignment:.trailing).accessibilityHidden(true)
        }.frame(minHeight:25).background(editing ? ConsoleColor.raised : .clear,in:RoundedRectangle(cornerRadius:4))
    }
}
