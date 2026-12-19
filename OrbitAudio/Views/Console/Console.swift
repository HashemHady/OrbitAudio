import SwiftUI
import AVFoundation

struct ConsoleChain:View {
    @AppStorage("mixerShowSystem",store:defaults) private var showSystem=false
    @ObservedObject var m:Studio
    @Binding var tab:Workspace?
    let order:[Workspace]
    let presentation:Presentation
    @State private var limiterOpen=false
    private var nodes:[Workspace] {
        let chain:[Workspace] = [.mixer,.equalizer,.enhance,.space,.output]
        return chain.filter { order.contains($0) && (presentation == .expert || !$0.isAdvanced) }
    }
    private func subtitle(_ w:Workspace)->String {
        switch w {
        case .mixer:
            let count = m.mixerIDs(showSystem:showSystem).count
            return count == 1 ? "1 app" : "\(count) apps"
        case .equalizer: return m.state.eq.enabled ? m.state.eq.left.mode.rawValue + (m.state.eq.phase == .minimum ? ", minimum" : ", linear") : "Bypassed"
        case .space: return m.state.spatial ? (rooms.indices.contains(m.state.room) ? rooms[m.state.room] : "Room") + ", \(Int(m.state.mix))%" : "Bypassed"
        case .output: return m.device
        case .enhance: return m.state.usesFFT ? "Spectral dynamics" : "Tone and image"
        default: return w.title
        }
    }
    private func power(_ w:Workspace)->Binding<Bool>? {
        switch w { case .space:return $m.state.spatial; case .equalizer:return $m.state.eq.enabled; default:return nil }
    }
    private func node(_ title:String,_ icon:String,_ detail:String,_ current:Bool,_ on:Binding<Bool>?,_ action:@escaping ()->Void)->some View {
        HStack(spacing:0) {
            Button(action:action) {
                VStack(alignment:.leading,spacing:4) {
                    Label { Text(title) } icon: { Image(systemName:icon).foregroundStyle(current ? ConsoleColor.mint : Color.primary) }.font(.system(size:13,weight:.semibold))
                    ViewThatFits(in:.horizontal) {
                        Text(detail).fixedSize()
                        Text(String(detail.prefix(while:{$0 != ","})))
                    }.font(.system(size:12)).monospacedDigit().foregroundStyle(.secondary)
                }.lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).padding(.leading,10).frame(height:56).contentShape(Rectangle())
            }.buttonStyle(.plain).help(title+": "+detail).accessibilityAddTraits(current ? .isSelected : [])
            if let on {
                Button { on.wrappedValue.toggle() } label: { Image(systemName:"power").foregroundStyle(on.wrappedValue ? ConsoleColor.mint : Color.secondary).frame(width:26,height:28) }.buttonStyle(.plain).help((on.wrappedValue ? "Bypass " : "Enable ")+title)
            }
        }.padding(.trailing,5).opacity(on?.wrappedValue == false ? 0.62 : 1)
        .background(ConsoleColor.side,in:RoundedRectangle(cornerRadius:9))
        .overlay(RoundedRectangle(cornerRadius:9).stroke(current ? ConsoleColor.mint.opacity(0.85) : Color.white.opacity(0.13)))
    }
    private var wire:some View { Rectangle().fill(Color.accentColor.opacity(0.38)).frame(width:14,height:1) }
    var body:some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:0) {
                ForEach(nodes) { w in
                    if w != nodes.first { wire }
                    if w == .output {
                        node("Limiter","waveform.path",m.state.limiter.enabled ? String(format:"%.1f dBTP",m.state.limiter.ceiling) : "Bypassed",limiterOpen,$m.state.limiter.enabled) { limiterOpen.toggle() }
                            .popover(isPresented:$limiterOpen) { ConsoleLimiter(m:m).frame(width:220).padding().grayscale(1) }
                        wire
                    }
                    node(w == .mixer ? "Apps" : w.title,w.symbol,subtitle(w),w == tab,power(w)) {tab=w}
                }
                if presentation == .simple && order.contains(where:{$0.isAdvanced}) {
                    wire
                    Menu(tab?.isAdvanced == true ? tab!.title : "More") { ForEach(order.filter(\.isAdvanced)) { w in Button(w.title){tab=w} } }.frame(width:106)
                }
            }.padding(.horizontal,16).frame(height:80).containerRelativeFrame(.horizontal) { width,_ in max(width,CGFloat(nodes.count)*134+155) }
        }.frame(height:80)
    }
}

