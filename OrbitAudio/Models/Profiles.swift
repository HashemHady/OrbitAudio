import Foundation

/// T07: native, versioned EQ snapshots and the A/B/C/D slot table, stored in one JSON document.
/// Saves are atomic (temp file, fsync, validate, rename) and keep a last-good copy; a file written by a newer build is
/// opened read-only and never overwritten.

/// One named, optionally locked EQ. Locked snapshots cannot be overwritten, renamed or deleted until unlocked.
struct EQSnapshot: Codable, Equatable, Identifiable {
    static let currentVersion = 1
    var version = EQSnapshot.currentVersion
    var id = UUID()
    var name: String
    var created = Date()
    var locked = false
    var state: EQState

    init(name: String, state: EQState) { self.name = name; self.state = state }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Snapshot"
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date(timeIntervalSince1970: 0)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        state = try c.decodeIfPresent(EQState.self, forKey: .state) ?? EQState()
    }
}

struct ProfileDocument: Codable, Equatable {
    var version = SnapshotStore.currentVersion
    var snapshots: [EQSnapshot] = []
    /// A/B/C/D contents; nil = never used. The active slot's entry may lag the live EQ until the next switch.
    var slots: [EQState?] = []
    var active = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        snapshots = try c.decodeIfPresent([EQSnapshot].self, forKey: .snapshots) ?? []
        slots = try c.decodeIfPresent([EQState?].self, forKey: .slots) ?? []
        active = try c.decodeIfPresent(Int.self, forKey: .active) ?? 0
    }
}

final class SnapshotStore {
    static let currentVersion = 1
    enum StoreError: Error, Equatable { case locked, notFound, emptyName, newerVersion }

    static func fileURL(in dir: URL) -> URL { dir.appendingPathComponent("profiles.json") }
    static func lastGoodURL(in dir: URL) -> URL { dir.appendingPathComponent("profiles.lastgood.json") }
    static func tempURL(in dir: URL) -> URL { dir.appendingPathComponent("profiles.json.tmp") }

    private let directory: URL
    private(set) var document = ProfileDocument()
    /// Set when the store opened from a fallback, a legacy source, or could not be read.
    fileprivate(set) var loadNote: String?
    /// True when the file on disk was written by a newer build; nothing is ever written.
    fileprivate(set) var readOnly = false
    /// Test hook: runs after the new file is fully written and validated, before it replaces the current one.
    var beforeCommit: (() throws -> Void)?

    /// - legacy: pre-T07 defaults (`eqOtherSlot`, `eqShowingB`); read only when no document exists yet. Never written.
    init(directory: URL, legacy: UserDefaults?) {
        self.directory = directory
        let fm = FileManager.default
        let main = Self.fileURL(in: directory), good = Self.lastGoodURL(in: directory)
        let mainExists = fm.fileExists(atPath: main.path)
        // Version is probed first, for both files, before the full schema is decoded: a newer file whose layout this
        // build cannot decode must still be recognised as newer and left byte-for-byte alone.
        switch Self.read(main) {
        case .ok(let d): document = d
        case .newer(let v): Self.adoptNewer(v, self: self)
        case .failed:
            switch Self.read(good) {
            case .ok(let d):
                document = d
                loadNote = mainExists ? "Profiles were damaged; the last good copy was restored." : "Profiles were restored from the last good copy."
            case .newer(let v): Self.adoptNewer(v, self: self)
            case .failed:
                if mainExists { loadNote = "Profiles could not be read and no good copy exists; starting empty." }
                else if let legacy { document = Self.migrate(legacy) }
            }
        }
    }

    private static func adoptNewer(_ v: Int, self store: SnapshotStore) {
        store.readOnly = true
        store.loadNote = "Profiles were saved by a newer version of Orbit (format \(v)); they are shown empty and will not be changed."
    }

    private enum Read { case ok(ProfileDocument), newer(Int), failed }
    private struct VersionProbe: Decodable { let version: Int }
    private static func read(_ url: URL) -> Read {
        guard let data = try? Data(contentsOf: url) else { return .failed }
        guard let probe = try? JSONDecoder().decode(VersionProbe.self, from: data) else { return .failed }
        if probe.version > currentVersion { return .newer(probe.version) }
        guard let d = try? JSONDecoder().decode(ProfileDocument.self, from: data) else { return .failed }
        return .ok(d)
    }

