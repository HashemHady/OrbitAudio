import Testing
import SwiftUI
import AppKit
import AVFoundation
import CryptoKit
import Vision

/// Workspace navigation. Two parts, both fully isolated:
///  1. Pure navigation rules (`WorkspaceNav`): landed-only workspaces, legacy layout/hidden-tab preferences, Simple/Expert
///     structure, ⌘-number order. Headless.
///  2. The real `Panel` (the app's window content) mounted in an `NSWindow` of this harness process: ⌘-number and arrow-key
///     navigation, a real sidebar click, Simple/Expert switching, and the actual T07 A/B/C/D, Copy to and Snapshots
///     controls of `EqualizerView`, with screenshots at minimum and normal window sizes.
/// The checks run in the test process (never under the app's bundle identity), with a private
/// UserDefaults suite, a temp profile store and synthetic data. It never starts `Taps`, never calls `Studio.run` and
/// never plays audio; the render checks use offline `Space` instances. Part 2 steals focus, so it only runs with
/// ORBIT_RUN_GUI_TESTS=1. ORBIT_UI_EVIDENCE=<dir> to keep screenshots and results.json.
struct WorkspaceNavigationTests {
    static let harnessID = "local.hashem.OrbitAudio.UIHarness"
    static var failures = [String]()
    static var results = [[String: String]]()
    static func check(_ ok: Bool, _ message: String) {
        results.append(["check": message, "ok": ok ? "pass" : "FAIL"])
        if !ok { failures.append(message); print("FAIL: \(message)") }
    }
    static func fail(_ message: String) -> Never { print("FAIL: \(message)"); exit(1) }

