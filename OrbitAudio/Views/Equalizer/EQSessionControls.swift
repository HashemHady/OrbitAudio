import SwiftUI

struct EQSessionControls: View {
    @ObservedObject var session: EQSession
    @Binding var state: EQState
    var live: (() -> EQState)? = nil
    @State private var keys = EQUndoKeyMonitor()
    /// Writes the live EQ and says whether it took the value.
    private func commit(_ v: EQState) -> Bool { state = v; return (live?() ?? state) == v }
    /// Every failure already sets `session.storeMessage`, which is shown (and announced) below; none is dropped.
    private func run<T>(_ work: () throws -> T) {
        do { _ = try work() } catch { if session.storeMessage == nil { session.storeMessage = "Couldn’t complete that: \(error.localizedDescription)" } }
    }
    var body: some View {
        HStack(spacing: 6) {
            Button { session.undo(current: state) { commit($0) } } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!session.canUndo)
                .help("Undo EQ change (⌘Z)").accessibilityLabel("Undo")
            Button { session.redo(current: state) { commit($0) } } label: { Image(systemName: "arrow.uturn.forward") }
                .disabled(!session.canRedo)
                .help("Redo EQ change (⇧⌘Z)").accessibilityLabel("Redo")
            Divider().frame(height: 15)
            Picker("Compare slot", selection: Binding(get: { session.activeSlot }, set: { session.select($0, current: state) { v in commit(v) } })) {
                ForEach(0..<4, id: \.self) { Text(EQSession.slotNames[$0]).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 130)
            .help("Switch between four complete EQ settings. Turn on Level match for a fair comparison.")
            Menu("Copy to") {
                ForEach((0..<4).filter { $0 != session.activeSlot }, id: \.self) { i in
                    Button(EQSession.slotNames[i]) { session.copy(state, to: i) }
                }
            }.fixedSize().help("Copy the current EQ into another comparison slot")
            Menu {
                Button("Save Current as Snapshot") { run { try session.saveSnapshot(state) } }
                if !session.snapshots.isEmpty { Divider() }
                ForEach(session.snapshots) { snap in
                    Menu((snap.locked ? "🔒 " : "") + snap.name) {
                        Button("Restore") { run { try session.restore(snap.id, current: state) { v in commit(v) } } }
                        Button("Duplicate") { run { try session.duplicateSnapshot(snap.id) } }
                        Button(snap.locked ? "Unlock" : "Lock") { run { try session.setLocked(snap.id, !snap.locked) } }
                        Button("Overwrite with Current") { run { try session.overwriteSnapshot(snap.id, state) } }.disabled(snap.locked)
                        Button("Delete") { run { try session.deleteSnapshot(snap.id) } }.disabled(snap.locked)
                    }
                }
            } label: { Label("Snapshots", systemImage: "camera") }
            .fixedSize().help("Named, lockable EQ snapshots. Restoring is undoable.")
            if let message = session.storeMessage {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.white).fontWeight(.semibold)
                    Text(message).font(.caption).lineLimit(2).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 260, alignment: .leading)
                    Button("Dismiss") { session.storeMessage = nil }.buttonStyle(.link).accessibilityHint("Hides this message")
                }
                .help(message).accessibilityElement(children: .combine).accessibilityLabel("Profiles problem: \(message)")
            }
        }
        .controlSize(.small)
        .onAppear {
            keys.install(undo: { session.undo(current: state) { commit($0) } },
                         redo: { session.redo(current: state) { commit($0) } })
        }
        .onDisappear { keys.remove() }
    }
}
