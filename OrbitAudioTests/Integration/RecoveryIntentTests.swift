import Testing
import Foundation

/// Recovery intent and edit gating, with isolated state and a manual scheduler: no audio device, no timers, no
/// UserDefaults. `Legacy` is a faithful copy of Studio.recover/stop/run before the fix, kept to reproduce the bug.

final class ManualClock {
    var queue: [(Double, () -> Void)] = []
    func after(_ d: Double, _ f: @escaping () -> Void) { queue.append((d, f)) }
    var pending: Int { queue.count }
    func fireAll() { while !queue.isEmpty { let (_, f) = queue.removeFirst(); f() } }
    func fireNext() { if !queue.isEmpty { queue.removeFirst().1() } }
}

/// Pre-fix logic (Studio before the fix), with the audio side replaced by counters.
final class Legacy {
    let clock = ManualClock()
    var wantLive = false, recovering = false, live = false, error = ""
    var startAttempts = 0, fadeDone: ((Bool) -> Void)?
    var startSucceeds = true
    func stopGraph() { live = false }
    func stop() { stopGraph() }                       // Studio.stop(): no intent handling
    func run(live target: Bool) {                     // Studio.run(.idle / .live)
        stop(); error = ""; wantLive = target; guard target else { return }
        startAttempts += 1; live = startSucceeds
    }
    func recover(attempt: Int = 0) {
        if attempt == 0 {
            guard !recovering else { return }; recovering = true; wantLive = true
            fadeDone = { [self] _ in recover(attempt: -1) }; return
        }
        stop(); wantLive = true
        clock.after(attempt <= 0 ? 1.0 : 1.5) { [self] in
            guard wantLive else { recovering = false; return }
            run(live: true)
            if live { recovering = false; return }
            if attempt < 5 { recover(attempt: max(0, attempt) + 1) } else { recovering = false; wantLive = false }
        }
    }
}

/// Fake audio side for the real RecoveryController.
final class Rig {
    let clock = ManualClock()
    var fadeCallback: ((Bool) -> Void)?
    var teardowns = 0, startAttempts = 0, live = true, gaveUp = 0, acks = [Bool](), statuses = [String]()
    var startSucceedsOn = 1   // attempt number that succeeds; Int.max = never
    lazy var controller = RecoveryController(.init(
        fadeOut: { [unowned self] done in fadeCallback = done },
        fadeAcknowledged: { [unowned self] in acks.append($0) },
        status: { [unowned self] in statuses.append($0) },
        teardown: { [unowned self] in teardowns += 1; live = false },
        startLive: { [unowned self] in startAttempts += 1; live = startAttempts >= startSucceedsOn; return live },
        after: { [unowned self] d, f in clock.after(d, f) },
        gaveUp: { [unowned self] in gaveUp += 1 }))
    /// What Studio.stop()/run(.idle) does: tear down and cancel intent.
    func userStop() { controller.cancel(); teardowns += 1; live = false }
}

func check(_ ok: Bool, _ msg: @autoclosure () -> String, line: UInt = #line) {
    if !ok { print("FAIL (line \(line)): \(msg())"); exit(1) }
}

