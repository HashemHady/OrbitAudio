import SwiftUI

struct Panel:View {
    @ObservedObject var m:Studio
    /// Workspaces whose feature exists; the sidebar only ever lists these.
    var landed = Workspace.landed
    @State var tab:Workspace? = .equalizer
    @State var name = ""
    @State var rule = ""
    @AppStorage("layout",store:defaults) var layout = WorkspaceNav.defaultLayout
    @AppStorage("hiddenTabs",store:defaults) var hiddenTabs = ""
    @AppStorage("consoleSidebar",store:defaults) var showSidebar = false
    @AppStorage("meter",store:defaults) var meter = true
    /// View only: both presentations read and write the same `Studio.state`, so switching never changes the render.
    @AppStorage("presentation",store:defaults) var presentationName = Presentation.expert.rawValue
    var presentation:Presentation { Presentation(rawValue:presentationName) ?? .expert }
    var order:[Workspace] { WorkspaceNav.order(layout:layout,hidden:hiddenTabs,landed:landed) }
    var body:some View {
        VStack(spacing:0) {
            ConsoleChain(m:m,tab:$tab,order:order,presentation:presentation)
            Divider()
            HStack(spacing:0) {
                if showSidebar {
                    WorkspaceSidebar(order:order,selection:$tab,presentation:presentation).frame(width:160).grayscale(1)
                    Divider()
                }
                GeometryReader { geo in
                    if tab == .enhance {
                        EnhanceView(m:m).frame(width:geo.size.width,height:geo.size.height)
                    } else {
                        ScrollView([.horizontal,.vertical]) {
                            content(compact:geo.size.width < 930).frame(width:max(geo.size.width,tab == .equalizer ? 660 : 760))
                                .frame(minHeight:max(geo.size.height,tab == .equalizer ? 580 : 470),alignment:.topLeading)
                        }
                    }
                }.id(tab).grayscale(tab == .equalizer ? 0 : 1)
                Divider()
                ConsoleMaster(m:m,meter:meter,expert:presentation == .expert)
            }
            if !m.error.isEmpty { Label(m.error,systemImage:"exclamationmark.triangle.fill").foregroundStyle(.white).textSelection(.enabled).padding(8) }
            else if m.device.localizedCaseInsensitiveContains("eqMac") { Text("Quit eqMac before processing system audio. Preview works now.").padding(8) }
        }.background(ConsoleColor.work).preferredColorScheme(.dark).navigationTitle("Orbit")
        .toolbar { consoleToolbar }
        #if ORBIT_UI_HARNESS
        .background(WorkspaceProbe(name:tab?.title ?? ""))
        #endif
        .background(WorkspaceShortcuts(items:WorkspaceNav.shortcutOrder(order,presentation:presentation),select:{ tab = $0 },togglePresentation:{ presentationName = (presentation == .simple ? Presentation.expert : .simple).rawValue }))
        .tint(ConsoleColor.active).accentColor(ConsoleColor.active)
        .frame(minWidth:WorkspaceNav.minimumSize.width,minHeight:WorkspaceNav.minimumSize.height)
        .onAppear { tab = WorkspaceNav.reconcile(tab,in:order) }
        .onChange(of:order) { _,new in tab = WorkspaceNav.reconcile(tab,in:new) }
        // T11: any of these ends an audition (solo/sweep/delta/dry) even without a mouse-up.
        .onChange(of:tab) { _,_ in m.releaseAudition() }
        .onChange(of:m.device) { _,_ in m.releaseAudition() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didResignActiveNotification)) { _ in m.releaseAudition() }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didResignKeyNotification)) { _ in m.releaseAudition() }
    }
    var viewMenu:some View {
        Menu("View",systemImage:"slider.horizontal.3") {
            Picker("Presentation",selection:$presentationName){ ForEach(Presentation.allCases,id:\.rawValue){ Text($0.rawValue).tag($0.rawValue) } }
            Toggle("Show Spectrum",isOn:$meter)
            Toggle("Workspace sidebar",isOn:$showSidebar).keyboardShortcut("s",modifiers:[.command,.control])
            Divider()
            ForEach(Workspace.allCases.filter { landed.contains($0) }) { item in
                Toggle(item.title,isOn:Binding(get:{!WorkspaceNav.hiddenSet(hiddenTabs).contains(item.rawValue)},set:{ on in
                    hiddenTabs = WorkspaceNav.toggled(item,visible:on,hidden:hiddenTabs,layout:layout,landed:landed)
                }))
            }
            Divider()
            Button("Move Current Section First"){ if let tab { layout = ([tab.rawValue]+layout.components(separatedBy:WorkspaceNav.separator).filter{$0 != tab.rawValue}).joined(separator:WorkspaceNav.separator) } }
            Button("Reset Layout"){ showSidebar=false; hiddenTabs = ""; layout = WorkspaceNav.defaultLayout }
        }
    }
    @ToolbarContentBuilder var consoleToolbar:some ToolbarContent {
        ToolbarItem(placement:.automatic) {
            Menu {
                ForEach(m.saved.keys.sorted(),id:\.self) { n in Button(n) { if let v=m.saved[n] { m.state=v } } }
                Divider()
                Toggle("Pin current settings",isOn:$m.pin)
                if order.contains(.profiles) { Button("Manage profiles…") { tab = .profiles } }
            } label: { Text(m.saved.keys.sorted().first(where:{m.saved[$0] == m.state}) ?? "Custom").lineLimit(1).truncationMode(.middle) }.frame(width:138).help("Current profile")
        }
        ToolbarSpacer(.flexible)
        ToolbarItem(placement:.primaryAction) {
            HStack(spacing:10) {
            ForEach([Workspace.analyze,.profiles].filter {order.contains($0)}) { w in
                Button { tab=w } label: { Label { Text(w.title) } icon: { Image(systemName:w.symbol).foregroundStyle(tab == w ? ConsoleColor.mint : Color.primary) }.padding(6).background(tab == w ? ConsoleColor.raised : Color.clear,in:RoundedRectangle(cornerRadius:6)) }.buttonStyle(.plain)
            }
            viewMenu.fixedSize().tint(.secondary)
            Divider().frame(height:18)
            Button { m.run(m.mode == .preview ? .idle : .preview) } label: { Image(systemName:m.mode == .preview ? "stop.fill":"play.fill").frame(width:24,height:24) }.buttonStyle(.plain).help(m.mode == .preview ? "Stop preview":"Preview").keyboardShortcut("p")
            Button { m.run(m.mode == .live || m.recovering ? .idle : .live) } label: {
                Label { Text(m.recovering ? "Reconnecting" : "Processing") } icon: {
                    Image(systemName:"power").foregroundStyle(m.mode == .live && !m.recovering ? ConsoleColor.mint : Color.secondary)
                }.fontWeight(.medium).padding(.horizontal,12).frame(height:28)
                    .background(m.mode == .live ? ConsoleColor.raised : ConsoleColor.side,in:RoundedRectangle(cornerRadius:7))
            }.buttonStyle(.plain).accessibilityValue(m.mode == .live ? "On" : "Off").keyboardShortcut("l").help(m.mode == .live ? "Stop processing":"Process system audio")
            }.labelStyle(.titleAndIcon).fixedSize().padding(.trailing,8)
        }.sharedBackgroundVisibility(.hidden)
    }
    @ViewBuilder func content(compact:Bool) -> some View {
        switch tab ?? .space {
        case .space: FieldView(s:$m.state)
        case .equalizer: EqualizerView(state:$m.state.eq, compact:compact, sampleRate:m.space?.stereo.sampleRate ?? (m.taps.rate > 0 ? m.taps.rate : 48_000), session:m.eqSession, dynamicReadout:{ [weak m] id, channel in m?.space?.feed.dynamics.readout(id, channel: m?.state.eq.separated == true ? channel : nil) }, live:{ m.state.eq }, analyzer:m.space?.analyzer, audition:m.space?.feed.audition, monitorDetector:m.space.map { space in { id,side in space.feed.dynamics.listen(id,side:side) } })
        case .analyze: AnalyzeWorkspace(m:m)
        case .output: OutputView(m:m,meter:$meter)
        case .mixer: ConsoleMixer(m:m)
        case .profiles:
            HStack(spacing:0) {
                Form {
                    LibraryPanel(m:m)
                    ReferencePanel(m:m)
                }.formStyle(.grouped).scrollContentBackground(.hidden)
                Divider()
                Form {
                Section("Save current settings") {
                    HStack {TextField("Name",text:$name,prompt:Text("Preset name")); Button("Save"){m.saveScene(name); name = ""}.disabled(name.isEmpty); Button("Reset Controls"){m.state = SceneState()} }
                    Text("Switch automatically when").font(.callout).foregroundStyle(.secondary)
                    Picker("Switch automatically when",selection:$rule){ Text("Current output (\(Taps.normalized(m.device)))").tag(""); ForEach(m.outputs,id:\.self){ Text($0+" is the output").tag("device:"+$0) }; ForEach(m.apps,id:\.self){Text(AppIdentity.info($0).name+" plays").tag("app:"+$0)} }.labelsHidden().frame(maxWidth:.infinity)
                }
                Section {
                    ForEach(m.saved.keys.sorted(),id:\.self) { n in
                        VStack(alignment:.leading,spacing:6) { Text(n).bold().lineLimit(2).help(n); HStack { Button("Recall"){ if let v = m.saved[n]{m.state = v} }; Button("Assign Trigger"){ m.rules[rule.isEmpty ? "device:"+Taps.normalized(m.device) : rule] = n; m.activeRule = "" }; Button("Delete",role:.destructive){m.saved[n] = nil; m.library[n] = nil; m.rules = m.rules.filter{$0.value != n}} } }
                    }
                } header: { Text("Saved presets") } footer: { Text("When a trigger no longer applies (for example you unplug the output), Orbit returns to a flat sound.") }
                if !m.rules.isEmpty { Section("Triggers") { ForEach(m.rules.keys.sorted(),id:\.self){k in HStack {Text(k.replacingOccurrences(of:"device:",with:"Output: ").replacingOccurrences(of:"app:",with:"App: ")+" → "+(m.rules[k] ?? "")); Spacer(); Button("Remove"){m.rules[k] = nil; m.activeRule = ""}}} } }
                }.formStyle(.grouped).scrollContentBackground(.hidden).frame(width:380).background(ConsoleColor.side)
            }
        case .enhance: EmptyView() // Mounted above with a bounded viewport for independent lanes.
        }
    }
}