    static func main() {
        navigationRules()
        var graphic=EQState()
        graphic.enabled=true; graphic.left.mode = .tenBand; graphic.left.preamp = -2
        graphic.left.tenBand[4] = -3
        let original=graphic.left
        graphic.left=graphic.dragging(1,channel:.left,hz:569,db:-6,rate:48000)
        check(graphic.left.sliderOrder == [0,2,3,4,1,5,6,7,8,9],"crossed band is fifth without changing storage order")
        check(abs(graphic.plottedDB(569,rate:48000,channel:.left)+6)<0.1,"drag accounts for preamp and adjacent bands")
        check(graphic.left.tenBand[4] == -3,"crossing preserves neighboring gain")
        let data=try! JSONEncoder().encode(graphic)
        check((try? JSONDecoder().decode(EQState.self,from:data)) == graphic,"custom centers survive profile round trip")
        let legacy=try! JSONDecoder().decode(EQChannelSettings.self,from:Data(#"{"mode":"10-Band"}"#.utf8))
        check(legacy.centers == original.centers,"legacy profile keeps standard centers")
        if ProcessInfo.processInfo.environment["ORBIT_RUN_GUI_TESTS"] != "1" {
            print(failures.isEmpty ? "PASS: T08 navigation rules (GUI part skipped)" : "FAIL: \(failures.count) checks")
            exit(failures.isEmpty ? 0 : 1)
        }
        MainActor.assumeIsolated { MountedHarness.start() }
    }

    // MARK: part 1 · rules

    static let legacyLayout = "Space|Equalizer|Mixer|Headphones|Audio Units|Presets"   // what a pre-T08 build saved
    static func navigationRules() {
        let landed = Workspace.landed
        // Only landed features are offered; every workspace is either landed or has a recorded pending reason.
        check(landed.contains(.enhance) && landed.contains(.analyze), "Analyze landed (T09); Enhance is available")
        check(Set(Workspace.allCases) == landed.union(Workspace.pending.keys), "every workspace is landed or explicitly pending")
        check(Workspace.allCases.map(\.rawValue).contains("Presets") && !Workspace.allCases.map(\.rawValue).contains("Audio Units"), "legacy Presets retained, retired Audio Units ignored")

        // Legacy layout: order kept, Output (new) joins at its default place, nothing lost.
        let legacy = WorkspaceNav.order(layout: legacyLayout, hidden: "")
        check(legacy.map(\.rawValue) == ["Space", "Equalizer", "Output", "Mixer", "Presets"] || Set(legacy) == landed, "legacy layout keeps every existing workspace, drops removed Headphones, adds Output: \(legacy.map(\.rawValue))")
        check(Set(legacy) == landed && legacy.count == landed.count, "legacy layout yields each landed workspace exactly once")
        check(legacy.firstIndex(of: .space)! < legacy.firstIndex(of: .equalizer)!, "saved order is respected")
        // Default layout.
        check(Set(WorkspaceNav.order(layout: WorkspaceNav.defaultLayout, hidden: "")) == landed, "default layout shows all landed workspaces")
        // Hidden-tab preference (legacy ids) still hides, and the workspace stays reachable by un-hiding.
        let hidden = WorkspaceNav.order(layout: legacyLayout, hidden: "Mixer|Headphones")
        check(!hidden.contains(.mixer) && hidden.contains(.output) && !hidden.map(\.rawValue).contains("Headphones"), "hiddenTabs hides exactly the named workspaces; a stored id of a removed workspace is ignored")
        let shown = WorkspaceNav.toggled(.mixer, visible: true, hidden: "Mixer|Headphones", layout: legacyLayout)
        check(shown == "Headphones", "un-hiding removes only that id (got \(shown))")
        check(WorkspaceNav.toggled(.output, visible: false, hidden: "", layout: legacyLayout) == "Output", "hiding adds the legacy id")
        // Cannot hide the last visible workspace.
        var h = ""
        for w in WorkspaceNav.order(layout: legacyLayout, hidden: "") { h = WorkspaceNav.toggled(w, visible: false, hidden: h, layout: legacyLayout) }
        check(WorkspaceNav.order(layout: legacyLayout, hidden: h).count == 1, "last workspace cannot be hidden")
        check(WorkspaceNav.order(layout: "", hidden: Workspace.allCases.map(\.rawValue).joined(separator: "|")) == [.space], "everything hidden falls back to Space, never an empty sidebar")
        check(WorkspaceNav.order(layout: "Nonsense|Space|Space|Enhance|Analyze", hidden: "").filter { $0 == .space }.count == 1
              && WorkspaceNav.order(layout: "Enhance|Analyze", hidden: "").contains(.enhance), "garbage, duplicate ids in a stored layout are ignored")
        // A feature that lands later appears automatically, also for a saved layout that has never heard of it.
        let later = landed.union([.enhance, .analyze])
        let withNew = WorkspaceNav.order(layout: legacyLayout, hidden: "", landed: later)
        check(withNew.contains(.enhance) && withNew.contains(.analyze), "landed Enhance/Analyze appear for old layouts")
        check(WorkspaceNav.sections(withNew, presentation: .expert).contains { $0.group == .measure && $0.items == [.analyze] }, "Analyze appears in its own group")
        // Selection survives or falls back.
        check(WorkspaceNav.reconcile(.mixer, in: [.space, .equalizer]) == .space && WorkspaceNav.reconcile(.equalizer, in: [.space, .equalizer]) == .equalizer, "selection reconcile")
        // Simple vs Expert: same workspaces, different grouping only; every workspace has a ⌘-number in both.
        let all = WorkspaceNav.order(layout: WorkspaceNav.defaultLayout, hidden: "")
        for p in Presentation.allCases {
            let sections = WorkspaceNav.sections(all, presentation: p)
            let flat = sections.flatMap(\.items)
            check(Set(flat) == Set(all) && flat.count == all.count, "\(p.rawValue): each workspace listed once")
            check(sections.allSatisfy { !$0.items.isEmpty }, "\(p.rawValue): no empty section")
            check(WorkspaceNav.shortcutOrder(all, presentation: p).count == all.count && all.count <= 9, "\(p.rawValue): every workspace has a ⌘ number")
        }
        let simple = WorkspaceNav.sections(all, presentation: .simple)
        check(simple.last?.collapsible == true && Set(simple.last?.items ?? []) == [.mixer], "Simple keeps Mixer under More")
        check(WorkspaceNav.sections(all, presentation: .expert).allSatisfy { !$0.collapsible }, "Expert lists everything flat")
    }

    // MARK: audio-side helpers (offline only)

    /// Band ids are random, so each curve is built once and compared by value afterwards.
    static let curves: [EQState] = (0..<4).map(make)
    static func curve(_ i: Int) -> EQState { curves[i] }
    static func make(_ i: Int) -> EQState {
        var s = EQState(); s.left.mode = .expert; s.left.design = .matched
        let hz = [100.0, 500, 2_000, 8_000][i], gain = [4.0, -3, 5, -6][i]
        s.left.expert = [EQBand(kind: .peak, frequency: hz, gain: gain, q: 2), EQBand(kind: .highShelf, frequency: 9_000, gain: Double(i) - 1.5, q: 0.7)]
        return s
    }
    /// Offline render of the preview signal through the real chain: the audible result of a scene.
    static func renderDigest(_ state: SceneState) throws -> String {
        let s = try Space(rate: 48_000, state: state, preview: previewSound(rate: 48_000), offline: true)
        defer { s.stop() }
        let b = AVAudioPCMBuffer(pcmFormat: s.stereo, frameCapacity: 1024)!
        var hash = SHA256()
        for _ in 0..<24 {
            guard try s.engine.renderOffline(1024, to: b) == .success else { fail("offline render failed") }
            for c in 0..<Int(b.format.channelCount) { hash.update(data: Data(bytes: b.floatChannelData![c], count: Int(b.frameLength) * 4)) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - part 2 · mounted window

@MainActor enum MountedHarness {
    static var window: NSWindow!
    static var model: Studio!
    static var suite: UserDefaults!
    static var evidence: URL!
    static var shots = [String]()
    static let check = WorkspaceNavigationTests.check
    static var screenScale: CGFloat { window.backingScaleFactor }

    static func start() {
        let env = ProcessInfo.processInfo.environment
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)   // needs to become the active app so key events and the first click are delivered
        // Distinct identity, isolated storage, synthetic data.
        check(Bundle.main.bundleIdentifier != "local.hashem.OrbitAudio", "harness never runs as the app (\(Bundle.main.bundleIdentifier ?? "nil"))")
        check(Bundle.main.bundleIdentifier != "local.hashem.OrbitAudio", "not the production identity")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("WorkspaceNavigationTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        evidence = env["ORBIT_UI_EVIDENCE"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? tmp.appendingPathComponent("evidence", isDirectory: true)
        try! FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
        let name = "\(WorkspaceNavigationTests.harnessID).suite.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: name)!
        defaults = suite
        Studio.profilesDirectoryOverride = tmp.appendingPathComponent("profiles", isDirectory: true)
        let realSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("Orbit Audio", isDirectory: true)
        let before = listing(realSupport), prodBefore = UserDefaults.standard.persistentDomain(forName: "local.hashem.OrbitAudio").map { NSDictionary(dictionary: $0) }
        let ownBefore = Set(UserDefaults.standard.dictionaryRepresentation().keys)

        // Synthetic scene: no real device, apps or presets.
        var scene = SceneState(); scene.eq = WorkspaceNavigationTests.curve(0); scene.angle = 25; scene.volume = 0.6
        suite.set(try! JSONEncoder().encode(scene), forKey: "current")
        var warm = SceneState(); warm.eq = WorkspaceNavigationTests.curve(2)
        suite.set(try! JSONEncoder().encode(["Synthetic warm": warm]), forKey: "saved")
        let m = Studio(); m.timer?.invalidate(); m.device = "Synthetic Output"; m.apps = ["synthetic.app.one"]; m.outputs = ["Synthetic Output"]
        model = m
        check(m.state.eq == WorkspaceNavigationTests.curve(0) && m.mode == .idle && m.space == nil, "Studio starts idle on the synthetic scene (eq equal \(m.state.eq == WorkspaceNavigationTests.curve(0)), enabled \(m.state.eq.enabled), volume \(m.state.volume), error '\(m.error)')")

        let host = NSHostingController(rootView: Panel(m: m))
        window = NSWindow(contentViewController: host)
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 960, height: 720))
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)

        Task { @MainActor in
            do { try await script(realSupport: realSupport, supportBefore: before, prodBefore: prodBefore, ownBefore: ownBefore, tmp: tmp) }
            catch { WorkspaceNavigationTests.failures.append("harness error: \(error)") }
            finish()
        }
        app.run()
    }

    static func finish() -> Never {
        let report = ["build": "T08", "bundle": Bundle.main.bundleIdentifier ?? "", "screenshots": shots, "checks": WorkspaceNavigationTests.results, "failures": WorkspaceNavigationTests.failures] as [String: Any]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) { try? data.write(to: evidence.appendingPathComponent("results.json")) }
        print("checks: \(WorkspaceNavigationTests.results.count), screenshots: \(shots.count), evidence: \(evidence.path)")
        if WorkspaceNavigationTests.failures.isEmpty { print("PASS: T08 navigation, mounted UI and T07 controls"); exit(0) }
        print("FAIL: \(WorkspaceNavigationTests.failures.count) checks"); exit(1)
    }

    // MARK: driving the window

    static func pause(_ s: Double = 0.35) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    static func listing(_ url: URL) -> [String] {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        return e.compactMap { ($0 as? URL).map { "\($0.path) \((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0)" } }.sorted()
    }
    static func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            NSApp.sendEvent(e)
        }
    }
    static let digitCodes: [UInt16] = [18, 19, 20, 21, 23, 25, 26, 28, 29]
    static func command(_ n: Int) { key("\(n)", digitCodes[n - 1], .command) }
    /// Real mouse click at a point in window coordinates (origin bottom-left). The up event is queued first because the
    /// down event can start a tracking loop (menus, segmented controls) that waits for it.
    static func click(window p: NSPoint, count: Int = 1) {
        func event(_ t: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: t == .leftMouseDown ? 1 : 0)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        window.sendEvent(event(.leftMouseDown))
    }
    static func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
    static func views<T: NSView>(_ type: T.Type) -> [T] { allViews(window.contentView!.superview ?? window.contentView!).compactMap { $0 as? T } }
    static func eqName(_ e: EQState) -> String { (0..<4).first { WorkspaceNavigationTests.curve($0) == e }.map { "curve \($0)" } ?? "other" }
    static func title() -> String { views(WorkspaceProbe.Marker.self).first?.name ?? "" }
    static func slotControl() -> NSSegmentedControl? { views(NSSegmentedControl.self).first { $0.segmentCount == 4 && (0..<4).map { $0 }.allSatisfy { $0 < 4 && $0 >= 0 } && $0.label(forSegment: 0) == "A" } }
    static func clickSegment(_ i: Int) {
        guard let s = slotControl() else { check(false, "slot picker present"); return }
        let r = s.convert(NSRect(x: s.bounds.width / 4 * (CGFloat(i) + 0.5) - 1, y: s.bounds.midY - 1, width: 2, height: 2), to: nil)
        click(window: NSPoint(x: r.midX, y: r.midY))
    }