struct RecoveryIntentTests {
    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)

        // 1. REPRODUCTION (pre-fix logic): Stop while the fade callback is pending → live restart nobody asked for.
        do {
            let l = Legacy(); l.live = true
            l.recover()                       // device changed, fade-out pending
            l.run(live: false)                // user presses Stop Processing
            check(!l.live && !l.wantLive, "stopped state")
            l.fadeDone?(true)                 // the fade callback arrives late
            l.clock.fireAll()                 // 1 s settle delay passes
            check(l.live && l.startAttempts == 1, "expected the legacy bug to restart live, got live=\(l.live) attempts=\(l.startAttempts)")
            print("REPRODUCED (pre-fix logic): Stop with fade callback pending → live restarted (startAttempts \(l.startAttempts), wantLive=\(l.wantLive))")
        }
        // 2. Fixed: Stop while the fade callback is pending.
        do {
            let r = Rig(); r.controller.begin(hasGraph: true)
            check(r.fadeCallback != nil && r.controller.recovering, "fade pending")
            r.userStop()
            let teardownsAtStop = r.teardowns
            r.fadeCallback?(true); r.clock.fireAll()
            check(!r.live && r.startAttempts == 0 && r.teardowns == teardownsAtStop && r.acks.isEmpty, "stale fade callback acted: live=\(r.live) starts=\(r.startAttempts)")
            check(!r.controller.wantLive && !r.controller.recovering, "intent cleared")
            print("PASS: Stop while fade callback pending → stale callback is a no-op (no restart, no teardown, no ack handling)")
        }
        // 3. Fixed: fade never acknowledged (timeout path) then stop, callback fires with false.
        do {
            let r = Rig(); r.controller.begin(hasGraph: true); r.userStop(); r.fadeCallback?(false); r.clock.fireAll()
            check(r.startAttempts == 0 && !r.live, "timeout callback restarted")
            print("PASS: Stop, then the fade timeout (acknowledged=false) fires → no restart")
        }
        // 4. Fixed: Stop while the settle/retry delay is pending, and again after a failed attempt.
        do {
            let r = Rig(); r.startSucceedsOn = Int.max
            r.controller.begin(hasGraph: true); r.fadeCallback?(true)
            check(r.clock.pending == 1, "settle delay scheduled")
            r.userStop(); r.clock.fireAll()
            check(r.startAttempts == 0, "settle callback started live after stop")
            let r2 = Rig(); r2.startSucceedsOn = Int.max
            r2.controller.begin(hasGraph: true); r2.fadeCallback?(true); r2.clock.fireNext()   // attempt fails, retry armed
            check(r2.startAttempts == 1 && r2.clock.pending == 1, "retry armed")
            r2.userStop(); r2.clock.fireAll()
            check(r2.startAttempts == 1 && r2.gaveUp == 0, "retry survived stop (attempts \(r2.startAttempts))")
            print("PASS: Stop during settle delay and during a pending retry cancels both")
        }
        // 5. Fixed: Stop, then the user starts again; every stale callback from the first recovery stays dead.
        do {
            let r = Rig(); r.controller.begin(hasGraph: true); let stale = r.fadeCallback
            r.userStop(); r.controller.setWantLive(true); r.live = true          // user pressed Process System Audio
            stale?(true); r.clock.fireAll()
            check(r.startAttempts == 0 && r.live, "stale recovery interfered with user restart (starts \(r.startAttempts))")
            // A genuinely new device change still recovers.
            r.controller.begin(hasGraph: true); r.fadeCallback?(true); r.clock.fireAll()
            check(r.startAttempts == 1 && r.live && !r.controller.recovering, "new recovery after restart")
            print("PASS: stale callbacks cannot touch a user restart; a new device change recovers normally")
        }
        // 6. Recovery itself: success, retry-after-failure, bounded give-up.
        do {
            let r = Rig(); r.startSucceedsOn = 3
            r.controller.begin(hasGraph: true); r.fadeCallback?(true); r.clock.fireAll()
            check(r.live && r.startAttempts == 3 && !r.controller.recovering && r.gaveUp == 0, "retry to success: starts \(r.startAttempts)")
            let g = Rig(); g.startSucceedsOn = Int.max
            g.controller.begin(hasGraph: false); g.clock.fireAll()
            check(g.startAttempts == RecoveryController.maxRetries + 1 && g.gaveUp == 1 && !g.controller.wantLive && !g.controller.recovering, "give up: starts \(g.startAttempts)")
            // begin while recovering is ignored.
            let h = Rig(); h.controller.begin(hasGraph: true); h.controller.begin(hasGraph: true)
            check(h.statuses.count == 1, "double begin")
            print("PASS: recovery succeeds on 3rd attempt; gives up after \(RecoveryController.maxRetries + 1) attempts and clears intent; duplicate begin ignored")
        }

        // 7. EditGate: rejected edits are never published (the old @Published/didSet rollback published them twice).
        do {
            func tooMany() -> SceneState {
                var s = SceneState(); s.eq.left.mode = .expert
                s.eq.left.expert = (0..<(EQLimits.maxDynamicBands + 1)).map { i in
                    var b = EQBand(kind: .peak, frequency: 100 + Double(i) * 50, gain: 0, q: 2); b.dynamics.enabled = true; return b
                }
                return s
            }
            let good = SceneState(), bad = tooMany()
            check(bad.eq.dynamicRejection != nil, "fixture must be unsafe")
            var published = [SceneState](), applied = 0
            func offer(_ new: SceneState, applies: Bool = true, rebuild: Bool = false) -> EditOutcome {
                EditGate.commit(old: good, new: new, rejection: { $0.eq.dynamicRejection }, needsRebuild: { _, _ in rebuild },
                                apply: { _ in applied += 1; return applies }, publish: { published.append($0) })
            }
            let o = offer(bad)
            check(o == .rejected(bad.eq.dynamicRejection!) && published.isEmpty && applied == 0, "unsafe edit leaked: \(published.count) published, \(applied) applied")
            var edited = good; edited.volume = 0.5
            check(offer(edited, applies: false) == .rejected("The settings could not be applied (dynamic bands unprepared or audio busy). The previous settings were kept.") && published.isEmpty && applied == 1, "apply failure published")
            check(offer(edited) == .published(rebuild: false) && published == [edited] && applied == 2, "accepted edit")
            check(offer(edited, rebuild: true) == .published(rebuild: true) && published.count == 2 && applied == 2, "rebuild edit must not apply in place")
            check(offer(good) == .published(rebuild: false) && published.count == 2, "no-op edit publishes nothing")
            print("PASS: EditGate — unsafe and unappliable edits never published or applied-then-leaked; accepted edits published exactly once; rebuild path skips in-place apply")
        }
        print("RecoveryIntent PASS")
    }
}

extension RecoveryIntentTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Recovery intent")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { RecoveryIntentTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "RecoveryIntentTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "RecoveryIntentTests-stderr.txt")
        }
    }
}
