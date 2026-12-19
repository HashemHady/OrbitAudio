import SwiftUI

#if !ORBIT_UI_HARNESS
@main struct Orbit:App {
    @StateObject var model = Studio()
    @Environment(\.openWindow) var openWindow
    var body:some Scene {
        Window("Orbit",id:"orbit") { Panel(m:model).onAppear { model.diagnose() }.onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)){ _ in model.stop() } }.defaultSize(width:1380,height:850).windowToolbarStyle(.unified)
        MenuBarExtra("Orbit Audio",systemImage:"waveform.circle") {
            Button("Show Orbit"){ openWindow(id:"orbit"); NSApp.activate(ignoringOtherApps:true) }
            Button(model.mode == .live ? "Bypass":"Process system audio"){ model.run(model.mode == .live ? .idle : .live) }
            Toggle("Spatial Audio",isOn:$model.state.spatial)
            Button("Quit Orbit"){ model.stop(); NSApp.terminate(nil) }
        }
    }
}
#endif
#if ORBIT_UI_HARNESS
struct WorkspaceProbe:NSViewRepresentable {
    let name:String
    final class Marker:NSView {
        var name = ""
        override func hitTest(_ point:NSPoint)->NSView? { nil }
    }
    func makeNSView(context:Context)->Marker { Marker(frame:.zero) }
    func updateNSView(_ view:Marker,context:Context) { view.name=name }
}
#endif