private struct ConsoleLimiter:View {
    @ObservedObject var m:Studio
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Toggle("True-peak limiter",isOn:$m.state.limiter.enabled).toggleStyle(.switch).frame(maxWidth:.infinity,alignment:.leading)
            Stepper(value:$m.state.limiter.ceiling,in:LimiterSettings.ceilingRange,step:0.1) {
                HStack { Text("Ceiling"); Spacer(); Text(String(format:"%.1f dBTP",m.state.limiter.ceiling)) }
            }.disabled(!m.state.limiter.enabled)
            Picker("Release",selection:$m.state.limiter.release) { ForEach([30.0,60,120,250,500],id:\.self) { Text("\(Int($0)) ms").tag($0) } }.disabled(!m.state.limiter.enabled)
            if let k=m.space?.limiterKernel { LabeledContent("Latency",value:String(format:"%.1f ms",k.latencySeconds*1000)).foregroundStyle(.secondary) }
        }.controlSize(.small).monospacedDigit().tint(.gray)
    }
}
struct ConsoleMaster:View {
    @ObservedObject var m:Studio
    let meter:Bool, expert:Bool
    private func bar(_ value:Double,_ reduction:Bool=false)->some View {
        GeometryReader { g in
            ZStack(alignment:reduction ? .top : .bottom) {
                Rectangle().fill(.black.opacity(0.38))
                Rectangle().fill(reduction ? Color.secondary : value > 1 ? .white : Color(white:0.8)).frame(height:g.size.height*min(1,max(0,value)))
                Canvas { ctx,size in
                    for i in 1..<20 {
                        let y = size.height * CGFloat(i) / 20
                        ctx.fill(Path(CGRect(x:0,y:y,width:size.width,height:1)),with:.color(.black.opacity(i % 4 == 0 ? 0.56 : 0.25)))
                    }
                }.allowsHitTesting(false)
                if !reduction && value > 0 && value <= 1 {
                    Rectangle().fill(ConsoleColor.mint).frame(height:3)
                        .offset(y:-max(0,g.size.height*value-3))
                }
                if !reduction && value > 1 {
                    VStack { Image(systemName:"exclamationmark.triangle.fill").font(.system(size:12)).foregroundStyle(.black).accessibilityLabel("Clipping"); Spacer() }.padding(.top,3)
                }
            }.clipShape(RoundedRectangle(cornerRadius:3))
        }.frame(width:16)
    }
    private var levels:some View {
        TimelineView(.periodic(from:.now,by:m.mode == .idle ? 1 : 0.05)) { _ in
            let peaks=m.space?.meter.consolePeaks ?? (0,0)
            let gr=Double(m.space?.limiterKernel.reduction ?? 0)
            let l=20*log10(max(0.000001,Double(peaks.0))), r=20*log10(max(0.000001,Double(peaks.1)))
            VStack(spacing:6) {
                HStack(spacing:10) {
                    VStack { ForEach([0,-12,-24,-36,-48,-60],id:\.self){ db in if db != 0 { Spacer(minLength:0) }; Text("\(db)") } }.foregroundStyle(.secondary)
                    bar(1+l/60); bar(1+r/60); Spacer().frame(width:2); bar(gr/12,true)
                    VStack {Text("0");Spacer();Text("6");Spacer();Text("12")}.foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity)
                HStack { Text(l < -60 ? "L  −∞" : String(format:"L  %.1f",l)); Spacer(); Text(r < -60 ? "R  −∞" : String(format:"R  %.1f",r)); Spacer(); Text(String(format:"GR  %.1f",gr)) }
            }.font(.system(size:11)).monospacedDigit().accessibilityElement(children:.combine)
        }
    }
    var body:some View {
        GeometryReader { g in
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    HStack { Text("Master").font(.system(size:15,weight:.semibold)); Spacer(); Text("\(Int((m.state.volume*100).rounded()))%").font(.system(size:20,weight:.semibold)).monospacedDigit() }
                    Slider(value:$m.state.volume,in:0...2).accessibilityLabel("Volume").onTapGesture(count:2){m.state.volume=1}
                    levels.frame(minHeight:110,maxHeight:.infinity)
                    if meter && m.mode != .idle { OutputMeter(model:m) }
                    Divider()
                    HStack { Text("Balance"); Slider(value:$m.state.balance,in:-1...1).accessibilityLabel("Balance").onTapGesture(count:2){m.state.balance=0}; Text(abs(m.state.balance)<0.005 ? "C" : String(format:"%+.0f",m.state.balance*100)).frame(width:34,alignment:.trailing) }
                    Toggle("Mono",isOn:$m.state.mono).toggleStyle(.switch).tint(.gray)
                    if expert { Divider(); ConsoleLimiter(m:m) }
                }.controlSize(.small).padding(14).frame(minHeight:g.size.height,alignment:.top)
            }
        }.frame(width:204).background(ConsoleColor.strip)
    }
}
private extension Studio {
    func mixerIDs(showSystem:Bool) -> Set<String> {
        AppIdentity.mixerIDs(Set(apps).union(state.levels.keys).union(state.appEQ.keys),showSystem:showSystem)
    }
}
struct ConsoleMixer:View {
    @AppStorage("mixerShowSystem",store:defaults) private var showSystem=false
    @ObservedObject var m:Studio
    @State private var prior=[String:Float]()
    var body:some View {
        let ids=m.mixerIDs(showSystem:showSystem).sorted { AppIdentity.info($0).name.localizedCaseInsensitiveCompare(AppIdentity.info($1).name) == .orderedAscending }
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("Application volume").font(.system(size:15,weight:.semibold))
                Spacer()
                Toggle("Show system apps",isOn:$showSystem).toggleStyle(.switch).controlSize(.small).tint(.gray)
                    .help("Include macOS services without changing their volume or EQ.")
            }
            if ids.isEmpty { Text("No visible audio sources.").foregroundStyle(.secondary) }
            ScrollView(.horizontal) {
                HStack(spacing:0) { ForEach(ids,id:\.self) { id in channel(id); Divider() } }.frame(minHeight:350)
            }
            Text("App EQ copies a static minimum-phase curve before summing. Master processing follows. Maximum four app curves.").foregroundStyle(.secondary)
        }.padding(16)
    }
    private func channel(_ id:String)->some View {
        let app=AppIdentity.info(id)
        let gain=Binding<Double>(get:{Double(self.m.state.levels[id] ?? 1)*100},set:{self.m.state.levels[id]=Float($0/100)})
        return VStack(spacing:12) {
            Image(nsImage:app.icon).resizable().grayscale(1).frame(width:36,height:36)
            Text(app.name).fontWeight(.medium).lineLimit(2).frame(height:34).help(id)
            Menu(m.state.appEQ[id] == nil ? "App EQ" : "EQ active") {
                Button("No app EQ") { m.state.appEQ[id]=nil }
                ForEach(m.saved.keys.sorted(),id:\.self) { n in Button(n){m.state.appEQ[id]=m.saved[n]?.eq} }
            }
            VerticalFader(value:gain,range:0...200,tint:.secondary,reset:100).frame(width:48).frame(minHeight:140).accessibilityLabel(app.name+" volume percent")
            Text("\(Int(gain.wrappedValue.rounded()))%").font(.system(size:15,weight:.medium)).monospacedDigit()
            HStack {
                Button(gain.wrappedValue == 0 ? "Unmute" : "Mute") { if gain.wrappedValue == 0 {m.state.levels[id]=prior[id] ?? 1} else {prior[id]=m.state.levels[id] ?? 1; m.state.levels[id]=0} }
                Button("Reset"){m.state.levels[id]=nil;m.state.appEQ[id]=nil;prior[id]=nil}
            }
        }.controlSize(.small).padding(12).frame(width:144)
    }
}