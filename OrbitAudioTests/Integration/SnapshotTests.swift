import Testing
import Foundation

/// T07: protected experiments. Versioned native snapshots (save, duplicate, lock, undoable restore), A/B/C/D slots that
/// keep the legacy A/B contents, and atomic saves with a last-good copy. Everything runs against a private temp
/// directory and a private UserDefaults suite with synthetic curves: no real user settings are read or written.
struct SnapshotTests {
    static let rate = 48_000.0

    static func fail(_ message: String) -> Never { print("FAIL: \(message)"); exit(1) }
    static func check(_ ok: Bool, _ message: String) { if !ok { fail(message) } }

    /// Four clearly different synthetic curves.
    static let curves: [EQState] = (0..<4).map(make)
    static func curve(_ i: Int) -> EQState { curves[i] }
    static func make(_ i: Int) -> EQState {
        var s = EQState(); s.left.mode = .expert; s.left.design = .matched
        let hz = [100.0, 500, 2_000, 8_000][i], gain = [4.0, -3, 5, -6][i]
        s.left.expert = [EQBand(kind: .peak, frequency: hz, gain: gain, q: 2), EQBand(kind: .highShelf, frequency: 9_000, gain: Double(i) - 1.5, q: 0.7)]
        return s
    }

    static func response(_ s: EQState) -> [Double] { { let a = s.analysis(rate: rate); return [a.peak, a.average] }() }