    /// Pre-T07 A/B: `eqOtherSlot` is the inactive one of A/B, `eqShowingB` says which is live.
    private static func migrate(_ d: UserDefaults) -> ProfileDocument {
        var doc = ProfileDocument()
        let b = d.bool(forKey: "eqShowingB")
        doc.active = b ? 1 : 0
        if let data = d.data(forKey: "eqOtherSlot"), let other = try? JSONDecoder().decode(EQState.self, from: data) {
            doc.slots = [nil, nil, nil, nil]
            doc.slots[b ? 0 : 1] = other
        }
        return doc
    }

    // MARK: snapshots

    var snapshots: [EQSnapshot] { document.snapshots }

    @discardableResult
    func add(name: String, state: EQState) throws -> EQSnapshot {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StoreError.emptyName }
        let snap = EQSnapshot(name: clean, state: state)
        try mutate { $0.snapshots.append(snap) }
        return snap
    }

    func overwrite(_ id: UUID, state: EQState) throws {
        try mutate { doc in
            let i = try Self.index(id, doc)
            guard !doc.snapshots[i].locked else { throw StoreError.locked }
            doc.snapshots[i].state = state
        }
    }

    func rename(_ id: UUID, _ name: String) throws {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw StoreError.emptyName }
        try mutate { doc in
            let i = try Self.index(id, doc)
            guard !doc.snapshots[i].locked else { throw StoreError.locked }
            doc.snapshots[i].name = clean
        }
    }

    func setLocked(_ id: UUID, _ locked: Bool) throws {
        try mutate { doc in doc.snapshots[try Self.index(id, doc)].locked = locked }
    }

    /// An unlocked, independent copy inserted right after the original.
    @discardableResult
    func duplicate(_ id: UUID) throws -> EQSnapshot {
        var copy: EQSnapshot?
        try mutate { doc in
            let i = try Self.index(id, doc), src = doc.snapshots[i]
            let c = EQSnapshot(name: Self.copyName(src.name, doc.snapshots.map(\.name)), state: src.state)
            doc.snapshots.insert(c, at: i + 1); copy = c
        }
        return copy!
    }

    func delete(_ id: UUID) throws {
        try mutate { doc in
            let i = try Self.index(id, doc)
            guard !doc.snapshots[i].locked else { throw StoreError.locked }
            doc.snapshots.remove(at: i)
        }
    }

    func snapshot(_ id: UUID) -> EQSnapshot? { document.snapshots.first { $0.id == id } }

    func setSlots(_ slots: [EQState?], active: Int) throws { try mutate { $0.slots = slots; $0.active = active } }

    private static func index(_ id: UUID, _ doc: ProfileDocument) throws -> Int {
        guard let i = doc.snapshots.firstIndex(where: { $0.id == id }) else { throw StoreError.notFound }
        return i
    }

    private static func copyName(_ base: String, _ taken: [String]) -> String {
        var n = "\(base) copy", i = 2
        while taken.contains(n) { n = "\(base) copy \(i)"; i += 1 }
        return n
    }

    /// Applies `change` to a copy, saves it, and only then adopts it: a failed save changes nothing.
    private func mutate(_ change: (inout ProfileDocument) throws -> Void) throws {
        guard !readOnly else { throw StoreError.newerVersion }
        var next = document
        try change(&next)
        next.version = Self.currentVersion
        try save(next)
        document = next
    }

    // MARK: atomic save

    private func save(_ doc: ProfileDocument) throws {
        let fm = FileManager.default
        let main = Self.fileURL(in: directory), good = Self.lastGoodURL(in: directory), tmp = Self.tempURL(in: directory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(doc)
        do {
            try? fm.removeItem(at: tmp)
            guard fm.createFile(atPath: tmp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let h = try FileHandle(forWritingTo: tmp)
            do { try h.write(contentsOf: data); try h.synchronize(); try h.close() } catch { try? h.close(); throw error }
            // Never promote something we could not read back.
            guard case .ok(let back) = Self.read(tmp), back == doc else { throw CocoaError(.fileWriteUnknown) }
            try beforeCommit?()
            // The file being replaced becomes the last-good copy, but only if it is itself valid.
            // A backup written by a newer build is never replaced either.
            var backupIsNewer = false
            if case .newer = Self.read(good) { backupIsNewer = true }
            if case .ok = Self.read(main), !backupIsNewer { try Self.replace(good, withCopyOf: main, in: directory) }
            guard Darwin.rename(tmp.path, main.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    private static func replace(_ dest: URL, withCopyOf src: URL, in dir: URL) throws {
        let staging = dir.appendingPathComponent("profiles.lastgood.json.tmp")
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.copyItem(at: src, to: staging)
        guard Darwin.rename(staging.path, dest.path) == 0 else { try? FileManager.default.removeItem(at: staging); throw CocoaError(.fileWriteUnknown) }
    }
}