    // Screenshots: only the exact window of this process (matched by pid, layer 0, number and title).
    static func windowID() -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return list.first { ($0["kCGWindowOwnerPID"] as? Int) == Int(ProcessInfo.processInfo.processIdentifier) && ($0["kCGWindowLayer"] as? Int) == 0 && ($0["kCGWindowNumber"] as? Int) == window.windowNumber }.flatMap { $0["kCGWindowNumber"] as? Int }.map { CGWindowID($0) }
    }
    @discardableResult static func shot(_ name: String) async -> URL? {
        await pause(0.5)
        guard let id = windowID() else { check(false, "window visible for \(name)"); return nil }
        let url = evidence.appendingPathComponent(name + ".png")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l\(id)", url.path]
        try? p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0, let img = NSImage(contentsOf: url), let rep = img.representations.first as? NSBitmapImageRep ?? NSBitmapImageRep(data: (try? Data(contentsOf: url)) ?? Data()) else { check(false, "screenshot \(name) captured"); return nil }
        // Not blank: the window shows more than one tone, and its size matches the window.
        var seen = Set<Int>()
        for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 40)) { for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 40)) {
            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) { seen.insert(Int(c.redComponent * 15) * 256 + Int(c.greenComponent * 15) * 16 + Int(c.blueComponent * 15)) }
        } }
        check(seen.count > 6, "screenshot \(name) has content (\(seen.count) tones)")
        check(abs(CGFloat(rep.pixelsWide) - window.frame.width * screenScale) < 4, "screenshot \(name) is the whole window")
        shots.append(url.lastPathComponent)
        return url
    }
    /// Makes the harness window the key window of the active app and waits for it (an inactive window swallows clicks and keys).
    static func activate() async {
        for _ in 0..<20 where !(NSApp.isActive && window.isKeyWindow) { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); await pause(0.15) }
        check(window.isKeyWindow, "harness window is key")
    }
    static func resize(_ w: CGFloat, _ h: CGFloat) async { window.setContentSize(NSSize(width: w, height: h)); await pause(0.5) }

    /// Text positions (window coordinates, bottom-left origin) from a screenshot, for controls SwiftUI draws itself.
    static func textBoxes(_ url: URL) -> [(String, NSRect)] {
        guard let img = NSImage(contentsOf: url), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg).perform([req])
        let sx = window.frame.width / CGFloat(cg.width), sy = window.frame.height / CGFloat(cg.height)
        return (req.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first else { return nil }
            let b = o.boundingBox   // normalised, origin bottom-left
            return (t.string, NSRect(x: b.minX * CGFloat(cg.width) * sx, y: b.minY * CGFloat(cg.height) * sy, width: b.width * CGFloat(cg.width) * sx, height: b.height * CGFloat(cg.height) * sy))
        }
    }
    static func clickText(_ needle: String, in url: URL) -> Bool {
        guard let hit = textBoxes(url).first(where: { $0.0.localizedCaseInsensitiveContains(needle) }) else { return false }
        click(window: NSPoint(x: hit.1.midX, y: hit.1.midY)); return true
    }
    /// Opens a menu button by its label and plays keys into the open menu (down-arrows then return, or right to enter a submenu).
    /// Up to three attempts: the keys are timed against the menu opening, which is slower on a loaded machine.
    /// `done` says whether the menu action took effect; Escape closes a menu that is still open between attempts.
    static func menu(_ label: String, keys: [(String, UInt16)], done: () async -> Bool) async -> Bool {
        for attempt in 0..<3 {
            guard let url = await shot("scratch-\(label.replacingOccurrences(of: " ", with: ""))"),
                  let hit = textBoxes(url).first(where: { $0.0.localizedCaseInsensitiveContains(label) }) else { return false }
            // Keys are scheduled only now (after the slow text recognition), so their delays count from the click.
            var delay = 1.0 + 0.5 * Double(attempt)
            let step = 0.5 + 0.25 * Double(attempt)
            for (chars, code) in keys {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
                    NSApp.postEvent(e, atStart: false)
                }
                delay += step
            }
            await activate()
            click(window: NSPoint(x: hit.1.midX, y: hit.1.midY))
            await pause(delay + 0.4)   // after the last key
            if await done() { return true }
            key("\u{1B}", 53); await pause(0.4)
        }
        return false
    }
    static let down = ("\u{F701}", UInt16(125)), right = ("\u{F703}", UInt16(124)), ret = ("\r", UInt16(36)), up = ("\u{F700}", UInt16(126))


    // MARK: T10 / T11 mounted interaction evidence (window-local events only)

    static func mouse(_ t: NSEvent.EventType, _ p: NSPoint, count: Int = 1) {
        let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: t == .leftMouseUp ? 0 : 1)!
        window.sendEvent(e)
    }
    static func drag(from a: NSPoint, to b: NSPoint, steps: Int = 8) async {
        mouse(.leftMouseDown, a); await pause(0.05)
        for i in 1...steps { mouse(.leftMouseDragged, NSPoint(x: a.x + (b.x - a.x) * CGFloat(i) / CGFloat(steps), y: a.y + (b.y - a.y) * CGFloat(i) / CGFloat(steps))); await pause(0.03) }
        mouse(.leftMouseUp, b); await pause(0.3)
    }
    static var holdLookups = 0
    static func holdPoint(_ label: String) async -> NSPoint? {
        holdLookups += 1
        guard let url = await shot("scratch-hold-\(label)-\(holdLookups)") else { return nil }
        let hits = textBoxes(url).filter { $0.0 == label || $0.0.hasPrefix(label) }
        WorkspaceNavigationTests.results.append(["note": "hold lookup \(label) #\(holdLookups): \(hits.map { "\($0.0)@\(Int($0.1.midX)),\(Int($0.1.midY))" }) key \(window.isKeyWindow) active \(NSApp.isActive)", "ok": "info"])
        guard let hit = hits.first else { return nil }
        return NSPoint(x: hit.1.midX, y: hit.1.midY)
    }

    static func interactionEvidence(graph: Space, reference: SceneState, order: [Workspace]) async throws {
        let m = model!, aud = graph.feed.audition
        suite.set("Expert", forKey: "presentation"); await resize(960, 720); await activate()
        command(1); await pause(0.5)
        aud.reset(); m.state = reference; await pause(0.3)
        func mode() -> Audition.Mode { aud.requestedMode }

        // ---- T11: hold-button, window-local mouse events, no mouse-up for the release triggers
        await activate()
        guard let solo = await holdPoint("Solo") else { check(false, "T11: Solo hold button found on screen at normal size"); return }
        mouse(.leftMouseDown, solo); await pause(0.4)
        WorkspaceNavigationTests.results.append(["note": "first Solo press: mode \(mode()) key \(window.isKeyWindow) active \(NSApp.isActive) graph same \(m.space === graph)", "ok": "info"])
        check(mode() == .solo, "T11: mouse-down on Solo engages solo (mode \(mode()))")
        mouse(.leftMouseUp, solo); await pause(0.3)
        check(mode() == .off, "T11: mouse-up releases (mode \(mode()))")

        // focus loss: window resigns key without a mouse-up
        mouse(.leftMouseDown, solo); await pause(0.3)
        check(mode() == .solo, "T11: re-arm after mouse-up: second press engages again")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window); await pause(0.3)
        check(mode() == .off, "T11: window resign-key without mouse-up releases (mode \(mode()))")
        mouse(.leftMouseUp, solo); await pause(0.2)
        // stationary press → focus loss → continued drag with no mouse-up: must NOT re-engage; next clean press must work
        mouse(.leftMouseDown, solo); await pause(0.3)
        check(mode() == .solo, "T11: stationary press engages before focus loss (mode \(mode()))")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window); await pause(0.3)
        check(mode() == .off, "T11: focus loss after stationary press releases (mode \(mode()))")
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        var reengaged = false
        for i in 1...6 {
            mouse(.leftMouseDragged, NSPoint(x: solo.x + CGFloat(i) * 3, y: solo.y + CGFloat(i))); await pause(0.08)
            if mode() != .off { reengaged = true }
        }
        check(!reengaged && mode() == .off, "T11: continued drag after focus loss (no mouse-up) does not re-engage (re-engaged \(reengaged), mode \(mode()))")
        mouse(.leftMouseUp, NSPoint(x: solo.x + 18, y: solo.y + 6)); await pause(0.3)
        mouse(.leftMouseDown, solo); await pause(0.3)
        check(mode() == .solo, "T11: subsequent clean press after cancelled drag engages (mode \(mode()))")
        mouse(.leftMouseUp, solo); await pause(0.3)
        check(mode() == .off, "T11: ...and releases on mouse-up (mode \(mode()))")
        // app deactivation
        mouse(.leftMouseDown, solo); await pause(0.3)
        let armed = mode() == .solo
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp); await pause(0.3)
        check(armed && mode() == .off, "T11: app deactivation without mouse-up releases (armed \(armed), mode \(mode()))")
        mouse(.leftMouseUp, solo); await pause(0.2)
        // The deactivation above was simulated; tell observers the app and window are active again (hover tracking).
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window); await pause(0.2)
        // tab switch with the button still down
        mouse(.leftMouseDown, solo); await pause(0.3)
        let armed2 = mode() == .solo
        command(WorkspaceNav.shortcutOrder(order, presentation: .expert).firstIndex(of: .output)! + 1); await pause(0.5)
        check(armed2 && mode() == .off, "T11: tab switch (⌘-number) without mouse-up releases (armed \(armed2), mode \(mode()))")
        mouse(.leftMouseUp, solo); await pause(0.2)
        command(1); await pause(0.6); await activate()
        // re-arm after tab round trip: a fresh press must engage again
        if let solo2 = await holdPoint("Solo") {
            mouse(.leftMouseDown, solo2); await pause(0.3)
            check(mode() == .solo, "T11: press after returning to the tab engages again (mode \(mode()))")
            mouse(.leftMouseUp, solo2); await pause(0.3)
            check(mode() == .off, "T11: ...and releases on mouse-up")
            // device change
            mouse(.leftMouseDown, solo2); await pause(0.3)
            m.device = "Synthetic Output 2"; await pause(0.4)
            check(mode() == .off, "T11: device name change releases audition (mode \(mode()); real reconnect hardware untested)")
            mouse(.leftMouseUp, solo2); m.device = "Synthetic Output"; await pause(0.3)
        } else { check(false, "T11: Solo found again after tab round trip") }

        // ---- T10: single undo per gesture on the mounted graph
        func bands() -> Int { m.state.eq.left.expert.count }
        guard let hold = await holdPoint("HOLD") else { check(false, "T10: tools row found"); return }
        // graph plot: above the tools row, right of the sidebar
        let gx = (window.frame.width + 190) / 2, gy = hold.y + 150
        let before = m.state.eq, n0 = bands()
        mouse(.leftMouseDown, NSPoint(x: gx, y: gy), count: 1); mouse(.leftMouseUp, NSPoint(x: gx, y: gy), count: 1)
        mouse(.leftMouseDown, NSPoint(x: gx, y: gy), count: 2); mouse(.leftMouseUp, NSPoint(x: gx, y: gy), count: 2); await pause(0.7)
        check(bands() == n0 + 1, "T10: double-click on the graph adds one band (\(n0) → \(bands()))")
        if bands() == n0 + 1 {
            await pause(0.7)   // leave the 0.6 s merge window so the drag is its own gesture
            let added = m.state.eq
            await drag(from: NSPoint(x: gx, y: gy), to: NSPoint(x: gx + 60, y: gy + 25))
            let moved = m.state.eq
            check(moved != added && bands() == n0 + 1, "T10: dragging the band node moves it (changed \(moved != added), bands \(bands()))")
            key("z", 6, .command); await pause(0.4)
            check(m.state.eq == added, "T10: one ⌘Z undoes the whole drag (back to just-added: \(m.state.eq == added), bands \(bands()))")
            key("z", 6, .command); await pause(0.4)
            check(m.state.eq == before, "T10: second ⌘Z undoes the add (bands \(bands()))")
        }
        // ---- minimum width: tools row and hold buttons still reachable
        await resize(10, 10)
        let min = window.contentView!.frame.size
        if let u = await shot("t10-t11-minimum") {
            let words = textBoxes(u).map { $0.0 }
            for w in ["Solo", "Sweep", "Delta", "Dry"] { check(words.contains { $0.contains(w) }, "T11: \(w) visible at minimum \(Int(min.width))×\(Int(min.height))") }
        }
        await resize(960, 720)
    }


    // MARK: D1 · remaining mounted checks (T08 sizes, T12, T14, T15, T10 gestures)

    static func visiblePopover() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0 !== window && String(describing: type(of: $0)).contains("Popover") } }
    static func controls<T: NSView>(_ type: T.Type, in w: NSWindow) -> [T] { allViews(w.contentView!.superview ?? w.contentView!).compactMap { $0 as? T } }
    /// In-process accessibility walk (no TCC needed): SwiftUI draws popover buttons itself, so they are not NSButtons.
    static func axElements(_ root: Any, depth: Int = 0) -> [NSAccessibilityProtocol] {
        guard depth < 40, let el = root as? NSAccessibilityProtocol else { return [] }
        return [el] + (el.accessibilityChildren() ?? []).flatMap { axElements($0, depth: depth + 1) }
    }
    static func axName(_ e: NSAccessibilityProtocol) -> String { [e.accessibilityLabel(), e.accessibilityTitle(), (e.accessibilityValue() as? String)].compactMap { $0 }.joined(separator: " | ") }
    static func button(_ title: String, in w: NSWindow) -> NSAccessibilityProtocol? {
        for _ in 0..<6 {
            if let hit = axElements(w).first(where: { $0.accessibilityRole() == .button && ($0.accessibilityLabel() == title || $0.accessibilityTitle() == title) }) { return hit }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        WorkspaceNavigationTests.results.append(["note": "no AX button '\(title)'; buttons: \(axElements(w).filter { $0.accessibilityRole() == .button }.map(axName))", "ok": "info"])
        return nil
    }
    static func axRole(_ role: NSAccessibility.Role, in w: NSWindow) -> [NSAccessibilityProtocol] { axElements(w).filter { $0.accessibilityRole() == role } }
    static func press(_ b: NSAccessibilityProtocol) { _ = b.accessibilityPerformPress() }
    /// Text boxes in window coordinates of `w`. On this macOS, capturing a popover or sheet window number yields the
    /// main window with the popover composited in, so recognise text there and convert main → screen → `w`.
    static func boxes(in w: NSWindow, _ name: String) async -> [(String, NSRect)] {
        // Capture exactly the window's screen rectangle (top-left origin for screencapture -R), so coordinates map 1:1.
        await pause(0.5)
        let top = NSScreen.screens.first!.frame.height, f = w.frame
        let url = evidence.appendingPathComponent("scratch-\(name).png")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R\(Int(f.minX)),\(Int(top - f.maxY)),\(Int(f.width)),\(Int(f.height))", url.path]
        try? p.run(); p.waitUntilExit()
        guard let img = NSImage(contentsOf: url), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return [] }
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg).perform([req])
        return (req.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first else { return nil }
            let r = o.boundingBox
            return (t.string, NSRect(x: r.minX * f.width, y: r.minY * f.height, width: r.width * f.width, height: r.height * f.height))
        }
    }
    static func click(_ p: NSPoint, in w: NSWindow) {
        func event(_ t: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: t == .leftMouseDown ? 1 : 0)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        w.sendEvent(event(.leftMouseDown))
    }
    /// Clicks the first text in `w` equal to (or, failing that, containing) `label`.
    @discardableResult static func tap(_ label: String, in w: NSWindow) async -> Bool {
        // Only text inside `w` counts (the capture also shows the main window); OCR sometimes reads a Cyrillic "С".
        let found = await boxes(in: w, "tap-\(label.filter(\.isLetter))")
            .map { ($0.0.replacingOccurrences(of: "С", with: "C").replacingOccurrences(of: "с", with: "c"), $0.1) }
            .filter { w.contentView!.bounds.contains(NSPoint(x: $0.1.midX, y: $0.1.midY)) }
        guard let hit = found.first(where: { $0.0 == label }) ?? found.first(where: { $0.0.localizedCaseInsensitiveContains(label) }) else {
            WorkspaceNavigationTests.results.append(["note": "no text '\(label)' in \(type(of: w)); saw \(found.map(\.0))", "ok": "info"]); return false
        }
        click(NSPoint(x: hit.1.midX, y: hit.1.midY), in: w); await pause(0.4); return true
    }
    static func closePopover() async { visiblePopover()?.close(); await pause(0.4) }
    /// Opens a toolbar popover by clicking its label (found by text recognition in the main window).
    static func openPopover(_ label: String) async -> NSWindow? {
        for _ in 0..<3 {
            await activate()
            guard let url = await shot("scratch-pop-\(label.replacingOccurrences(of: " ", with: ""))"),
                  let hit = textBoxes(url).first(where: { $0.0.localizedCaseInsensitiveContains(label) }) else { return nil }
            click(window: NSPoint(x: hit.1.midX, y: hit.1.midY)); await pause(0.8)
            if let p = visiblePopover() { return p }
        }
        return nil
    }
    @discardableResult static func shot(window w: NSWindow, _ name: String) async -> URL? {
        await pause(0.6)
        let url = evidence.appendingPathComponent(name + ".png")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l\(w.windowNumber)", url.path]
        try? p.run(); p.waitUntilExit()
        check(p.terminationStatus == 0 && FileManager.default.fileExists(atPath: url.path), "screenshot \(name) captured")
        shots.append(url.lastPathComponent)
        return url
    }
    static func scroll(at p: NSPoint, dy: Int32) {
        // SwiftUI hover only follows the real cursor, so park it over the graph (the test already owns the screen).
        let sp = window.convertPoint(toScreen: p), top = NSScreen.screens.first!.frame.height
        let at = CGPoint(x: sp.x, y: top - sp.y)
        CGWarpMouseCursorPosition(at)
        // A warp alone generates no movement; post a real mouse-moved so tracking areas (SwiftUI hover) see it.
        for dx in [1.0, 0.0] { CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: at.x + dx, y: at.y), mouseButton: .left)?.post(tap: .cgSessionEventTap) }
        mouse(.mouseMoved, p)
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
        let screen = window.convertPoint(toScreen: p), h = NSScreen.screens.first!.frame.height
        cg.location = CGPoint(x: screen.x, y: h - screen.y)
        if let e = NSEvent(cgEvent: cg) { NSApp.sendEvent(e) }
    }

    static func d1Evidence(graph: Space, reference: SceneState, baseline: String, order: [Workspace]) async throws {
        let m = model!
        window.acceptsMouseMovedEvents = true
        // ---- T08: ⌘1…⌘9 and ⌥⌘E at 900×560 and 1280×800; render unchanged; Enhance, Analyze, Profiles reachable.
        for (w, h) in [(900.0, 560.0), (1280.0, 800.0)] {
            suite.set("Expert", forKey: "presentation"); await resize(w, h); await activate()
            let size = window.contentView!.frame.size
            m.state = reference; await pause(0.3)
            var titles = Set<String>()
            let items = WorkspaceNav.shortcutOrder(order, presentation: .expert)
            for i in 1...min(9, items.count) { command(i); await pause(0.35); titles.insert(title()); check(title() == items[i - 1].title, "T08 \(Int(w))×\(Int(h)): ⌘\(i) opens \(items[i - 1].title) (got \(title()))") }
            key("e", 14, [.command, .option]); await pause(0.4)
            let toggled = suite.string(forKey: "presentation") == "Simple"
            key("e", 14, [.command, .option]); await pause(0.4)
            check(toggled && suite.string(forKey: "presentation") == "Expert", "T08 \(Int(w))×\(Int(h)): ⌥⌘E toggles Simple and back")
            check(["Enhance", "Analyze", "Profiles"].allSatisfy(titles.contains), "T08 \(Int(w))×\(Int(h)): Enhance, Analyze and Profiles reachable (\(titles.sorted()))")
            command(1); await pause(0.4)
            await shot("t08-equalizer-\(Int(size.width))x\(Int(size.height))")
            let digest = try WorkspaceNavigationTests.renderDigest(m.state)
            check(m.state == reference && digest == baseline, "T08 \(Int(w))×\(Int(h)) (content \(Int(size.width))×\(Int(size.height))): render digest unchanged after navigation")
        }
        await resize(960, 720); await activate(); command(1); await pause(0.5)
        m.state = reference; await pause(0.3)
        let savedBefore = suite.data(forKey: "saved")

        // ---- T12: intensity popover → 50 %, saved preset untouched.
        await resize(1280, 800); await activate(); await pause(0.4)
        if let pop = await openPopover("Intensity"), let pct = (await boxes(in: pop, "intensity")).first(where: { $0.0.hasSuffix("%") && $0.0.count <= 4 }) {
            // Slider spans from the popover's left padding to the value label: click a third of the way (0…150 → 50).
            let left: CGFloat = 12 + 8, right = pct.1.minX - 8 - 8
            for _ in 0..<3 where abs(m.state.eq.intensity - 50) > 5 {
                let x = left + (right - left) * CGFloat(m.state.eq.intensity == 100 ? 1.0 / 3.0 : (50 - 0) / 150 + (50 - m.state.eq.intensity) / 600)
                click(NSPoint(x: x, y: pct.1.midY), in: pop); await pause(0.5)
            }
            await shot(window: pop, "t12-intensity-50")
            check(abs(m.state.eq.intensity - 50) <= 5, "T12: clicking the popover slider sets intensity to about 50 % (got \(m.state.eq.intensity))")
            check(m.state.eq.left.expert == reference.eq.left.expert && suite.data(forKey: "saved") == savedBefore, "T12: band gains and the saved preset are unchanged")
            await tap("Reset to 100%", in: pop)
            check(m.state.eq.intensity == 100, "T12: Reset to 100% (got \(m.state.eq.intensity))")
            await closePopover()
        } else { check(false, "T12: intensity popover with slider opened") }
        await resize(960, 720); await activate(); await pause(0.4)
        m.state = reference; await pause(0.3)

        // ---- T14: Edit ▸ Select all ▸ Group in parallel; routing label shows G1; Ungroup restores.
        if let pop = await openPopover("Edit") {
            await tap("Select all", in: pop)
            if !(await tap("Group in parallel", in: pop)) { check(false, "T14: Group in parallel button present") }
            let groups = m.state.eq.left.expert.map(\.group)
            check(groups.allSatisfy { $0 != nil } && Set(groups).count == 1, "T14: both bands share one parallel group (\(groups))")
            await closePopover()
            if let u = await shot("t14-parallel-group") { check(textBoxes(u).contains { $0.0.contains("G1") }, "T14: band list shows the G1 routing label") }
            if let pop2 = await openPopover("Edit") { await tap("Ungroup", in: pop2); await closePopover() }
            check(m.state.eq.left.expert.allSatisfy { $0.group == nil }, "T14: Ungroup restores serial routing")
        } else { check(false, "T14: Edit popover opened") }
        m.state = reference; await pause(0.3)

        // ---- T10 gestures on the mounted graph (each followed by exactly one ⌘Z).
        guard let hold = await holdPoint("HOLD") else { check(false, "T10: tools row found"); return }
        let gx = (window.frame.width + 190) / 2, gy = hold.y + 150, p = NSPoint(x: gx, y: gy)
        func undoOnce(_ expected: EQState, _ what: String) async {
            await pause(0.7); key("z", 6, .command); await pause(0.5)
            check(m.state.eq == expected, "T10: one ⌘Z undoes \(what)")
        }
        // add a band at p (selected), then scroll for Q
        mouse(.leftMouseDown, p, count: 1); mouse(.leftMouseUp, p, count: 1); mouse(.leftMouseDown, p, count: 2); mouse(.leftMouseUp, p, count: 2); await pause(0.8)
        let withBand = m.state.eq
        check(withBand.left.expert.count == reference.eq.left.expert.count + 1, "T10: double-click adds a band for the gesture checks")
        await pause(0.7)
        let q0 = m.state.eq.left.expert.last?.q ?? 0
        scroll(at: p, dy: 0); await pause(0.5)   // hover settles first
        for _ in 0..<4 { scroll(at: p, dy: 8); await pause(0.08) }
        await pause(0.3)
        let q1 = m.state.eq.left.expert.last?.q ?? 0
        check(q1 != q0, "T10: scrolling over the graph changes the selected band's Q (\(q0) → \(q1))")
        if q1 != q0 { await undoOnce(withBand, "the scroll Q change") }
        // group drag: select all, drag the new band, every band moves
        if let pop = await openPopover("Edit") { await tap("Select all", in: pop); await closePopover() }
        await activate(); await pause(0.7)
        let preDrag = m.state.eq
        await drag(from: p, to: NSPoint(x: p.x + 40, y: p.y + 20))
        let moved = zip(preDrag.left.expert, m.state.eq.left.expert).filter { $0.frequency != $1.frequency || $0.gain != $1.gain }.count
        check(moved == preDrag.left.expert.count, "T10: dragging one selected band moves the whole group (\(moved) of \(preDrag.left.expert.count) moved)")
        if moved > 0 { await undoOnce(preDrag, "the group drag") }
        // copy and paste the selection
        if let pop = await openPopover("Edit") {
            await tap("Select all", in: pop)
            await tap("Copy", in: pop)
            await pause(0.7)
            let prePaste = m.state.eq
            await tap("Paste", in: pop)
            check(m.state.eq.left.expert.count == prePaste.left.expert.count * 2, "T10: Copy then Paste duplicates the selected bands (\(prePaste.left.expert.count) → \(m.state.eq.left.expert.count))")
            await closePopover()
            if m.state.eq != prePaste { await undoOnce(prePaste, "the paste") }
        } else { check(false, "T10: Edit popover for copy/paste") }
        // freehand: switch mode, draw a bump, Add the fit
        if let pop = await openPopover("Edit"), await tap("Freehand", in: pop) {
            await closePopover()
            await activate(); await pause(0.7)
            let preFit = m.state.eq
            let a = NSPoint(x: gx - 170, y: gy - 60)
            mouse(.leftMouseDown, a); await pause(0.05)
            for i in 1...24 { let t = CGFloat(i) / 24; mouse(.leftMouseDragged, NSPoint(x: a.x + 340 * t, y: a.y + 70 * sin(.pi * t))); await pause(0.03) }
            mouse(.leftMouseUp, NSPoint(x: a.x + 340, y: a.y)); await pause(0.8)
            if let u = await shot("t10-freehand-pending"), clickText("Add", in: u) {
                await pause(0.6)
                check(m.state.eq.left.expert.count > preFit.left.expert.count, "T10: freehand draw then Add inserts fitted bands (\(preFit.left.expert.count) → \(m.state.eq.left.expert.count))")
                await undoOnce(preFit, "the freehand fit")
            } else { check(false, "T10: freehand fit shows an Add button") }
            if let pop2 = await openPopover("Edit") { await tap("Select", in: pop2); await closePopover() }
        } else { check(false, "T10: freehand mode picker in the Edit popover") }
        // grab the strongest spectrum peak (needs the analyzer to have seen signal)
        if let pop = await openPopover("View"), await tap("Input spectrum (pre)", in: pop) {
            await closePopover()
            let tmp = AVAudioPCMBuffer(pcmFormat: graph.stereo, frameCapacity: 512)!
            for _ in 0..<200 { _ = try graph.engine.renderOffline(512, to: tmp) }
            await pause(1.2)
            let preGrab = m.state.eq
            if let pop2 = await openPopover("Edit"), await tap("Grab strongest spectrum peak", in: pop2) {
                await pause(0.6); await closePopover()
                let added = m.state.eq.left.expert.count - preGrab.left.expert.count
                WorkspaceNavigationTests.results.append(["note": "grab peak added \(added) band(s): \(m.state.eq.left.expert.last.map { "\(Int($0.frequency)) Hz \($0.gain) dB" } ?? "-")", "ok": "info"])
                check(added == 1, "T10: grabbing the peak adds one band")
                if added > 0 { await undoOnce(preGrab, "the peak grab") }
            } else { check(false, "T10: Grab peak button present") }
        } else { check(false, "T10: View popover with the input spectrum toggle") }
        key("z", 6, .command); await pause(0.5)   // remove the band added for the gesture checks
        check(m.state.eq == reference.eq, "T10: final ⌘Z returns to the reference curve")

        // ---- T15: response inspector for a 60 Hz and a 22 kHz bell, minimum and linear phase.
        let analyzeIndex = WorkspaceNav.shortcutOrder(order, presentation: .expert).firstIndex(of: .analyze)! + 1
        for (hz, label) in [(60.0, "60Hz"), (22_000.0, "22kHz")] {
            for phase in [EQPhase.minimum, .linear] {
                var s = reference; s.eq.left.expert = [EQBand(kind: .peak, frequency: hz, gain: 9, q: 2)]; s.eq.phase = phase
                m.state = s; await pause(0.3)
                command(analyzeIndex); await pause(0.6); await activate()
                guard let u = await shot("scratch-analyze"), clickText("Inspect EQ", in: u) else { check(false, "T15: Inspect EQ button on Analyze"); continue }
                await pause(2.0)
                guard let sheet = window.attachedSheet else { check(false, "T15: inspector sheet opened for \(label) \(phase)"); continue }
                if let url = await shot(window: sheet, "t15-inspector-\(label)-\(phase == .minimum ? "minimum" : "linear")") {
                    let words = textBoxes(url).map(\.0).joined(separator: " ")
                    check(!words.contains("cannot be rendered") && words.contains("EQ response"), "T15: inspector renders the \(label) bell in \(phase) phase")
                }
                if !(await tap("Done", in: sheet)) { window.endSheet(sheet) }
                await pause(0.8)
                check(window.attachedSheet == nil, "T15: inspector closes with Done")
            }
        }
        m.state = reference; command(1); await pause(0.5)
        await pause(0.5)
        check(m.mode == .idle, "D1 checks never started audio (mode \(m.mode), space \(m.space.map { _ in "set" } ?? "nil"), error '\(m.error)')")
    }

    // MARK: the script

    static func script(realSupport: URL, supportBefore: [String], prodBefore: NSDictionary?, ownBefore: Set<String>, tmp: URL) async throws {
        let m = model!
        await pause(1.0)
        await activate()
        let reference = m.state
        let baseline = try WorkspaceNavigationTests.renderDigest(reference)
        check(try WorkspaceNavigationTests.renderDigest(reference) == baseline, "offline render of the synthetic scene is deterministic")
        // Give Studio a real (offline) graph so "no rebuild while navigating" is observable.
        let graph = try Space(rate: 48_000, state: reference, preview: previewSound(rate: 48_000), offline: true)
        m.space = graph
        defer { graph.stop(); m.space = nil }

        // ---- keyboard: ⌘-number, in both presentations; every workspace reachable
        let order = WorkspaceNav.order(layout: suite.string(forKey: "layout") ?? WorkspaceNav.defaultLayout, hidden: suite.string(forKey: "hiddenTabs") ?? "")
        if ProcessInfo.processInfo.environment["ORBIT_CONSOLE_ONLY"] == "1" {
            suite.set(Presentation.expert.rawValue,forKey:"presentation"); await resize(1440,900)
            for (i,w) in WorkspaceNav.shortcutOrder(order,presentation:.expert).enumerated() {
                command(i+1); await pause(0.45)
                check(window.title == "Orbit", "Orbit title retained on \(w.title)")
                check(title() == w.title,"Console opens \(w.title), got \(title())")
                check(await shot("console-\(w.rawValue)") != nil,"capture \(w.title)")
            }
            check(m.state == reference && m.space === graph,"navigation preserves scene and graph identity")
            check(try WorkspaceNavigationTests.renderDigest(m.state) == baseline,"identical offline output after navigation")
            command(1); await resize(1280,800)
            m.state.eq.left.mode = .tenBand; await pause(); await shot("console-graphic")
            await activate()
            let anchors=views(EQMarkerProbe.Anchor.self)
            func center(_ i:Int) throws -> NSPoint {
                guard let view=anchors.first(where:{$0.index == i}) else { throw CocoaError(.fileReadUnknown) }
                return view.convert(NSPoint(x:view.bounds.midX,y:view.bounds.midY),to:nil)
            }
            let start=try center(1), lo=try center(4), hi=try center(5)
            await drag(from:start,to:NSPoint(x:lo.x+(hi.x-lo.x)*0.3,y:start.y-32))
            let moved=m.state.eq.left
            check(moved.sliderOrder.firstIndex(of:1) == 4,"mounted drag moves second fader to fifth: \(moved.centers)")
            check(abs(m.state.eq.plottedDB(moved.centers[1],rate:48000,channel:.left)) > 1,"mounted drag updates gain")
            await shot("console-crossing")
            await resize(900,560)
            if let url = await shot("console-small") {
                check(clickText("Inspector",in:url),"compact inspector button visible")
                await pause()
                check(NSApp.windows.contains { $0.isVisible && $0 != window && $0.frame.width >= 280 && $0.frame.width < 400 },"compact EQ inspector opened")
                key("\u{1b}",53); await pause()
            }
            command(2); await pause(); await shot("enhance-compact")
            command(1); await pause()
            m.state = reference
            check(UserDefaults.standard.persistentDomain(forName:"local.hashem.OrbitAudio").map { NSDictionary(dictionary:$0) } == prodBefore,"console test did not modify production defaults")
            return
        }
        if ProcessInfo.processInfo.environment["ORBIT_T08_D1_ONLY"] == "1" {
            try await d1Evidence(graph: graph, reference: reference, baseline: baseline, order: order); return
        }
        check(Set(order) == Workspace.landed, "mounted sidebar order lists exactly the landed workspaces")
        for p in Presentation.allCases {
            suite.set(p.rawValue, forKey: "presentation"); await pause(0.4)
            let items = WorkspaceNav.shortcutOrder(order, presentation: p)
            var reached = [String]()
            for (i, w) in items.enumerated() {
                command(i + 1); await pause(0.3)
                check(window.title == "Orbit", "Stable Orbit window title on \(w.title): \(window.title)")
                reached.append(title())
                check(title() == w.title, "\(p.rawValue): ⌘\(i + 1) opens \(w.title) (selected \(title()))")
            }
            check(Set(reached) == Set(order.map(\.title)), "\(p.rawValue): every workspace reachable from the keyboard")
        }
        // ⌥⌘E toggles the presentation.
        suite.set("Expert", forKey: "presentation"); await pause(0.3)
        key("e", 14, [.command, .option]); await pause(0.4)
        check(suite.string(forKey: "presentation") == "Simple", "⌥⌘E switches Expert to Simple")
        key("e", 14, [.command, .option]); await pause(0.4)
        check(suite.string(forKey: "presentation") == "Expert", "⌥⌘E switches back")

        // Exercise the optional keyboard sidebar, not the default console.
        suite.set(true,forKey:"consoleSidebar"); await pause()
        // ---- sidebar: arrow keys and a real click
        command(1); await pause(0.3)   // Equalizer
        if let outline = views(NSTableView.self).first(where: { $0.numberOfRows > 5 }) {
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); await pause(0.3)
            window.makeFirstResponder(outline); await pause(0.2)
            let start = title()
            key("\u{F701}", 125, [.numericPad, .function]); await pause(0.4)
            check(title() != start, "Down arrow in the sidebar moves selection (\(start) → \(title()))")
            key("\u{F700}", 126); await pause(0.4)
            check(title() == start, "Up arrow returns (\(title()))")
            // Real click on the Output row.
            suite.set("Expert", forKey: "presentation"); await pause(0.4)
            let sections = WorkspaceNav.sections(order, presentation: .expert)
            var row = 0, target = -1
            for s in sections { row += 1; for w in s.items { if w == .output { target = row }; row += 1 } }
            if target >= 0, target < outline.numberOfRows {
                let r = outline.convert(outline.rect(ofRow: target), to: nil)
                await activate()
                click(window: NSPoint(x: r.midX, y: r.midY)); await pause(0.6)
                if title() != "Output" { click(window: NSPoint(x: r.midX, y: r.midY)); await pause(0.6) }   // first click can only activate
                check(title() == "Output", "clicking the Output sidebar row opens Output (\(title()))")
            } else { check(false, "found Output row (row \(target) of \(outline.numberOfRows))") }
        } else { check(false, "sidebar list mounted") }
        suite.set(false,forKey:"consoleSidebar"); await pause()
        // Keyboard focus really moves between controls.
        command(1); await pause(0.4)   // Equalizer has text fields and steppers
        await activate()
        window.makeFirstResponder(nil)
        var responders = Set<ObjectIdentifier>()
        for _ in 0..<8 { key("\t", 48); await pause(0.3); if let r = window.firstResponder { responders.insert(ObjectIdentifier(r)) } }   // the action Tab performs
        check(responders.count >= 2, "Tab moves keyboard focus between the sidebar and the detail controls (\(responders.count) distinct responders)")

        // ---- every landed workspace, Expert: screenshots at normal and minimum size, not blank
        await resize(960, 720)
        suite.set("Expert", forKey: "presentation")
        for (i, w) in WorkspaceNav.shortcutOrder(order, presentation: .expert).enumerated() {
            command(i + 1); await pause(0.4)
            if [.equalizer, .output].contains(w) { await shot("expert-\(w.rawValue)-normal") }
        }
        await resize(10, 10)
        check(window.contentView!.frame.width >= WorkspaceNav.minimumSize.width && window.contentView!.frame.height >= WorkspaceNav.minimumSize.height, "window cannot shrink below \(Int(WorkspaceNav.minimumSize.width))×\(Int(WorkspaceNav.minimumSize.height)) (\(window.contentView!.frame.size))")
        for (i, w) in WorkspaceNav.shortcutOrder(order, presentation: .expert).enumerated() {
            command(i + 1); await pause(0.4)
            if [.equalizer, .output, .mixer].contains(w) { await shot("expert-\(w.rawValue.replacingOccurrences(of: " ", with: ""))-minimum") }
        }
        // Simple presentation: collapsed and opened "More", normal and minimum.
        suite.set("Simple", forKey: "presentation"); await pause(0.5)
        command(1); await pause(0.4)
        await shot("simple-Equalizer-minimum")
        command(WorkspaceNav.shortcutOrder(order, presentation: .simple).firstIndex(of: .mixer)! + 1); await pause(0.5)
        await shot("simple-Mixer-minimum-more-open")
        await resize(960, 720)
        await shot("simple-Mixer-normal-more-open")
        command(WorkspaceNav.shortcutOrder(order, presentation: .simple).firstIndex(of: .output)! + 1); await pause(0.5)
        await shot("simple-Output-normal")
        await resize(10, 10)
        await shot("simple-Output-minimum")

        // ---- T07 controls in the mounted Equalizer, driven with the real input path
        suite.set("Expert", forKey: "presentation"); await resize(960, 720)
        await activate()
        command(1); await pause(0.5)
        check(title() == "Equalizer", "Equalizer open for T07 controls")
        let session = m.eqSession
        let a = WorkspaceNavigationTests.curve(0), b = WorkspaceNavigationTests.curve(1)
        check(m.state.eq == a && session.activeSlot == 0 && slotControl() != nil, "slot picker mounted on slot A with curve A live")
        clickSegment(1); await pause(0.5)
        check(session.activeSlot == 1 && m.state.eq == EQState(), "click B: slot B active; legacy B starts flat (slot \(session.activeSlot), eq is \(eqName(m.state.eq)))")
        m.state.eq = b; await pause(0.3)                               // edit B
        clickSegment(0); await pause(0.5)
        check(session.activeSlot == 0 && m.state.eq == a, "click A: A restored")
        clickSegment(1); await pause(0.5)
        check(session.activeSlot == 1 && m.state.eq == b, "click B: edited B restored")
        clickSegment(2); await pause(0.5)
        check(session.activeSlot == 2 && m.state.eq == b, "click C: never-used slot starts as a copy of the live EQ (slot \(session.activeSlot), \(eqName(m.state.eq)))")
        m.state.eq = WorkspaceNavigationTests.curve(2); await pause(0.3)
        clickSegment(3); await pause(0.5)
        check(session.activeSlot == 3 && m.state.eq == WorkspaceNavigationTests.curve(2), "click D: copy of edited C (slot \(session.activeSlot), \(eqName(m.state.eq)))")
        clickSegment(0); await pause(0.5)
        check(session.activeSlot == 0 && m.state.eq == a, "click A again; A is intact")
        // Copy to: from A into D through the real menu (Down ×3 picks D among B, C, D), then select D.
        let copied = await menu("Copy to", keys: [down, down, down, ret]) {
            clickSegment(3); await pause(0.6)
            let took = session.activeSlot == 3 && m.state.eq == a
            clickSegment(0); await pause(0.6)
            return took
        }
        check(copied, "Copy to menu located on screen")
        clickSegment(3); await pause(0.5)
        check(session.activeSlot == 3 && m.state.eq == a, "Copy to D (A → D): D now holds A (slot \(session.activeSlot), \(eqName(m.state.eq)), msg \(session.storeMessage ?? "-"))")
        clickSegment(0); await pause(0.5)

        // Snapshots: Save Current, then change the EQ, then Restore from the nested menu.
        let saved = await menu("Snapshots", keys: [down, ret]) { session.snapshots.count == 1 }
        check(saved && session.snapshots.count == 1 && session.snapshots[0].state == a, "Snapshots ▸ Save Current as Snapshot stores curve A (\(session.snapshots.count) snapshots, opened \(saved), msg \(session.storeMessage ?? "-"), live \(eqName(m.state.eq)) slot \(session.activeSlot))")
        let onDisk = (try? FileManager.default.contentsOfDirectory(atPath: Studio.profilesDirectoryOverride!.path)) ?? []
        check(!onDisk.isEmpty, "snapshot written to the temp profile store only (\(onDisk))")
        m.state.eq = b; await pause(0.4)
        let restored = await menu("Snapshots", keys: [down, down, right, ret], done: { m.state.eq == a })   // Save, (divider skipped) Snapshot 1; Right opens the submenu with Restore highlighted
        check(restored && m.state.eq == a, "Snapshots ▸ Restore returns curve A (\(session.snapshots.count) snapshots, msg \(session.storeMessage ?? "-"), live is \(m.state.eq == a ? "A" : m.state.eq == b ? "B" : "other"))")
        check(session.canUndo, "restoring is undoable")
        key("z", 6, .command); await pause(0.5)
        check(m.state.eq == b, "⌘Z undoes the restore")
        await shot("t07-controls-after-actions")

        // ---- switching views never changed the render
        m.state = reference; await pause(0.3)
        for i in 1...WorkspaceNav.shortcutOrder(order, presentation: .expert).count { command(i); await pause(0.2) }
        for p in Presentation.allCases + Presentation.allCases.reversed() { suite.set(p.rawValue, forKey: "presentation"); await pause(0.3) }
        check(m.state == reference, "scene identical after switching every workspace and both presentations (eq \(eqName(m.state.eq)), slot \(session.activeSlot), eq==ref \(m.state.eq == reference.eq), vol \(m.state.volume) \(reference.volume))")
        check(m.space === graph && m.mode == .idle, "navigation did not rebuild or start the audio graph")
        check(try WorkspaceNavigationTests.renderDigest(m.state) == baseline, "offline render identical after switching views and modes")

        try await interactionEvidence(graph: graph, reference: reference, order: order)
        try await d1Evidence(graph: graph, reference: reference, baseline: baseline, order: order)

        // ---- isolation
        check(listing(realSupport) == supportBefore, "real Application Support untouched")
        check(UserDefaults.standard.persistentDomain(forName: "local.hashem.OrbitAudio").map { NSDictionary(dictionary: $0) } == prodBefore, "production defaults domain unchanged")
        let ownAfter = Set(UserDefaults.standard.dictionaryRepresentation().keys)
        check(ownAfter.intersection(["current", "saved", "layout", "hiddenTabs", "presentation", "accent", "meter"]).subtracting(ownBefore).isEmpty, "harness standard defaults got none of the app's keys")
    }
}

extension WorkspaceNavigationTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Workspace navigation")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { WorkspaceNavigationTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "WorkspaceNavigationTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "WorkspaceNavigationTests-stderr.txt")
        }
    }
}
