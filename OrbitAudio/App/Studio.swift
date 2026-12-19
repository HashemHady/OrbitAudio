import AVFoundation
import Combine
import SwiftUI

/// The preference store behind presets, rules and the current scene. Tests replace it with a private suite before any `Studio` exists.
var defaults = UserDefaults.standard
func load<T:Codable>(_ key:String,_ fallback:T)->T { (try? JSONDecoder().decode(T.self,from:defaults.data(forKey:key) ?? Data())) ?? fallback }
func store<T:Codable>(_ key:String,_ value:T) { defaults.set(try? JSONEncoder().encode(value),forKey:key) }
final class Studio: ObservableObject {
    enum Mode { case idle, live, preview }
    let taps = Taps(), eqSession = EQSession(defaults: defaults, store: SnapshotStore(directory: Studio.profilesDirectory, legacy: defaults))
    /// Tests point this at a temp directory; nil in the app.
    static var profilesDirectoryOverride:URL?
    static var profilesDirectory:URL { profilesDirectoryOverride ?? (FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first ?? FileManager.default.temporaryDirectory).appendingPathComponent("Orbit Audio",isDirectory:true) }
    var space:Space?
    @Published var mode = Mode.idle
    @Published var error = ""
    @Published var device = Taps.output()
    @Published var apps = Taps.apps()
    @Published var library = load("orbit.scene.notes",[String:SceneNotes]()) { didSet { store("orbit.scene.notes",library) } }
    @Published var pin = false { didSet { activeRule = "" } }
    func saveScene(_ key:String) {
        guard !key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        var entry = library[key] ?? SceneNotes()
        if let old = saved[key], old != state { entry.versions = Array(([old]+entry.versions).prefix(5)) }
        library[key] = entry; saved[key] = state
    }
    func renameScene(_ old:String,_ new:String) {
        guard saved[new] == nil, !new.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, let value = saved[old] else {
            error = "Use a new, nonempty preset name."; return
        }
        saved[new] = value; library[new] = library[old] ?? SceneNotes()
        rules = rules.mapValues { $0 == old ? new : $0 }; saved[old] = nil; library[old] = nil; activeRule = ""
    }
    @Published var saved = load("saved",[String:SceneState]()) { didSet { store("saved",saved) } }
    @Published var rules = load("rules",[String:String]()) { didSet { store("rules",rules) } }
    @Published private var current = load("current",SceneState())
    /// Every write goes through `EditGate`: an unsafe or unappliable edit is never published to SwiftUI/Combine, never
    /// recorded for undo and never scheduled for persistence (a `@Published` didSet rollback would do all three).
    var state:SceneState {
        get { current }
        set {
            let old = current
            if newValue.roomIR.active && newValue.roomIR != old.roomIR {
                do { _ = try newValue.roomIR.filters(rate:space?.stereo.sampleRate ?? (taps.rate > 0 ? taps.rate : 48000)) }
                catch { self.error = error.localizedDescription; return }
            }
            var accepted = false
            let outcome = EditGate.commit(old:old,new:newValue,
                rejection:{ $0.routeError ?? $0.eq.dynamicRejection },
                needsRebuild:{ o,n in
                    // Mono/phase change the graph; so do wider banks and larger dynamic banks (prepared in a fresh engine first).
                    if o.eq.labLength != n.eq.labLength || o.appEQ != n.appEQ || o.colorFirst != n.colorFirst || o.roomIR.active != n.roomIR.active || o.color.factor != n.color.factor || o.usesFFT != n.usesFFT || o.mono != n.mono || o.eq.phase != n.eq.phase || n.eq.bandCapacity > (space?.feed.eq.width ?? Int.max) { return true }
                    if let space, DynamicEQ.requiredCapacity(n.eq, rate:space.stereo.sampleRate) > space.feed.dynamics.capacity { return true }
                    return false
                },
                apply:{ space?.apply($0) ?? true },
                publish:{ current = $0; accepted = true })
            switch outcome {
            case .rejected(let reason): error = reason
            case .published(let rebuildNeeded):
                guard accepted else { return }   // unchanged
                saveSoon()
                if old.eq != newValue.eq { eqSession.record(old.eq, new: newValue.eq) }
                if rebuildNeeded { rebuild(); return }
                if mode == .live && old.levels != newValue.levels {
                    do { try taps.setVolumes(newValue.levels) } catch { stop(); self.error = Studio.message(error) }
                }
            }
        }
    }
    var timer:Timer?
    var activeRule = ""
    /// Diagnostics hold the state they set up; preset triggers are suspended while true.
    var holdRules = false
    var ruleApplied = false
    @Published var outputs = Taps.outputDevices()
    var pendingSave:DispatchWorkItem?
    func saveSoon() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in if let self { store("current",self.state) } }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.4,execute:work)
    }
    init() {
        recovery = RecoveryController(.init(
            fadeOut:{ [weak self] done in
                guard let self, let old = self.space else { done(true); return }
                FadeWait.run(feed:old.feed, isRunning:{ old.engine.isRunning }, done:done)
            },
            fadeAcknowledged:{ [weak self] in self?.fadeAcknowledged = $0 },
            status:{ [weak self] in self?.error = $0 },
            teardown:{ [weak self] in self?.teardown() },
            startLive:{ [weak self] in guard let self else { return false }; self.start(.live); return self.mode == .live },
            after:{ d,f in DispatchQueue.main.asyncAfter(deadline:.now()+d,execute:f) },
            gaveUp:{ [weak self] in
                guard let self else { return }
                if self.error.isEmpty || self.error.hasPrefix("Output changed") { self.error = "Couldn’t reconnect to the new output. Check Sound settings, then press Process System Audio." }
            }))
        if let reason = state.eq.dynamicRejection {
            // Do not invoke didSet/saveSoon or discard volume and limiter settings on recovery.
            var safe = state
            safe.eq.enabled = false
            _current = Published(initialValue: safe)
            error = "EQ bypassed at startup. " + reason
        }
        timer = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in self?.refresh() }
    }
    func refresh() {
        let d = Taps.output(), names = Taps.apps(), changed = d != device
        if names != apps { apps = names; AppIdentity.refresh() }
        if changed { device = d }
        let outs = Taps.outputDevices()
        if outs != outputs { outputs = outs }
        let table = Dictionary(rules.map { ($0.key.hasPrefix("device:") ? "device:"+Taps.normalized(String($0.key.dropFirst(7))) : $0.key, $0.value) },uniquingKeysWith:{ a,_ in a })
        let match = Taps.playing().first { table["app:"+$0] != nil }
        let key = match.map { "app:"+$0 } ?? "device:"+Taps.normalized(device)
        let ruleName = table[key]
        let trigger = key+(ruleName ?? "")
        if trigger != activeRule && !holdRules && !pin {
            activeRule = trigger
            if let ruleName, let value = saved[ruleName] { state = value; ruleApplied = state == value }
            else if ruleApplied {
                // Nothing claims this output any more: back to a flat, normal sound (keep volume/balance).
                var flat = SceneState(); flat.volume = state.volume; flat.balance = state.balance; flat.mono = state.mono
                state = flat; ruleApplied = false
            }
        }
        if mode == .live && (changed || !taps.isActive || space?.engine.isRunning == false) { recover() }
        else if mode == .preview, let space, !space.engine.isRunning { run(.preview) }
    }
    /// Whether the last fade-out was confirmed by the render callback (false: timed out, e.g. device gone).
    var fadeAcknowledged = true
    private(set) var recovery:RecoveryController!
    var wantLive:Bool { recovery.wantLive }
    var recovering:Bool { recovery.recovering }
    /// Explicit stop (button, quit, diagnostics): also cancels every pending recovery/rebuild callback so none can restart audio.
    func stop() { recovery.cancel(); teardown(); if error.hasPrefix("Output changed") { error = "" } }
    /// Internal graph teardown; leaves recovery intent alone.
    /// Ends any momentary audition on the live graph (focus loss, tab switch, device change).
    func releaseAudition() { space?.feed.dynamics.listen(nil); space?.feed.audition.release(); space?.feed.auditionMono.store(false,ordering:.relaxed) }
    private func teardown() { taps.stop(); space?.stop(); space = nil; mode = .idle }
    /// Output device removed or changed: fade down, tear down, wait for Core Audio to settle, then retry a few times.
    /// A fade-out first so tearing the old graph down cannot click; bounded because a vanished device never acknowledges.
    func recover() { recovery.begin(hasGraph:space != nil) }
    static func message(_ error:Error) -> String {
        let code = (error as NSError).code
        if code == -10875 || code == -10868 || code == -66748 { return "The audio output changed. Check that your output device is connected, then try again." }
        return error.localizedDescription
    }
    /// Graph rebuilds (phase, mono, larger banks): fade the running engine down, then rebuild; the new engine fades in.
    /// Nothing to rebuild while idle (including mid-recovery, which the next start picks up with the new state).
    func rebuild() {
        guard let old = space, mode != .idle else { return }
        let target = mode, g = recovery.generation
        FadeWait.run(feed:old.feed, isRunning:{ old.engine.isRunning }) { [weak self] acknowledged in
            guard let self, self.recovery.isCurrent(g), self.space === old, self.mode == target else { return }   // stopped or replaced meanwhile
            self.fadeAcknowledged = acknowledged
            self.start(target)
        }
    }
    /// User-initiated start/stop (Preview, Process System Audio, Bypass): supersedes any pending recovery or rebuild.
    func run(_ target: Mode) { recovery.cancel(); start(target) }
    private func start(_ target: Mode) {
        teardown(); error = ""; recovery.setWantLive(target == .live); guard target != .idle else{return}
        do {
            let live = target == .live
            if live && Taps.output().localizedCaseInsensitiveContains("eqMac") { error = "Quit eqMac first so Orbit can use your physical output. Preview works independently."; return }
            let rate = taps.rate
            guard rate > 0 else {error = "No audio output available."; return}
            let s = try Space(rate:rate,state:state,preview:live ? nil : previewSound(rate:rate)); space = s
            AnalyzePrefs.apply(to:s.analyzer)
            if live {
                try taps.configure(state)
                try taps.setVolumes(state.levels)
                try taps.start { [feed = s.feed] l,r,n in feed.push(l,r,n) }
                if abs(taps.rate-rate) > 1 { teardown(); error = "Audio rates differ. Set your output to \(Int(taps.rate)) Hz in Audio MIDI Setup."; return }

            }
            mode = target
        } catch { teardown(); self.error = Studio.message(error) }
    }
}
