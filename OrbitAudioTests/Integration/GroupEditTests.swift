import Testing
import Foundation

enum GroupEditTests {
    private static var passed = 0
    private static var failed = 0

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [line \(line)]: \(message)\n", stderr)
        }
    }

    private static func makeBand(
        _ hz: Double,
        kind: EQFilterKind = .peak,
        gain: Double = 3,
        routing: EQRouting = .stereo,
        enabled: Bool = true,
        dynamic: Bool = false,
        group: Int? = nil,
        slope: Int = 12
    ) -> EQBand {
        var band = EQBand(kind: kind, frequency: hz, gain: gain, q: 1.2, enabled: enabled, slope: slope, routing: routing)
        band.dynamics.enabled = dynamic
        band.group = group
        return band
    }

    private static func makeState(_ bands: [EQBand]) -> EQState {
        var state = EQState()
        state.enabled = true
        state.left.mode = .expert
        state.left.expert = bands
        return state
    }

    static func main() {
        testCreateExpandMergeAndPreserveOrderIDs()
        testDissolveWholeTouchedGroups()
        testSelectionValidationAndPartialSplits()
        testDynamicGroupsAndRoutingConflicts()
        testInvalidStatesModesAndBypass()

        if failed == 0 {
            print("GroupEditTests: \(passed) checks passed")
            exit(0)
        } else {
            fputs("GroupEditTests: \(failed) failed, \(passed) passed\n", stderr)
            exit(1)
        }
    }

    private static func testCreateExpandMergeAndPreserveOrderIDs() {
        let b0 = makeBand(100, routing: .left)
        let b1 = makeBand(300, routing: .right)
        let b2 = makeBand(1_000, routing: .mid)
        let b3 = makeBand(3_000, routing: .side)
        let b4 = makeBand(8_000, routing: .stereo)
        let expectedIDs = [b0.id, b1.id, b2.id, b3.id, b4.id]

        var state = makeState([b0, b1, b2, b3, b4])
        var savedRight = EQChannelSettings()
        savedRight.mode = .tenBand
        savedRight.tenBand[0] = 4
        state.right = savedRight

        // Group first two contiguous bands.
        let r1 = state.setParallelGroup(ids: [b0.id, b1.id], grouped: true)
        expect(r1 == nil, "grouping two adjacent bands should succeed, got: \(r1 ?? "")")
        expect(state.routingRejection == nil, "grouped state must pass routingRejection")
        expect(state.orderedRouting, "grouping enables orderedRouting")
        expect(state.left.expert.map(\.id) == expectedIDs, "order and IDs must be preserved")
        expect(state.right == savedRight, "linked edit must not alter saved right channel")
        let g1 = state.left.expert[0].group
        expect(g1.map { $0 > 0 } == true, "group id must be positive")
        expect(state.left.expert.map(\.group) == [g1, g1, nil, nil, nil], "only selected bands grouped")

        // Group a second disjoint pair.
        let r2 = state.setParallelGroup(ids: [b3.id, b4.id], grouped: true)
        expect(r2 == nil, "second disjoint group should succeed, got: \(r2 ?? "")")
        let g2 = state.left.expert[3].group
        expect(g2.map { $0 > 0 } == true && g2 != g1, "second group gets distinct positive id")
        expect(state.left.expert.map(\.group) == [g1, g1, nil, g2, g2], "both groups distinct")
        expect(state.left.expert.map(\.id) == expectedIDs, "order and IDs preserved after second group")

        // Idempotent re-group of an existing whole group.
        let beforeIdempotent = state
        let rIdem = state.setParallelGroup(ids: [b0.id, b1.id], grouped: true)
        expect(rIdem == nil, "re-grouping same whole group should succeed")
        expect(state == beforeIdempotent, "re-grouping same whole group should be idempotent")

        // Expand existing group to include adjacent serial band.
        let rExpand = state.setParallelGroup(ids: [b0.id, b1.id, b2.id], grouped: true)
        expect(rExpand == nil, "expanding whole group with adjacent band should succeed, got: \(rExpand ?? "")")
        expect(state.left.expert.map(\.group) == [g1, g1, g1, g2, g2], "expanded group keeps id \(String(describing: g1))")

        // Merge two adjacent whole groups into one.
        let rMerge = state.setParallelGroup(ids: Set(expectedIDs), grouped: true)
        expect(rMerge == nil, "merging adjacent whole groups should succeed, got: \(rMerge ?? "")")
        let mergedID = state.left.expert[0].group
        expect(mergedID != nil && mergedID == [g1, g2].compactMap { $0 }.min(), "merged group keeps lowest positive existing id")
        expect(state.left.expert.map(\.group) == Array(repeating: mergedID, count: 5), "all bands share merged id")
        expect(state.left.expert.map(\.id) == expectedIDs, "order and IDs preserved after merge")
        expect(state.routingRejection == nil, "merged state passes routingRejection")
    }

    private static func testDissolveWholeTouchedGroups() {
        let b0 = makeBand(80, group: 1)
        let b1 = makeBand(160, group: 1)
        let b2 = makeBand(320, group: 1)
        let b3 = makeBand(640, group: nil)
        let b4 = makeBand(1_280, group: 2)
        let b5 = makeBand(2_560, group: 2)
        let b6 = makeBand(5_120, group: 3)
        let b7 = makeBand(10_240, group: 3)
        let expectedIDs = [b0, b1, b2, b3, b4, b5, b6, b7].map(\.id)

        var state = makeState([b0, b1, b2, b3, b4, b5, b6, b7])

        // Touching a single band in a 3-band group dissolves the whole group.
        let r1 = state.setParallelGroup(ids: [b1.id], grouped: false)
        expect(r1 == nil, "dissolving whole group from one member should succeed, got: \(r1 ?? "")")
        expect(state.left.expert.map(\.group) == [nil, nil, nil, nil, 2, 2, 3, 3], "entire group 1 dissolved, others intact")
        expect(state.left.expert.map(\.id) == expectedIDs, "order and IDs preserved on dissolve")

        // Dissolving an already serial band is a valid no-op.
        let beforeNoop = state
        let rNoop = state.setParallelGroup(ids: [b3.id], grouped: false)
        expect(rNoop == nil, "dissolving already-serial band should succeed as no-op")
        expect(state == beforeNoop, "dissolving serial band leaves state unchanged")

        // Non-contiguous selection touching two groups dissolves both whole groups.
        let rMulti = state.setParallelGroup(ids: [b4.id, b7.id], grouped: false)
        expect(rMulti == nil, "dissolving multiple touched groups should succeed, got: \(rMulti ?? "")")
        expect(state.left.expert.map(\.group) == [Int?](repeating: nil, count: 8), "all touched groups dissolved")
        expect(state.left.expert.map(\.id) == expectedIDs, "order and IDs preserved after multi-dissolve")

        // Re-grouping after dissolve assigns fresh positive ID without collision.
        let rRegroup1 = state.setParallelGroup(ids: [b4.id, b5.id], grouped: true)
        expect(rRegroup1 == nil, "regrouping after dissolve succeeds")
        let rRegroup2 = state.setParallelGroup(ids: [b0.id, b1.id], grouped: true)
        expect(rRegroup2 == nil, "second regroup after dissolve succeeds")
        expect(state.left.expert[0].group != state.left.expert[4].group, "regrouped bands have distinct group IDs")
        expect(state.routingRejection == nil, "regrouped state passes routingRejection")
    }

    private static func testSelectionValidationAndPartialSplits() {
        let b0 = makeBand(100)
        let b1 = makeBand(300, enabled: false)
        let b2 = makeBand(1_000)
        let b3 = makeBand(3_000)

        var state = makeState([b0, b1, b2, b3])

        // Empty selection rejected for both grouped and ungrouped.
        let beforeEmpty = state
        expect(state.setParallelGroup(ids: [], grouped: true) != nil, "empty selection rejected for grouping")
        expect(state == beforeEmpty, "atomic on empty group selection")
        expect(state.setParallelGroup(ids: [], grouped: false) != nil, "empty selection rejected for ungrouping")
        expect(state == beforeEmpty, "atomic on empty ungroup selection")

        // Single band rejected for grouping.
        expect(state.setParallelGroup(ids: [b0.id], grouped: true) != nil, "single band rejected for grouping")
        expect(state == beforeEmpty, "atomic on single-band grouping")

        // Unknown UUID rejected for both grouping and ungrouping.
        let unknown = UUID()
        expect(state.setParallelGroup(ids: [b0.id, unknown], grouped: true) != nil, "unknown id rejected for grouping")
        expect(state == beforeEmpty, "atomic on unknown id grouping")
        expect(state.setParallelGroup(ids: [unknown], grouped: false) != nil, "unknown id rejected for ungrouping")
        expect(state == beforeEmpty, "atomic on unknown id ungrouping")

        // Non-contiguous selection (including across disabled band b1) rejected.
        expect(state.setParallelGroup(ids: [b0.id, b2.id], grouped: true) != nil, "non-contiguous selection across disabled band rejected")
        expect(state == beforeEmpty, "atomic on non-contiguous selection")

        // Partial split cases on existing groups.
        let g0 = makeBand(100, group: 1)
        let g1 = makeBand(200, group: 1)
        let g2 = makeBand(400, group: 1)
        let g3 = makeBand(800, group: 1)
        let s0 = makeBand(1_600, group: nil)
        let h0 = makeBand(3_200, group: 2)
        let h1 = makeBand(6_400, group: 2)

        var splitState = makeState([g0, g1, g2, g3, s0, h0, h1])
        let beforeSplit = splitState

        // Prefix subset of G1.
        expect(splitState.setParallelGroup(ids: [g0.id, g1.id], grouped: true) != nil, "prefix partial split rejected")
        expect(splitState == beforeSplit, "atomic on prefix partial split")

        // Middle subset of G1.
        expect(splitState.setParallelGroup(ids: [g1.id, g2.id], grouped: true) != nil, "middle partial split rejected")
        expect(splitState == beforeSplit, "atomic on middle partial split")

        // Tail of G1 + adjacent serial band.
        expect(splitState.setParallelGroup(ids: [g3.id, s0.id], grouped: true) != nil, "boundary partial split into serial rejected")
        expect(splitState == beforeSplit, "atomic on boundary partial split")

        // Whole G1 + serial + partial G2.
        expect(splitState.setParallelGroup(ids: [g0.id, g1.id, g2.id, g3.id, s0.id, h0.id], grouped: true) != nil, "partial split of second group rejected")
        expect(splitState == beforeSplit, "atomic on second group partial split")

        // Adjacent two groups without serial in between: boundary split across G1 and G2.
        let a0 = makeBand(100, group: 1)
        let a1 = makeBand(200, group: 1)
        let a2 = makeBand(400, group: 2)
        let a3 = makeBand(800, group: 2)
        var pairState = makeState([a0, a1, a2, a3])
        let beforePair = pairState
        expect(pairState.setParallelGroup(ids: [a1.id, a2.id], grouped: true) != nil, "cross-boundary partial split rejected")
        expect(pairState == beforePair, "atomic on cross-boundary partial split")
    }

    private static func testDynamicGroupsAndRoutingConflicts() {
        // Active dynamic band inside grouped selection rejected atomically.
        let d0 = makeBand(200)
        let d1 = makeBand(800, dynamic: true)
        var state1 = makeState([d0, d1])
        let before1 = state1
        expect(state1.setParallelGroup(ids: [d0.id, d1.id], grouped: true) != nil, "active dynamic band cannot be grouped")
        expect(state1 == before1, "atomic on active dynamic group")

        // Disabled dynamic band inside grouped selection rejected atomically.
        let offDyn0 = makeBand(200)
        let offDyn1 = makeBand(800, enabled: false, dynamic: true)
        var state2 = makeState([offDyn0, offDyn1])
        let before2 = state2
        expect(state2.setParallelGroup(ids: [offDyn0.id, offDyn1.id], grouped: true) != nil, "disabled dynamic band cannot be grouped")
        expect(state2 == before2, "atomic on disabled dynamic group")

        // Routed dynamic band elsewhere in chain conflicts with orderedRouting via routingRejection.
        let s0 = makeBand(120)
        let s1 = makeBand(400)
        let midDyn = makeBand(2_000, routing: .mid, dynamic: true)
        var state3 = makeState([s0, s1, midDyn])
        expect(state3.routingRejection == nil, "legacy M/S with mid dynamic band is valid before grouping")
        let before3 = state3
        let r3 = state3.setParallelGroup(ids: [s0.id, s1.id], grouped: true)
        expect(r3 != nil, "grouping alongside routed dynamic band must be rejected via routingRejection")
        expect(state3 == before3, "atomic on routed dynamic band conflict")

        // Same conflict must still be rejected even when EQ is bypassed.
        var state3Bypass = before3
        state3Bypass.enabled = false
        let before3Bypass = state3Bypass
        expect(state3Bypass.setParallelGroup(ids: [s0.id, s1.id], grouped: true) != nil, "bypassed EQ still validates routingRejection")
        expect(state3Bypass == before3Bypass, "atomic when bypassed EQ fails routingRejection")

        // Ungrouped stereo dynamic band elsewhere IS allowed alongside a static parallel group.
        let stereoDyn = makeBand(4_000, routing: .stereo, dynamic: true)
        var state4 = makeState([s0, s1, stereoDyn])
        let r4 = state4.setParallelGroup(ids: [s0.id, s1.id], grouped: true)
        expect(r4 == nil, "stereo ungrouped dynamic band allowed alongside static group, got: \(r4 ?? "")")
        expect(state4.routingRejection == nil, "static group + stereo dynamic passes routingRejection")
        expect(state4.left.expert[2].group == nil, "stereo dynamic band remains ungrouped")
    }

    private static func testInvalidStatesModesAndBypass() {
        // Separated channels rejected for both grouping and dissolving.
        let b0 = makeBand(200)
        let b1 = makeBand(600)
        var sepState = makeState([b0, b1])
        sepState.setSeparated(true)
        let beforeSep = sepState
        expect(sepState.setParallelGroup(ids: [b0.id, b1.id], grouped: true) != nil, "separated mode rejected for grouping")
        expect(sepState == beforeSep, "atomic on separated grouping")

        var sepGrouped = makeState([makeBand(200, group: 1), makeBand(600, group: 1)])
        sepGrouped.setSeparated(true)
        let beforeSepGrouped = sepGrouped
        expect(sepGrouped.setParallelGroup(ids: [sepGrouped.left.expert[0].id], grouped: false) != nil, "separated mode rejected for dissolving")
        expect(sepGrouped == beforeSepGrouped, "atomic on separated dissolving")

        // Non-expert modes rejected for both grouping and dissolving.
        for mode in [EQMode.basic, EQMode.tenBand] {
            var modeState = makeState([b0, b1])
            modeState.left.mode = mode
            let beforeMode = modeState
            expect(modeState.setParallelGroup(ids: [b0.id, b1.id], grouped: true) != nil, "\(mode.rawValue) mode rejected for grouping")
            expect(modeState == beforeMode, "atomic on \(mode.rawValue) grouping")
            expect(modeState.setParallelGroup(ids: [b0.id], grouped: false) != nil, "\(mode.rawValue) mode rejected for dissolving")
            expect(modeState == beforeMode, "atomic on \(mode.rawValue) dissolving")
        }

        // Valid grouping works when EQ is bypassed and preserves enabled == false.
        var bypassState = makeState([b0, b1])
        bypassState.enabled = false
        let rBypass = bypassState.setParallelGroup(ids: [b0.id, b1.id], grouped: true)
        expect(rBypass == nil, "valid grouping allowed while bypassed, got: \(rBypass ?? "")")
        expect(!bypassState.enabled, "bypass state preserved")
        expect(bypassState.left.expert[0].group != nil && bypassState.left.expert[0].group == bypassState.left.expert[1].group, "bands grouped while bypassed")

        // Pre-existing non-contiguous group elsewhere rejected via routingRejection.
        let n0 = makeBand(100, group: 9)
        let n1 = makeBand(200, group: nil)
        let n2 = makeBand(400, group: 9)
        let n3 = makeBand(800, group: nil)
        let n4 = makeBand(1_600, group: nil)
        var nonContig = makeState([n0, n1, n2, n3, n4])
        let beforeNonContig = nonContig
        expect(nonContig.setParallelGroup(ids: [n3.id, n4.id], grouped: true) != nil, "pre-existing non-contiguous group rejected")
        expect(nonContig == beforeNonContig, "atomic on pre-existing non-contiguous group")

        // Duplicate band UUIDs rejected atomically.
        let dupID = UUID()
        let dup0 = EQBand(id: dupID, frequency: 200, gain: 2)
        let dup1 = EQBand(id: dupID, frequency: 800, gain: -2)
        var dupState = makeState([dup0, dup1])
        let beforeDup = dupState
        expect(dupState.setParallelGroup(ids: [dupID], grouped: false) != nil, "duplicate band IDs rejected")
        expect(dupState == beforeDup, "atomic on duplicate band IDs")

        // Routing chain exceeding EQRoutePlan.maxOps rejected atomically via routingRejection.
        let heavyBands = (0..<210).map { i in
            makeBand(100 + Double(i) * 50, kind: .lowPass, gain: 0, slope: 96)
        }
        var heavyState = makeState(heavyBands)
        expect(heavyState.routingRejection == nil, "heavy chain valid before orderedRouting")
        let beforeHeavy = heavyState
        let rHeavy = heavyState.setParallelGroup(ids: [heavyBands[0].id, heavyBands[1].id], grouped: true)
        expect(rHeavy != nil, "chain exceeding EQRoutePlan.maxOps rejected via routingRejection")
        expect(heavyState == beforeHeavy, "atomic on oversized chain rejection")
    }
}

extension GroupEditTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Group edit")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { GroupEditTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "GroupEditTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "GroupEditTests-stderr.txt")
        }
    }
}
