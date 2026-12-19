import Testing
// EQ core checks. Run `ORBIT_TEST_ARGS="--profile <file>"` to parse an external profile instead.
import AppKit
import Foundation
import SwiftUI

struct EQCoreTests {
    @MainActor static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        if HarnessArguments.current.dropFirst().first == "--render" {
            try renderPanels()
            return
        }
        if HarnessArguments.current.count == 3 && HarnessArguments.current[1] == "--profile" {
            let profile = try String(contentsOfFile: HarnessArguments.current[2], encoding: .utf8)
            let state = try EQState.parse(profile)
            print("PASS: parsed external profile with \(state.left.expert.count) bands and \(state.left.preamp) dB preamp")
            return
        }
        let state = EQState()
        let decoded = try JSONDecoder().decode(EQState.self, from: JSONEncoder().encode(state))
        precondition(decoded == state, "Default state must round-trip")
        let eq = EQProcessor()
        eq.update(state, rate: 48_000)
        var left: [Float] = [-1, -0.5, 0, 0.1, 1]
        var right = Array(left.reversed())
        let dryL = left, dryR = right
        eq.process(&left, &right, left.count)
        precondition(left == dryL && right == dryR, "Flat EQ must pass through both channels exactly")
        print("PASS: default Codable round-trip and exact stereo passthrough")
        try importAndStereo()
        switchingAndRenderContinuity()
        try shelvesAndRateLimits()
        try untouchedChannelRetainsHistory()
        sustainedConcurrentUpdates()
        try headroomLevelMatchAndLegacy()
        undoAndCompare()
    }

    @MainActor static func renderPanels() throws {
        _ = NSApplication.shared
        var basic = EQState()
        basic.left.basic = [5, -2, 4]
        var graphic = EQState()
        graphic.left.mode = .tenBand
        graphic.left.tenBand = [2, 4, 6, 2, -3, -5, -2, 3, 5, 1]
        var split = try EQState.parse("""
        Preamp: -3 dB
        Filter 1: ON LSC Fc 105 Hz Gain 7 dB Q 0.707
        Filter 2: ON PK Fc 1100 Hz Gain -8 dB Q 1.1
        Filter 3: ON HSC Fc 5300 Hz Gain 6 dB Q 0.71
        """)
        split.setSeparated(true)
        try split.importAutoEQ("Filter 1: ON PK Fc 2750 Hz Gain 7 dB Q 2", channel: .right)
        var empty = EQState()
        empty.left.mode = .expert
        var bypass = split
        bypass.enabled = false
        var advanced = EQState(); advanced.left.mode = .expert
        advanced.left.expert = [EQBand(kind: .highPass, frequency: 28, q: 0.7, slope: 24, routing: .side), EQBand(kind: .peak, frequency: 2_900, gain: 4, q: 2, routing: .mid),
                                EQBand(kind: .notch, frequency: 6_200, q: 6), EQBand(kind: .tilt, frequency: 1_000, gain: -2), EQBand(kind: .lowPass, frequency: 18_000, q: 0.7, slope: 12)]
        for (name, state) in [("basic", basic), ("graphic", graphic), ("expert", split), ("empty", empty), ("bypass", bypass), ("advanced", advanced)] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-render-\(UUID().uuidString)")   // isolated: synthetic store, no user data
            defer { try? FileManager.default.removeItem(at: dir) }
            let session = EQSession(defaults: nil, store: SnapshotStore(directory: dir, legacy: nil))
            let kept = try session.saveSnapshot(state, name: "Reference"); try session.setLocked(kept.id, true)
            let root = ScrollView { EqualizerView(state: .constant(state), session: session) }
            let size = CGSize(width: 800, height: 420)
            let bounds = CGRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            let hosted = NSHostingView(rootView: root)
            window.contentView = hosted
            hosted.frame = bounds
            hosted.layoutSubtreeIfNeeded()
            guard let bitmap = hosted.bitmapImageRepForCachingDisplay(in: bounds) else { preconditionFailure("No bitmap for \(name)") }
            hosted.cacheDisplay(in: bounds, to: bitmap)
            precondition(bitmap.pixelsWide >= 800 && bitmap.pixelsHigh >= 420)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { preconditionFailure("No PNG for \(name)") }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-eq-\(name).png")
            try png.write(to: url)
            print("RENDER: \(name) \(bitmap.pixelsWide)×\(bitmap.pixelsHigh) \(url.path)")
        }
    }

    static let rate = 48_000.0

    static func tone(_ frequency: Double, count: Int) -> [Float] {
        (0..<count).map { Float(0.1 * sin(2 * .pi * frequency * Double($0) / rate)) }
    }

    static func level(_ signal: [Float]) -> Double {
        let tail = signal.suffix(4_800)
        return sqrt(tail.reduce(0) { $0 + Double($1) * Double($1) } / Double(tail.count))
    }

    static func close(_ actual: Double, _ expected: Double, tolerance: Double = 0.06) {
        precondition(abs(actual - expected) < tolerance, "Expected \(expected), got \(actual)")
    }

    static func importAndStereo() throws {
        let profile = """
        # AutoEq test profile
        Preamp: -3 dB
        Filter 1: ON PK Fc 1000 Hz Gain +9 dB Q 1.41
        Filter 2: OFF HSC Fc 8000 Hz Gain -8 dB Q 0.71
        """
        let linked = try EQState.parse("\u{FEFF}" + profile.replacingOccurrences(of: "\n", with: "\r\n"))
        precondition(linked.enabled && !linked.separated && linked.left.mode == .expert)
        precondition(linked.left.preamp == -3 && linked.left.expert.count == 2)
        var state = EQState()
        state.autoHeadroom = false
        state.setSeparated(true)
        try state.importAutoEQ(profile, channel: .left)
        precondition(state.left.expert.count == 2 && state.left.expert[1].enabled == false)
        for invalid in ["GraphicEQ: 20 -3; 50 0", "Filter 1: ON PK Fc nan Hz Gain 3 dB Q 1", "", "Preamp: 1 dB\nPreamp: 2 dB"] {
            let before = state
            do {
                try state.importAutoEQ(invalid, channel: .left)
                preconditionFailure("Accepted invalid profile: \(invalid)")
            } catch { precondition(state == before, "Failed import mutated settings") }
        }
        let eq = EQProcessor()
        eq.update(state, rate: rate)
        let dry = tone(1_000, count: 9_600)
        var left = dry, right = dry
        eq.process(&left, &right, left.count)
        close(20 * log10(level(left) / level(dry)), 6)
        precondition(right == dry, "L-only EQ changed R")
        try state.importAutoEQ("Filter 1: ON LSC Fc 1000 Hz Gain 8 dB Q 0.707\nFilter 2: ON HSC Fc 8000 Hz Gain -4 dB Q 0.707", channel: .right)
        precondition(state.left.expert[0].kind == .peak)
        let shelves = EQProcessor()
        shelves.update(state, rate: rate)
        let bass = tone(50, count: 9_600)
        left = bass
        right = bass
        shelves.process(&left, &right, left.count)
        close(20 * log10(level(right) / level(bass)), 8)
        print("PASS: AutoEQ parsing, atomic rejection, preamp, shelves, and channel isolation")
    }

    static func switchingAndRenderContinuity() {
        var state = EQState()
        state.autoHeadroom = false
        state.left.mode = .tenBand
        state.left.tenBand[5] = 9
        let dry = tone(1_000, count: 9_600)
        let eq = EQProcessor()
        eq.update(state, rate: rate)
        var left = dry, right = dry
        for i in stride(from: 0, to: left.count, by: 64) {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    eq.process(l.baseAddress! + i, r.baseAddress! + i, 64)
                }
            }
        }
        close(20 * log10(level(left) / level(dry)), 9)
        precondition(left == right, "Linked channels must match across callback boundaries")
        state.enabled = false
        eq.update(state, rate: rate)
        left = dry
        right = dry
        eq.process(&left, &right, left.count)
        precondition(left.suffix(4_800) == dry.suffix(4_800) && left == right, "Bypass did not settle to exact dry")
        precondition(left.prefix(96) != dry.prefix(96), "Bypass switched without a transition")
        print("PASS: 10-band center gain, chunk continuity, and ramped bypass")
    }

    static func shelvesAndRateLimits() throws {
        let eq = EQProcessor()
        let state = try EQState.parse("Filter 1: ON HSC Fc 4000 Hz Gain -8 dB Q 0.707")
        let highs = tone(17_000, count: 9_600)
        var left = highs, right = highs
        eq.update(state, rate: rate)
        eq.process(&left, &right, left.count)
        close(20 * log10(level(left) / level(highs)), -8)
        precondition(left == right)
        eq.update(state, rate: .nan)
        left = highs; right = highs
        eq.process(&left, &right, left.count)
        precondition(left.suffix(4_800) == highs.suffix(4_800))
        let lowRate = EQProcessor()
        lowRate.update(state, rate: 6_000)
        left = highs; right = highs
        lowRate.process(&left, &right, 0)
        lowRate.process(&left, &right, left.count)
        precondition(left == highs && right == highs, "Above-Nyquist bands must be ignored")
        print("PASS: high shelf, invalid sample rate, and Nyquist guard")
    }

    static func untouchedChannelRetainsHistory() throws {
        var state = try EQState.parse("Filter 1: ON PK Fc 25 Hz Gain 14 dB Q 12")
        state.setSeparated(true)
        let edited = EQProcessor(), control = EQProcessor()
        edited.update(state, rate: rate)
        control.update(state, rate: rate)
        let dry = tone(25, count: 9_600)
        var a = dry, b = dry, c = dry, d = dry
        edited.process(&a, &b, a.count)
        control.process(&c, &d, c.count)
        try state.importAutoEQ("Preamp: -8 dB", channel: .right)
        edited.update(state, rate: rate)
        a = dry; b = dry; c = dry; d = dry
        edited.process(&a, &b, a.count)
        control.process(&c, &d, c.count)
        precondition(a == c && b != d, "Editing R affected L's filter history")
        print("PASS: editing R preserves L filter history bit for bit")
    }

    static func sustainedConcurrentUpdates() {
        let eq = EQProcessor()
        let renderDone = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: renderDone) {
            var left = [Float](repeating: 0.001, count: 32)
            var right = left
            for _ in 0..<18_000 {
                for i in left.indices { left[i] = 0.001; right[i] = -0.001 }
                eq.process(&left, &right, left.count)
                precondition(left.allSatisfy { $0.isFinite && abs($0) < 1 })
                precondition(right.allSatisfy { $0.isFinite && abs($0) < 1 })
            }
        }
        var state = EQState()
        for i in 0..<12_000 {
            state.enabled = i % 4 != 0
            state.left.basic[0] = Double(i % 24) - 12
            eq.update(state, rate: i % 2 == 0 ? rate : 44_100)
        }
        renderDone.wait()
        eq.update(EQState(), rate: rate)
        var left = tone(1_000, count: 9_600), right = left
        let dry = left
        eq.process(&left, &right, left.count)
        precondition(left.suffix(4_800) == dry.suffix(4_800) && right.suffix(4_800) == dry.suffix(4_800), "Latest state did not settle to dry in both channels")
        print("PASS: concurrent publication/render stress and latest update delivery")
    }
    static func headroomLevelMatchAndLegacy() throws {
        // Auto headroom: +9 dB bell with a −3 dB preamp peaks at +6 dB, so the processor adds −6 dB.
        var state = try EQState.parse("Preamp: -3 dB\nFilter 1: ON PK Fc 1000 Hz Gain 9 dB Q 1.41")
        precondition(state.autoHeadroom && state.left.design == .autoEq)
        let a = state.analysis(rate: rate)
        close(a.peak, 6, tolerance: 0.05); close(a.offset, -6, tolerance: 0.05)
        let eq = EQProcessor(); eq.update(state, rate: rate)
        let dry = tone(1_000, count: 9_600)
        var l = dry, r = dry
        eq.process(&l, &r, l.count)
        close(20 * log10(level(l) / level(dry)), 0, tolerance: 0.06)
        // Cuts only: nothing to protect, no offset.
        state = try EQState.parse("Filter 1: ON PK Fc 1000 Hz Gain -9 dB Q 1.41")
        close(state.analysis(rate: rate).offset, 0, tolerance: 0.01)
        // Level match: pink-weighted average gain is removed (a broad +6 dB shelf ≈ +3 dB average over 20 Hz–20 kHz).
        state = try EQState.parse("Filter 1: ON LSC Fc 632 Hz Gain 6 dB Q 0.707")
        state.levelMatch = true
        let m = state.analysis(rate: rate)
        precondition(m.average > 2 && m.average < 4.5 && abs(m.offset + m.average) < 1e-9, "level match \(m)")
        // Bypass is always unity.
        state.enabled = false
        precondition(state.analysis(rate: rate) == EQAnalysis())
        // Legacy JSON (before design/autoHeadroom/levelMatch/slope existed) still decodes; old sound stays bilinear.
        let legacy = #"{"enabled":true,"separated":false,"left":{"mode":"Expert","preamp":-2,"basic":[0,0,0],"tenBand":[0,0,0,0,0,0,0,0,0,0],"expert":[{"id":"4A1D7C4E-8E4A-4C34-9D8D-0E2D7A1B2C3D","kind":"PK","frequency":1000,"gain":3,"q":1,"enabled":true}]}}"#
        let old = try JSONDecoder().decode(EQState.self, from: Data(legacy.utf8))
        precondition(old.left.design == .classic && old.autoHeadroom && !old.levelMatch && old.left.expert[0].slope == 12 && old.left.preamp == -2)
        // APO export round-trips through the importer.
        var full = EQState(); full.left.mode = .expert
        full.left.expert = [EQBand(kind: .peak, frequency: 120, gain: -4, q: 2), EQBand(kind: .highPass, frequency: 30, q: 0.6),
                            EQBand(kind: .notch, frequency: 3_000, q: 8), EQBand(kind: .lowShelf, frequency: 90, gain: 5, q: 0.7, enabled: false)]
        let back = try EQState.parse(full.left.apoText())
        precondition(back.left.expert.map(\.kind) == full.left.expert.map(\.kind) && back.left.expert.map(\.frequency) == full.left.expert.map(\.frequency)
                     && back.left.expert.map(\.q) == full.left.expert.map(\.q) && back.left.expert[3].enabled == false)
        print("PASS: auto headroom, level match, bypass, legacy decode and Equalizer APO export round-trip")
    }

    static func undoAndCompare() {
        let session = EQSession(defaults: nil)
        var state = EQState()
        let t0 = Date()
        // A drag: 20 edits 30 ms apart form one undo step.
        for i in 0..<20 {
            let before = state
            state.left.basic[0] = Double(i)
            session.record(before, now: t0.addingTimeInterval(Double(i) * 0.03))
        }
        // A separate edit 2 s later is its own step.
        let beforeMid = state
        state.left.basic[1] = -4
        session.record(beforeMid, now: t0.addingTimeInterval(2))
        session.undo(&state)
        precondition(state.left.basic[1] == 0 && state.left.basic[0] == 19, "first undo")
        session.undo(&state)
        precondition(state == EQState() && !session.canUndo, "drag must undo as one step")
        session.redo(&state); session.redo(&state)
        precondition(state.left.basic == [19, -4, 0] && !session.canRedo)
        // A/B: swap, edit B, swap back; A is untouched.
        let a = state
        session.toggleSlot(&state)
        precondition(state == EQState() && session.showingB)
        state.left.basic[2] = 6
        session.toggleSlot(&state)
        precondition(state == a && !session.showingB)
        session.toggleSlot(&state)
        precondition(state.left.basic[2] == 6)
        print("PASS: undo coalesces drags, redo restores, A/B slots keep independent settings")
    }
}

extension EQCoreTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("EQ core")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { try await EQCoreTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "EQCoreTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "EQCoreTests-stderr.txt")
        }
    }
}