    static func tempDir(_ tag: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SnapshotTests-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func suite() -> (UserDefaults, () -> Void) {
        let name = "local.hashem.SnapshotTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        return (d, { d.removePersistentDomain(forName: name) })
    }
    static func session(_ dir: URL, _ d: UserDefaults?) -> EQSession { EQSession(defaults: d, store: SnapshotStore(directory: dir, legacy: d)) }
    static func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    static func main() throws {
        let standardBefore = [UserDefaults.standard.data(forKey: "eqOtherSlot"), UserDefaults.standard.data(forKey: "eqSlots")]
        try legacyCompatibility()
        try fourSlots()
        try snapshotsSurviveRelaunch()
        try lockAndDuplicate()
        try atomicSaves()
        try versioning()
        try futureFormats()
        try transactions()
        let standardAfter = [UserDefaults.standard.data(forKey: "eqOtherSlot"), UserDefaults.standard.data(forKey: "eqSlots")]
        check(standardBefore == standardAfter, "tests must not touch the real defaults")
        print("PASS: T07 complete")
    }

    // MARK: legacy A/B

    static func legacyCompatibility() throws {
        for showingB in [false, true] {
            let (d, cleanup) = suite(); defer { cleanup() }
            // Exactly what the pre-T07 EQSession persisted.
            d.set(try JSONEncoder().encode(curve(1)), forKey: "eqOtherSlot")
            d.set(showingB, forKey: "eqShowingB")
            let dir = tempDir("legacy"); defer { try? FileManager.default.removeItem(at: dir) }
            let s = session(dir, d)
            check(s.showingB == showingB && s.activeSlot == (showingB ? 1 : 0), "active A/B slot preserved (showingB=\(showingB))")
            var live = curve(0)
            check(s.other == curve(1), "inactive A/B content preserved (showingB=\(showingB)) active=\(s.activeSlot) other==default:\(s.other == EQState())")
            s.toggleSlot(&live)
            check(live == curve(1) && s.showingB != showingB, "toggle swaps to the legacy other slot")
            s.toggleSlot(&live)
            check(live == curve(0), "toggle back restores the live content")
        }
        // Legacy session without a store still works (defaults only, nil defaults too).
        let s = EQSession(defaults: nil); var live = EQState()
        s.toggleSlot(&live); check(s.showingB, "no-store session toggles")
        // Old-format EQState JSON (fewer keys) still decodes.
        let old = #"{"enabled":true,"left":{}}"#.data(using: .utf8)!
        check((try? JSONDecoder().decode(EQState.self, from: old)) != nil, "legacy EQState JSON decodes")
        print("PASS: legacy A/B contents and active slot survive")
    }

    // MARK: A/B/C/D

    static func fourSlots() throws {
        let (d, cleanup) = suite(); defer { cleanup() }
        let dir = tempDir("slots"); defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(dir, d)
        var live = curve(0)
        for (i, name) in ["A", "B", "C", "D"].enumerated() {
            check(EQSession.slotNames[i] == name, "slot names")
            s.select(i, &live)
            check(s.activeSlot == i, "selected \(name)")
            live = curve(i)            // each slot gets its own curve
        }
        s.select(0, &live)
        for i in 0..<4 {
            s.select(i, &live)
            check(live == curve(i), "slot \(i) keeps its own contents")
        }
        // Edit D; A, B, C stay untouched.
        live.left.expert[0].gain = 12
        s.select(0, &live); check(live == curve(0), "A untouched by editing D")
        s.select(1, &live); check(live == curve(1), "B untouched")
        s.select(2, &live); check(live == curve(2), "C untouched")
        s.select(3, &live); check(live.left.expert[0].gain == 12, "D keeps its edit")
        // Relaunch preserves slots and the active slot.
        s.select(2, &live)
        let again = session(dir, d); var live2 = curve(2)
        check(again.activeSlot == 2, "active slot persists across relaunch")
        again.select(3, &live2); check(live2.left.expert[0].gain == 12, "D persists across relaunch")
        again.select(0, &live2); check(live2 == curve(0), "A persists across relaunch")
        // Copy to another slot.
        again.copy(live2, to: 1); again.select(1, &live2); check(live2 == curve(0), "copy to slot")
        print("PASS: A/B/C/D slots are independent and persist")
    }

    // MARK: snapshots

    static func snapshotsSurviveRelaunch() throws {
        let (d, cleanup) = suite(); defer { cleanup() }
        let dir = tempDir("snap"); defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(dir, d)
        var ids: [UUID] = []
        for i in 0..<4 { ids.append(try s.saveSnapshot(curve(i), name: "Curve \(i)").id) }
                for i in 0..<4 { for j in (i + 1)..<4 where j < 4 { check(response(curve(i)) != response(curve(j)), "synthetic curves \(i)/\(j) must differ") } }

        // Relaunch.
        let again = session(dir, d)
        check(again.snapshots.map(\.name) == (0..<4).map { "Curve \($0)" }, "four snapshots reload in order")
        check(again.snapshots.map(\.id) == ids, "ids persist")
        // Compare: stored curves equal originals and their responses are four distinct curves.
        let responses = again.snapshots.map { response($0.state) }
        for i in 0..<4 { check(again.snapshots[i].state == curve(i) && responses[i] == response(curve(i)), "snapshot \(i) matches its curve") }
        check(Set(responses.map { $0.map { String(format: "%.4f", $0) }.joined(separator: ",") }).count == 4, "four distinct responses")

        // Restore each, with undo/redo.
        var live = EQState()
        for i in 0..<4 {
            let before = live
            try again.restore(ids[i], &live)
            check(live == curve(i), "restore \(i)")
            check(again.canUndo, "restore is undoable")
            again.undo(&live); check(live == before, "undo restores the state before restore \(i)")
            check(again.canRedo, "redo available")
            again.redo(&live); check(live == curve(i), "redo re-applies restore \(i)")
            again.record(before, new: live)
        }
        // Echo handling: restore, then simulated Studio echo must leave exactly one undo step and no redo wipe.
        let e = session(dir, d); var l = curve(0)
        try e.restore(ids[1], &l); e.record(curve(0), new: l)
        e.undo(&l); e.record(curve(1), new: l)
        check(l == curve(0) && e.canRedo, "undo echo keeps redo")
        e.redo(&l); e.record(curve(0), new: l)
        check(l == curve(1) && !e.canRedo && e.canUndo, "redo echo keeps undo")

        // Editing live after a restore changes no snapshot.
        var edited = curve(2); edited.left.expert[0].gain = -9
        check(again.snapshots[2].state == curve(2), "editing live does not touch snapshots")
        let reread = session(dir, d)
        check((0..<4).allSatisfy { reread.snapshots[$0].state == curve($0) }, "stored snapshots unchanged on disk")
        // Overwrite one unlocked snapshot: others stay.
        try again.overwriteSnapshot(ids[2], edited)
        let r2 = session(dir, d)
        check(r2.snapshots[2].state == edited && r2.snapshots[0].state == curve(0) && r2.snapshots[1].state == curve(1) && r2.snapshots[3].state == curve(3), "overwrite touches only the target")
        print("PASS: four curves saved, relaunched, compared, restored (undoable), others untouched")
    }

    static func lockAndDuplicate() throws {
        let (d, cleanup) = suite(); defer { cleanup() }
        let dir = tempDir("lock"); defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(dir, d)
        let original = try s.saveSnapshot(curve(0), name: "Reference")
        try s.setLocked(original.id, true)
        let file = SnapshotStore.fileURL(in: dir)
        let lockedBytes = bytes(file)
        func expectLocked(_ what: String, _ op: () throws -> Void) {
            do { try op(); fail("\(what) must be refused on a locked snapshot") }
            catch SnapshotStore.StoreError.locked { }
            catch { fail("\(what) threw \(error)") }
            check(bytes(file) == lockedBytes, "\(what) must leave the file byte-identical")
        }
        expectLocked("overwrite") { try s.overwriteSnapshot(original.id, curve(3)) }
        expectLocked("delete") { try s.deleteSnapshot(original.id) }
        expectLocked("rename") { try s.renameSnapshot(original.id, "Other") }
        // Restoring from a locked snapshot is allowed and never mutates it.
        var live = curve(3); try s.restore(original.id, &live); live.left.expert[0].gain = 99
        check(s.snapshots[0].state == curve(0) && bytes(file) == lockedBytes, "restore + live edit leave the locked original untouched")
        // Duplicate is an unlocked independent copy.
        let copy = try s.duplicateSnapshot(original.id)
        check(copy.id != original.id && !copy.locked && copy.state == original.state && copy.name != original.name, "duplicate is unlocked copy")
        try s.overwriteSnapshot(copy.id, curve(2))
        try s.renameSnapshot(copy.id, "Work copy")
        check(s.snapshots.first { $0.id == original.id }!.state == curve(0), "editing the duplicate leaves the locked original")
        try s.deleteSnapshot(copy.id)
        // Lock persists; unlock then allows edits.
        let r = session(dir, d)
        check(r.snapshots.count == 1 && r.snapshots[0].locked, "lock persists across relaunch")
        try r.setLocked(original.id, false); try r.deleteSnapshot(original.id)
        check(r.snapshots.isEmpty, "unlocked snapshot deletes")
        do { try r.restore(UUID(), &live); fail("unknown id") } catch SnapshotStore.StoreError.notFound { }
        print("PASS: lock protects originals; duplicate yields an independent unlocked copy")
    }

    // MARK: atomic saves

    static func atomicSaves() throws {
        let dir = tempDir("atomic"); defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(directory: dir, legacy: nil)
        let a = try store.add(name: "One", state: curve(0))
        let main = SnapshotStore.fileURL(in: dir), good = SnapshotStore.lastGoodURL(in: dir)
        check(FileManager.default.fileExists(atPath: main.path), "main file written")
        _ = try store.add(name: "Two", state: curve(1))
        check(bytes(good) != nil, "last-good copy exists after second save")
        let good1 = try JSONDecoder().decode(ProfileDocument.self, from: bytes(good)!)
        check(good1.snapshots.map(\.name) == ["One"], "last-good holds the previous save")

        // A failure before commit changes nothing, in memory or on disk.
        let before = bytes(main), beforeGood = bytes(good)
        store.beforeCommit = { throw CocoaError(.fileWriteOutOfSpace) }
        do { _ = try store.add(name: "Three", state: curve(2)); fail("injected failure must surface") } catch is CocoaError { }
        store.beforeCommit = nil
        check(bytes(main) == before && bytes(good) == beforeGood && store.document.snapshots.count == 2, "failed save leaves disk and memory unchanged")
        check(!FileManager.default.fileExists(atPath: SnapshotStore.tempURL(in: dir).path), "temp file cleaned up")

        // Torn main file (crash mid-write is simulated by truncation): load falls back to last-good.
        try Data(bytes(main)!.prefix(40)).write(to: main)
        let torn = SnapshotStore(directory: dir, legacy: nil)
        check(torn.document.snapshots.map(\.name) == ["One"] && torn.loadNote != nil, "torn main falls back to last-good with a note")
        // A save after recovery must not replace the good backup with the torn main.
        _ = try torn.add(name: "After", state: curve(3))
        let healed = SnapshotStore(directory: dir, legacy: nil)
        check(healed.document.snapshots.map(\.name) == ["One", "After"] && healed.loadNote == nil, "recovered store saves normally")
        // Stale partial temp file from a crash is ignored.
        try Data("{\"version\":1,".utf8).write(to: SnapshotStore.tempURL(in: dir))
        let stale = SnapshotStore(directory: dir, legacy: nil)
        check(stale.document.snapshots.count == 2, "stale temp ignored")
        _ = try stale.add(name: "Z", state: curve(0))
        check(SnapshotStore(directory: dir, legacy: nil).document.snapshots.count == 3, "save over stale temp works")
        // Both corrupt: empty, not a crash, and the corrupt files are not silently deleted.
        try Data("garbage".utf8).write(to: main); try Data("garbage".utf8).write(to: good)
        let dead = SnapshotStore(directory: dir, legacy: nil)
        check(dead.document.snapshots.isEmpty && dead.loadNote != nil, "unrecoverable store starts empty with a note")
        _ = a
        print("PASS: atomic saves, last-good fallback, torn/stale/corrupt files handled")
    }

    // MARK: versioning

    static func versioning() throws {
        let dir = tempDir("version"); defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnapshotStore(directory: dir, legacy: nil)
        _ = try store.add(name: "V", state: curve(0))
        let json = try JSONSerialization.jsonObject(with: bytes(SnapshotStore.fileURL(in: dir))!) as! [String: Any]
        check(json["version"] as? Int == SnapshotStore.currentVersion, "document is versioned")
        let snap = (json["snapshots"] as! [[String: Any]])[0]
        check(snap["version"] as? Int == EQSnapshot.currentVersion, "snapshot is versioned")

        // A file written by a newer build is never overwritten.
        var newer = json; newer["version"] = SnapshotStore.currentVersion + 1
        let newerData = try JSONSerialization.data(withJSONObject: newer)
        try newerData.write(to: SnapshotStore.fileURL(in: dir))
        let ro = SnapshotStore(directory: dir, legacy: nil)
        check(ro.readOnly && ro.loadNote != nil, "newer file opens read-only")
        do { _ = try ro.add(name: "X", state: curve(1)); fail("read-only store must refuse writes") } catch SnapshotStore.StoreError.newerVersion { }
        check(bytes(SnapshotStore.fileURL(in: dir)) == newerData, "newer file is left byte-identical")

        // A snapshot with unknown future keys / missing optional keys still decodes.
        let tolerant = #"{"version":1,"snapshots":[{"version":1,"id":"\#(UUID().uuidString)","name":"N","created":0,"locked":true,"state":{},"future":1}],"active":0}"#
        try Data(tolerant.utf8).write(to: SnapshotStore.fileURL(in: dir))
        let t = SnapshotStore(directory: dir, legacy: nil)
        check(t.document.snapshots.count == 1 && t.document.snapshots[0].locked && !t.readOnly, "tolerant decode")
        print("PASS: versioned files; newer versions are protected")
    }

    // MARK: future formats (probe version before decoding the schema)

    static func futureFormats() throws {
        let futures = [#"{"version":2,"snapshots":{},"slots":"x"}"#, #"{"version":99,"unknown":[1,2,3]}"#]
        for future in futures {
            for corruptMain in [false, true] {
                let dir = tempDir("future"); defer { try? FileManager.default.removeItem(at: dir) }
                let main = SnapshotStore.fileURL(in: dir), good = SnapshotStore.lastGoodURL(in: dir)
                let fut = Data(future.utf8), junk = Data("{torn".utf8)
                // Newer main; or corrupt main with a newer backup.
                try (corruptMain ? junk : fut).write(to: main)
                if corruptMain { try fut.write(to: good) }
                let d: (UserDefaults, () -> Void) = suite(); defer { d.1() }
                let store = SnapshotStore(directory: dir, legacy: d.0)
                check(store.readOnly && store.loadNote != nil, "future file read-only (corruptMain=\(corruptMain)) \(future)")
                let sess = EQSession(defaults: d.0, store: store)
                for _ in 0..<3 {
                    _ = try? sess.saveSnapshot(curve(0)); var live = curve(1)
                    sess.select(1, &live); sess.copy(curve(2), to: 3)
                }
                check(sess.storeMessage != nil, "future format is explained to the user")
                check(bytes(corruptMain ? good : main) == fut, "future file byte-identical after repeated writes (corruptMain=\(corruptMain))")
                check(bytes(main) == (corruptMain ? junk : fut), "main untouched too")
                let again = SnapshotStore(directory: dir, legacy: d.0)
                check(again.readOnly, "still read-only on the next launch")
            }
        }
        // A valid main must not clobber a newer backup when it saves.
        let dir = tempDir("futurebackup"); defer { try? FileManager.default.removeItem(at: dir) }
        let s0 = SnapshotStore(directory: dir, legacy: nil); _ = try s0.add(name: "A", state: curve(0))
        let fut = Data(#"{"version":7,"x":1}"#.utf8); try fut.write(to: SnapshotStore.lastGoodURL(in: dir))
        let s1 = SnapshotStore(directory: dir, legacy: nil); _ = try s1.add(name: "B", state: curve(1))
        check(bytes(SnapshotStore.lastGoodURL(in: dir)) == fut, "newer backup is not replaced by a save")
        print("PASS: newer-format files (main, or backup behind a corrupt main) are never overwritten")
    }

    // MARK: transactional restore / slots / undo / redo behind a real EditGate

    final class Harness {
        let session: EQSession
        var live: EQState
        var reject = false
        var persists = 0
        init(_ s: EQSession, _ live: EQState) { session = s; self.live = live }
        /// Studio's setter: EditGate, then record for accepted edits.
        func write(_ new: EQState) -> Bool {
            let old = live
            _ = EditGate.commit(old: old, new: new, rejection: { _ in self.reject ? "unsafe" : nil }, needsRebuild: { _, _ in false },
                                apply: { _ in true }, publish: { self.live = $0; self.session.record(old, new: $0) })
            return live == new
        }
        func edit(_ new: EQState) { check(write(new), "edit accepted") }
        func undo() -> Bool { session.undo(current: live) { self.write($0) } }
        func redo() -> Bool { session.redo(current: live) { self.write($0) } }
        func select(_ i: Int) -> Bool { session.select(i, current: live) { self.write($0) } }
        func restore(_ id: UUID) throws -> Bool { try session.restore(id, current: live) { self.write($0) } }
    }

    static func transactions() throws {
        let (d, cleanup) = suite(); defer { cleanup() }
        let dir = tempDir("txn"); defer { try? FileManager.default.removeItem(at: dir) }
        let s = session(dir, d)
        let h = Harness(s, curve(0))
        let snap = try s.saveSnapshot(curve(3), name: "Target")
        let t0 = Date(timeIntervalSince1970: 1_000)
        // Build history: 0 -> 1 -> 2 with two undo steps, then undo once so redo exists.
        s.record(curve(0), new: curve(1), now: t0); h.live = curve(1)
        s.record(curve(1), new: curve(2), now: t0 + 5); h.live = curve(2)
        check(h.undo() && h.live == curve(1) && s.canRedo, "setup: undo accepted, redo available")
        s.copy(curve(3), to: 2)   // slot C differs from the live EQ, so switching to it is a real change
        let slotsFile = bytes(SnapshotStore.fileURL(in: dir)); let legacyBefore = d.data(forKey: "eqOtherSlot"); let showingBefore = d.bool(forKey: "eqShowingB")
        let committedSlot = s.activeSlot

        // 1. Rejected restore: no history, no redo loss, no echo, no persistence; the message is visible.
        h.reject = true
        check(try h.restore(snap.id) == false && h.live == curve(1), "rejected restore leaves the EQ")
        check(s.canRedo && s.storeMessage != nil, "rejected restore keeps redo and explains itself")
        // 2. Rejected slot switch: slot, table and persistence untouched.
        check(!h.select(2) && s.activeSlot == committedSlot, "rejected slot switch keeps the active slot")
        check(bytes(SnapshotStore.fileURL(in: dir)) == slotsFile && d.data(forKey: "eqOtherSlot") == legacyBefore && d.bool(forKey: "eqShowingB") == showingBefore, "rejected restore/slot persisted nothing")
        // 3. Rejected undo and redo keep both stacks.
        check(!h.undo() && !h.redo() && h.live == curve(1) && s.canUndo && s.canRedo, "rejected undo/redo keep both stacks")
        h.reject = false
        // No stale echo: the next real edit must be recorded as an edit (not swallowed as an echo of a rejected action).
        let before = h.live
        h.edit(curve(3))
        check(s.canUndo && !s.canRedo, "normal edit after rejections is recorded and clears redo")
        check(h.undo() && h.live == before, "that edit undoes to the prior value (echo not stale)")
        // A rejected slot switch must not make the later switch behave differently.
        check(h.select(2) && s.activeSlot == 2 && h.live == curve(3), "slot switch works after rejection")
        check(h.select(0) && h.live == before, "switching back restores the slot content")

        // 4. Accepted restore is exactly one undo step.
        h.edit(curve(2))   // distinct from snapshot
        /// Undo steps available; walks to the bottom and back so the session is left as found.
        func depth() -> Int { var n = 0; while n < 50, h.undo() { n += 1 }; for _ in 0..<n { check(h.redo(), "redo back") }; return n }
        let n0 = depth()
        check(try h.restore(snap.id) && h.live == curve(3), "accepted restore applies")
        check(depth() == n0 + 1, "accepted restore adds exactly one undo step")
        check(h.undo() && h.live == curve(2), "one undo reverts the restore")
        print("PASS: rejected restore/slot/undo/redo are transactional; normal edits and accepted restore behave")
    }
}

extension SnapshotTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Snapshot")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try SnapshotTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "SnapshotTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "SnapshotTests-stderr.txt")
        }
    }
}
