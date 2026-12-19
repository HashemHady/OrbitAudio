import SwiftUI

struct Knob:View {
    let name:String
    @Binding var value:Float
    let range:ClosedRange<Float>, suffix:String
    @State private var live:Float?
    @State private var last = Date.distantPast
    var body:some View {
        let shown = live ?? value
        HStack {
            Text(name).frame(width:76,alignment:.leading)
            Slider(value:Binding(get:{ shown },set:{ v in
                live = v
                if Date().timeIntervalSince(last) > 1.0/30 { value = v; last = Date() }
            }),in:range) { editing in
                if !editing, let live { value = live; self.live = nil }
            }.accessibilityLabel(name)
            Text("\(Int(shown.rounded()))"+suffix).monospacedDigit().frame(width:55,alignment:.trailing)
        }
    }
}
struct FieldView:View {
    @Binding var s:SceneState
    @State private var lastDrag = Date.distantPast
    var body:some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:0) { VStack { Text("Sound field").font(.system(size:15,weight:.semibold)); stage.scaleEffect(1.48).frame(width:398,height:398); Text("\(Int(s.angle))° rotation, \(Int(s.spread))° half-width").foregroundStyle(.secondary) }.frame(maxWidth:.infinity); Divider(); controls.frame(width:338).background(ConsoleColor.side) }
            VStack(spacing:24) { stage; controls }
        }
    }
    var stage:some View {
        ZStack {
            Circle().fill(ConsoleColor.strip).frame(width:276,height:276)
            ForEach(1...4,id:\.self) { i in Circle().stroke(.quaternary,lineWidth:1).frame(width:CGFloat(i*68)) }
            ForEach(0..<36,id:\.self) { i in Capsule().fill(.tertiary).frame(width:1,height:i%9 == 0 ? 10 : 4).offset(y:-138).rotationEffect(.degrees(Double(i*10))) }
            Image(systemName:"headphones").font(.system(size:34,weight:.light)).foregroundStyle(.secondary)
            ForEach([-1,1],id:\.self) { k in
                let a = Double(s.angle+Float(k)*s.spread)*Double.pi/180
                Text(k == -1 ? "L":"R").font(.headline).frame(width:34,height:34).background(ConsoleColor.raised,in:Circle()).overlay(Circle().stroke(Color.accentColor)).offset(x:116*sin(a),y: -116*cos(a))
            }
        }.scaleEffect(0.86).frame(width:258,height:258).opacity(s.spatial ? 1 : 0.45).contentShape(Circle())
        .gesture(DragGesture(minimumDistance:0).onChanged { v in
            guard Date().timeIntervalSince(lastDrag) > 1.0/30 else { return }
            lastDrag = Date(); s.angle = Float(atan2(v.location.x-129,129-v.location.y)*180/Double.pi)
        }.onEnded { v in s.angle = Float(atan2(v.location.x-129,129-v.location.y)*180/Double.pi) })
        .accessibilityElement().accessibilityLabel("Sound field").accessibilityValue("Rotation \(Int(s.angle)) degrees")
        .accessibilityAdjustableAction { d in s.angle = min(180,max(-180,s.angle+(d == .increment ? 5 : -5))) }
    }
    var controls:some View {
        Form {
            Section {
                Toggle("Spatial audio",isOn:$s.spatial)
                Picker("Environment",selection:$s.room) { ForEach(rooms.indices,id:\.self){ Text(rooms[$0]).tag($0) } }
                Knob(name:"Room mix",value:$s.mix,range:0...100,suffix:"%")
            } footer: { Text("Use headphones for directional sound. Drag the field to place the stereo pair around you.") }
            Section("Position") {
                Knob(name:"Rotation",value:$s.angle,range:-180...180,suffix:"°")
                Knob(name:"Half-width",value:$s.spread,range:0...100,suffix:"°")
                Knob(name:"Elevation",value:$s.elevation,range:-80...80,suffix:"°")
                Button("Recenter") { s.angle = 0; s.elevation = 0; s.spread = 42 }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).frame(minHeight:380)
    }
}
struct OutputMeter: View {
    @ObservedObject var model: Studio
    var body:some View {
        TimelineView(.periodic(from:.now,by: model.mode == .idle ? 1 : 0.05)) { _ in
            let bins = model.space.map { $0.meter.values($0.stereo.sampleRate) } ?? [Float](repeating:0,count:56)
            Canvas { ctx,size in
                let step = size.width/CGFloat(bins.count)
                for (i,v) in bins.enumerated() {
                    let h = max(2,size.height*CGFloat(v)); let rect = CGRect(x:CGFloat(i)*step,y:size.height-h,width:step*0.68,height:h)
                    ctx.fill(Path(roundedRect:rect,cornerRadius:2),with:.color(Color.accentColor.opacity(0.35+0.65*Double(v))))
                }
            }
        }.frame(height:28).accessibilityLabel("Output spectrum")
    }
}
struct LimiterBar:View {
    @ObservedObject var m:Studio
    /// Full row when it fits, otherwise without the reduction bar and latency (the number stays).
    var body:some View { ViewThatFits(in:.horizontal) { row(compact:false); row(compact:true) } }
    func row(compact:Bool) -> some View {
        HStack(spacing:14) {
            Toggle("True-peak limiter",isOn:$m.state.limiter.enabled).toggleStyle(.checkbox).fixedSize()
                .help("Final safety stage: 8× oversampled true-peak detection with look-ahead, so inter-sample peaks can't clip your DAC")
            Stepper(value:$m.state.limiter.ceiling,in:LimiterSettings.ceilingRange,step:0.1) {
                Text("Ceiling \(m.state.limiter.ceiling.formatted(.number.precision(.fractionLength(1)))) dBTP").monospacedDigit()
            }.fixedSize().disabled(!m.state.limiter.enabled)
            Picker("Release",selection:$m.state.limiter.release) { ForEach([30.0,60,120,250,500],id:\.self) { Text("\(Int($0)) ms").tag($0) } }
                .fixedSize().disabled(!m.state.limiter.enabled)
            Spacer()
            TimelineView(.periodic(from:.now,by:m.mode == .idle ? 1 : 0.1)) { _ in
                let gr = m.space?.limiterKernel.reduction ?? 0
                HStack(spacing:6) {
                    Text("GR").foregroundStyle(.secondary)
                    if !compact { Capsule().fill(.quaternary).frame(width:70,height:5).overlay(alignment:.leading) {
                        Capsule().fill(gr > 0.05 ? Color.white : Color.gray).frame(width:70*CGFloat(min(1,gr/12)),height:5)
                    } }
                    Text(String(format:"%.1f dB",gr)).monospacedDigit().frame(width:50,alignment:.trailing)
                    if !compact, let k = m.space?.limiterKernel { Text(String(format:"%.1f ms",k.latencySeconds*1000)).monospacedDigit().foregroundStyle(.secondary) }
                }.accessibilityElement(children:.combine).accessibilityLabel("Limiter gain reduction \(String(format:"%.1f",gr)) decibels")
            }
        }.font(.callout).controlSize(.small)
    }
}
struct OutputView:View {
    @ObservedObject var m:Studio
    private func statistic(_ name:String,_ value:Double?,_ unit:String) -> some View {
        VStack { Text(name).font(.callout); Text(value.map { String(format:"%.1f",$0) } ?? "—").monospacedDigit(); Text(unit).font(.caption).foregroundStyle(.secondary) }.frame(maxWidth:.infinity)
    }
    @Binding var meter:Bool
    var body:some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:16) {
                Text("Output devices").font(.system(size:15,weight:.semibold))
                ForEach(Array(Set(m.outputs + [Taps.normalized(m.device)])).sorted(),id:\.self) { name in
                    HStack {
                        Image(systemName:"hifispeaker"); Text(name); Spacer()
                        if name == Taps.normalized(m.device) { Label("Current",systemImage:"checkmark") }
                    }.padding(.vertical,6)
                    Divider()
                }
                if meter && m.mode != .idle {OutputMeter(model:m)}
                Spacer()
            }.padding(16)
            Divider()
            Form {
            Section("Output") {
                LabeledContent("Device",value:m.device)
                LabeledContent("Processing",value:m.mode == .live ? "System audio" : m.mode == .preview ? "Preview" : "Off")
                Toggle("Show output spectrum",isOn:$meter)
            }
            if let engine = m.space {
                Section("Mixer output · resets on opening, restart or data loss") {
                    TimelineView(.periodic(from:.now,by:0.2)) { _ in
                        let value = engine.meter.levels.read(rate:engine.stereo.sampleRate)
                        LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:14) {
                            statistic("Momentary",value.momentary,"LUFS")
                            statistic("Short",value.short,"LUFS")
                            statistic("Integrated",value.integrated,"LUFS")
                            statistic("Range",value.range,"LU")
                            statistic("True peak",value.truePeak,"dBTP")
                            statistic("Crest",value.crest,"dB")
                        }
                    }.id(ObjectIdentifier(engine)).onAppear { engine.meter.levels.reset(); engine.meter.levels.enable(true) }
                        .onDisappear { engine.meter.levels.enable(false) }
                    Button("Reset loudness") { engine.meter.levels.reset() }
                }
            }
            Section {
                Toggle("True-peak limiter",isOn:$m.state.limiter.enabled)
                Stepper(value:$m.state.limiter.ceiling,in:LimiterSettings.ceilingRange,step:0.1) {
                    Text("Ceiling \(m.state.limiter.ceiling.formatted(.number.precision(.fractionLength(1)))) dBTP").monospacedDigit()
                }.disabled(!m.state.limiter.enabled)
                Picker("Release",selection:$m.state.limiter.release) { ForEach([30.0,60,120,250,500],id:\.self) { Text("\(Int($0)) ms").tag($0) } }.disabled(!m.state.limiter.enabled)
                TimelineView(.periodic(from:.now,by:m.mode == .idle ? 1 : 0.1)) { _ in
                    let gr = m.space?.limiterKernel.reduction ?? 0
                    LabeledContent("Gain reduction",value:String(format:"%.1f dB",gr)).monospacedDigit()
                }
                if let k = m.space?.limiterKernel { LabeledContent("Latency",value:String(format:"%.1f ms",k.latencySeconds*1000)).monospacedDigit() }
            } header: { Text("Safety limiter") } footer: { Text("Final safety stage: 8× oversampled true-peak detection with look-ahead.") }
            }.formStyle(.grouped).scrollContentBackground(.hidden).frame(width:346).background(ConsoleColor.side)
        }
    }
}
