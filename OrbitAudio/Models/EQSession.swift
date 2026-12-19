import Combine
import Foundation

// MARK: - Undo/redo and A/B comparison

/// Owned by the app model. Records every EQ edit (coalescing drags), holds the A/B/C/D compare slots and, with a
/// `SnapshotStore`, the named snapshots. The live EQ is always the active slot; the other slots hold their own copies.
final class EQSession: ObservableObject {
    static let slotNames = ["A", "B", "C", "D"]
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var activeSlot = 0
    @Published private(set) var snapshots: [EQSnapshot] = []
    /// Visible reason the last profile operation or load failed, or nil.
    @Published var storeMessage: String?
    /// Slot contents; nil = never used (first visit copies the live EQ). The active slot's entry lags the live EQ.
    private var slots: [EQState?] = [nil, nil, nil, nil]
    private var undoStack: [EQState] = []
    private var redoStack: [EQState] = []
    private var lastRecord = Date.distantPast
    private var applying = false
    /// Value a restore/undo/redo just wrote; the binding echoes it back through `record` and that must not be an edit.
    private var echo: EQState?
    private let defaults: UserDefaults?
    private let store: SnapshotStore?
    static let limit = 200

    var showingB: Bool { activeSlot == 1 }
    /// The inactive slot "Copy to other" and the A/B toggle target: B while on A, otherwise A.
    var other: EQState { slots[activeSlot == 0 ? 1 : 0] ?? EQState() }

    init(defaults: UserDefaults? = .standard, store: SnapshotStore? = nil) {
        self.defaults = defaults
        self.store = store
        if let store, !store.document.slots.isEmpty {
            for (i, s) in store.document.slots.prefix(4).enumerated() { slots[i] = s }
            activeSlot = min(max(store.document.active, 0), 3)
        } else {
            // Pre-T07 persistence: `eqOtherSlot` is the inactive one of A/B, `eqShowingB` says which is live.
            let b = defaults?.bool(forKey: "eqShowingB") ?? false
            activeSlot = b ? 1 : 0
            slots[b ? 0 : 1] = (defaults?.data(forKey: "eqOtherSlot")).flatMap { try? JSONDecoder().decode(EQState.self, from: $0) } ?? EQState()
        }
        snapshots = store?.snapshots ?? []
        storeMessage = store?.loadNote
    }

    /// Call with the value an edit replaced. Edits less than 0.6 s apart form one undo step.
    /// `new` is the value the edit produced; when it is what undo/redo/restore just wrote, the call is that write's echo.
    func record(_ previous: EQState, new: EQState? = nil, now: Date = Date()) {
        if let expected = echo { echo = nil; if new == expected { return } }
        guard !applying else { return }
        if now.timeIntervalSince(lastRecord) > 0.6 {
            undoStack.append(previous)
            if undoStack.count > Self.limit { undoStack.removeFirst(undoStack.count - Self.limit) }
            redoStack.removeAll()
        }
        lastRecord = now
        publish()
    }

    /// Writes `value` to the live EQ and says whether the live EQ now has it (Studio's `EditGate` may refuse).
    typealias Commit = (EQState) -> Bool
    static let rejectedMessage = "That EQ change was rejected, so nothing was changed. Fix the message shown in Studio, then try again."

    /// Runs one history/slot action as a transaction. `change` edits history; it and the echo marker are rolled back
    /// when `commit` reports the live EQ did not take `value`. `keepEcho` is for callers whose write lands after return.
    private func transact(_ value: EQState, keepEcho: Bool, commit: Commit, change: () -> Void) -> Bool {
        let saved = (undoStack, redoStack, lastRecord, echo)
        change()
        applying = true; echo = value
        let ok = commit(value)
        applying = false
        if !ok {
            (undoStack, redoStack, lastRecord, echo) = saved
            publish()
            storeMessage = Self.rejectedMessage
            return false
        }
        if !keepEcho { echo = nil }
        lastRecord = .distantPast
        publish()
        return true
    }

    @discardableResult
    func reset(current: EQState, commit: Commit) -> Bool {
        let flat = EQState()
        guard flat != current else { return true }
        return transact(flat, keepEcho: false, commit: commit) {
            undoStack.append(current)
            if undoStack.count > Self.limit { undoStack.removeFirst() }
            redoStack.removeAll()
        }
    }

    func undo(_ state: inout EQState) {
        guard let previous = undoStack.last else { return }
        _ = transact(previous, keepEcho: true, commit: { state = $0; return true }) { undoStack.removeLast(); redoStack.append(state) }
    }

    func redo(_ state: inout EQState) {
        guard let next = redoStack.last else { return }
        _ = transact(next, keepEcho: true, commit: { state = $0; return true }) { redoStack.removeLast(); undoStack.append(state) }
    }

    /// Transactional forms: nothing in the session changes unless `commit` returns true.
    @discardableResult
    func undo(current: EQState, commit: Commit) -> Bool {
        guard let previous = undoStack.last else { return false }
        return transact(previous, keepEcho: false, commit: commit) { undoStack.removeLast(); redoStack.append(current) }
    }

