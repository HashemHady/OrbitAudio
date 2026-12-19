import Foundation

// MARK: - Edit gate and output recovery (pure logic, testable without audio hardware)

/// Result of offering an edit to `EditGate.commit`.
enum EditOutcome: Equatable {
    case rejected(String)
    /// Published; `rebuild` says the running graph must be rebuilt for it.
    case published(rebuild: Bool)
}

/// Validates an edit *before* anything observes it. `@Published` var + `didSet` rollback publishes the rejected value
/// to every subscriber (SwiftUI, Combine) and then the old one again; here a rejected edit is never published, never
/// recorded in undo history and never scheduled for persistence.
enum EditGate {
    /// - rejection: visible reason the new state is unsafe, or nil.
    /// - needsRebuild: whether the running graph must be rebuilt instead of updated in place.
    /// - apply: updates the running graph in place; false means it could not take the state (nothing was changed).
    /// - publish: makes the state visible/persistable; called exactly once, only for accepted edits.
    static func commit<S: Equatable>(old: S, new: S, rejection: (S) -> String?, needsRebuild: (S, S) -> Bool,
                                     apply: (S) -> Bool, publish: (S) -> Void) -> EditOutcome {
        if new == old { return .published(rebuild: false) }
        if let reason = rejection(new) { return .rejected(reason) }
        let rebuild = needsRebuild(old, new)
        if !rebuild && !apply(new) { return .rejected("The settings could not be applied (dynamic bands unprepared or audio busy). The previous settings were kept.") }
        publish(new)
        return .published(rebuild: rebuild)
    }
}

/// Output-recovery state machine behind Studio's "Output changed. Reconnecting…". Every asynchronous step (fade
/// acknowledgement, retry delay) captures the generation it started in; an explicit stop or start bumps the generation,
/// so a callback that was already pending can never tear down, restart or re-arm anything afterwards.
final class RecoveryController {
    struct Hooks {
        /// Fades the running graph down and calls back (once) with whether the render callback acknowledged it.
        var fadeOut: (@escaping (Bool) -> Void) -> Void
        var fadeAcknowledged: (Bool) -> Void = { _ in }
        var status: (String) -> Void = { _ in }
        /// Tears the audio graph down. Must not call back into the controller.
        var teardown: () -> Void
        /// Starts live processing; true when it is running.
        var startLive: () -> Bool
        var after: (Double, @escaping () -> Void) -> Void
        var gaveUp: () -> Void = {}
    }
    static let maxRetries = 5
    private(set) var generation = 0
    private(set) var wantLive = false
    private(set) var recovering = false
    let hooks: Hooks
    init(_ hooks: Hooks) { self.hooks = hooks }

    /// Explicit user action (stop, start, preview) or app teardown: invalidates every pending recovery callback.
    func cancel() { generation &+= 1; wantLive = false; recovering = false }
    /// Whether work captured at `generation` may still run.
    func isCurrent(_ g: Int) -> Bool { g == generation }
    /// Live processing is established by someone else (user start): remember the intent for future recoveries.
    func setWantLive(_ value: Bool) { wantLive = value }

    func begin(hasGraph: Bool) {
        guard !recovering else { return }
        recovering = true; wantLive = true
        let g = generation
        hooks.status("Output changed. Reconnecting…")
        let proceed: (Bool) -> Void = { [weak self] acknowledged in
            guard let self, self.isCurrent(g) else { return }
            self.hooks.fadeAcknowledged(acknowledged)
            self.attempt(0, g)
        }
        if hasGraph { hooks.fadeOut(proceed) } else { proceed(true) }
    }

    private func attempt(_ n: Int, _ g: Int) {
        guard isCurrent(g) else { return }
        hooks.teardown(); hooks.status("Output changed. Reconnecting…")
        hooks.after(n == 0 ? 1.0 : 1.5) { [weak self] in
            guard let self, self.isCurrent(g), self.wantLive else { return }
            if self.hooks.startLive() { self.recovering = false; return }
            guard self.isCurrent(g) else { return }
            if n < Self.maxRetries { self.attempt(n + 1, g) }
            else { self.recovering = false; self.wantLive = false; self.hooks.gaveUp() }
        }
    }
}