    @discardableResult
    func redo(current: EQState, commit: Commit) -> Bool {
        guard let next = redoStack.last else { return false }
        return transact(next, keepEcho: false, commit: commit) { redoStack.removeLast(); undoStack.append(current) }
    }

    // MARK: A/B/C/D

    /// Legacy A ⇄ B toggle (from C or D it goes to A). Undo history stays with the timeline.
    func toggleSlot(_ state: inout EQState) { select(activeSlot == 0 ? 1 : 0, &state) }

    func select(_ index: Int, _ state: inout EQState) { _ = select(index, current: state, keepEcho: true) { state = $0; return true } }

    /// Makes `index` the live EQ. The current live EQ is kept in its own slot; a never-used slot starts as a copy of it.
    /// The slot table, active slot and persistence change only after `commit` accepted the new live EQ.
    @discardableResult
    func select(_ index: Int, current: EQState, commit: Commit) -> Bool { select(index, current: current, keepEcho: false, commit: commit) }

    private func select(_ index: Int, current: EQState, keepEcho: Bool, commit: Commit) -> Bool {
        guard (0..<4).contains(index), index != activeSlot else { return false }
        var next = slots
        next[activeSlot] = current
        guard transact(next[index] ?? current, keepEcho: keepEcho, commit: commit, change: {}) else { return false }
        slots = next; activeSlot = index
        persist()
        return true
    }

    func copyToOther(_ state: EQState) { copy(state, to: activeSlot == 0 ? 1 : 0) }

    func copy(_ state: EQState, to index: Int) {
        guard (0..<4).contains(index), index != activeSlot else { return }
        slots[index] = state; persist()
    }

    // MARK: snapshots

    private func profileError(_ error: Error) -> Error {
        switch error {
        case SnapshotStore.StoreError.locked: storeMessage = "That snapshot is locked. Unlock it to change or delete it."
        case SnapshotStore.StoreError.newerVersion: storeMessage = "Profiles come from a newer version of Orbit and are read-only here."
        case SnapshotStore.StoreError.notFound: storeMessage = "That snapshot no longer exists."
        case SnapshotStore.StoreError.emptyName: storeMessage = "A snapshot needs a name."
        default: storeMessage = "Couldn’t save profiles: \(error.localizedDescription). Nothing was changed."
        }
        return error
    }

    private func profile<T>(_ work: (SnapshotStore) throws -> T) throws -> T {
        guard let store else { throw SnapshotStore.StoreError.notFound }
        do { let r = try work(store); snapshots = store.snapshots; storeMessage = nil; return r }
        catch { snapshots = store.snapshots; throw profileError(error) }
    }

    @discardableResult
    func saveSnapshot(_ state: EQState, name: String? = nil) throws -> EQSnapshot {
        try profile { try $0.add(name: name ?? "Snapshot \($0.snapshots.count + 1)", state: state) }
    }
    func overwriteSnapshot(_ id: UUID, _ state: EQState) throws { try profile { try $0.overwrite(id, state: state) } }
    func renameSnapshot(_ id: UUID, _ name: String) throws { try profile { try $0.rename(id, name) } }
    func setLocked(_ id: UUID, _ locked: Bool) throws { try profile { try $0.setLocked(id, locked) } }
    @discardableResult func duplicateSnapshot(_ id: UUID) throws -> EQSnapshot { try profile { try $0.duplicate(id) } }
    func deleteSnapshot(_ id: UUID) throws { try profile { try $0.delete(id) } }

    /// Makes the snapshot the live EQ as one undoable step. The snapshot itself is never changed.
    func restore(_ id: UUID, _ state: inout EQState) throws {
        try restore(id, current: state, keepEcho: true) { state = $0; return true }
    }

    /// Transactional: history, redo, echo marker and message are untouched unless `commit` accepted the snapshot.
    /// Returns whether the live EQ changed.
    @discardableResult
    func restore(_ id: UUID, current: EQState, commit: Commit) throws -> Bool {
        try restore(id, current: current, keepEcho: false, commit: commit)
    }

    @discardableResult private func restore(_ id: UUID, current: EQState, keepEcho: Bool, commit: Commit) throws -> Bool {
        guard let snap = try profile({ store in store.snapshot(id) }) else { throw profileError(SnapshotStore.StoreError.notFound) }
        guard snap.state != current else { return false }
        return transact(snap.state, keepEcho: keepEcho, commit: commit) {
            undoStack.append(current)
            if undoStack.count > Self.limit { undoStack.removeFirst(undoStack.count - Self.limit) }
            redoStack.removeAll()
        }
    }

    private func publish() {
        if canUndo != !undoStack.isEmpty { canUndo = !undoStack.isEmpty }
        if canRedo != !redoStack.isEmpty { canRedo = !redoStack.isEmpty }
    }

    private func persist() {
        // Legacy keys keep A/B readable by older builds.
        if activeSlot < 2 { defaults?.set(try? JSONEncoder().encode(slots[1 - activeSlot] ?? EQState()), forKey: "eqOtherSlot") }
        defaults?.set(activeSlot == 1, forKey: "eqShowingB")
        guard let store else { return }
        do { try store.setSlots(slots, active: activeSlot) } catch { storeMessage = "Couldn’t save compare slots: \(error.localizedDescription)" }
    }
}
