import Testing
import Foundation

enum PhaseMetricsTests {
    private static func fail(_ message: String) -> Never {
        print("FAIL: \(message)")
        exit(1)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fail(message)
        }
    }

    private static func expectApprox(
        _ actual: Double,
        _ expected: Double,
        _ message: String,
        tolerance: Double = 1e-12
    ) {
        expect(
            actual.isFinite && abs(actual - expected) <= tolerance,
            "\(message): expected \(expected), got \(actual)"
        )
    }

    static func main() {
        // 1. Symmetric impulse [1, -2, 1], latencyFrames 1 at 48000 Hz
        do {
            guard let result = PhaseMetrics.measure(
                impulse: [1, -2, 1],
                rate: 48_000,
                latencyFrames: 1
            ) else {
                fail("symmetric impulse returned nil")
            }
            let expectedDB = 10.0 * log10(1.0 / 6.0)
            let expectedLatencyMS = 1000.0 / 48_000.0
            expect(result.peakIndex == 1, "symmetric peakIndex expected 1, got \(result.peakIndex)")
            expectApprox(result.latencyMS, expectedLatencyMS, "symmetric latencyMS")
            expectApprox(result.preEnergyDB, expectedDB, "symmetric preEnergyDB")
            expectApprox(result.postEnergyDB, expectedDB, "symmetric postEnergyDB")
        }

        // 2. Delayed unit impulse (matched latency, distinct latency, and -180 dB floor)
        do {
            guard let matched = PhaseMetrics.measure(
                impulse: [0, 0, 0, 1, 0],
                rate: 48_000,
                latencyFrames: 3
            ) else {
                fail("delayed unit impulse (matched latency) returned nil")
            }
            expect(matched.peakIndex == 3, "delayed peakIndex expected 3, got \(matched.peakIndex)")
            expectApprox(matched.latencyMS, 3000.0 / 48_000.0, "delayed matched latencyMS")
            expectApprox(matched.preEnergyDB, -180.0, "delayed matched preEnergyDB")
            expectApprox(matched.postEnergyDB, -180.0, "delayed matched postEnergyDB")

            guard let suppliedLatency = PhaseMetrics.measure(
                impulse: [0, 0, 0, 1, 0],
                rate: 48_000,
                latencyFrames: 1
            ) else {
                fail("delayed unit impulse (distinct latency) returned nil")
            }
            expect(suppliedLatency.peakIndex == 3, "delayed distinct peakIndex expected 3, got \(suppliedLatency.peakIndex)")
            expectApprox(suppliedLatency.latencyMS, 1000.0 / 48_000.0, "latency must use supplied latencyFrames, not peakIndex")
            expectApprox(suppliedLatency.preEnergyDB, -180.0, "delayed distinct preEnergyDB")
            expectApprox(suppliedLatency.postEnergyDB, -180.0, "delayed distinct postEnergyDB")

            guard let floored = PhaseMetrics.measure(
                impulse: [1e-10, 1.0, 1e-10],
                rate: 48_000,
                latencyFrames: 0
            ) else {
                fail("flooring impulse returned nil")
            }
            expect(floored.peakIndex == 1, "flooring peakIndex expected 1, got \(floored.peakIndex)")
            expectApprox(floored.latencyMS, 0.0, "flooring latencyMS")
            expectApprox(floored.preEnergyDB, -180.0, "flooring preEnergyDB")
            expectApprox(floored.postEnergyDB, -180.0, "flooring postEnergyDB")
        }

        // 3. Tied peaks (earliest max absolute sample wins)
        do {
            guard let positiveTie = PhaseMetrics.measure(
                impulse: [0, 1, 1, 0],
                rate: 48_000,
                latencyFrames: 1
            ) else {
                fail("positive tie returned nil")
            }
            expect(positiveTie.peakIndex == 1, "positive tie peakIndex expected 1, got \(positiveTie.peakIndex)")
            expectApprox(positiveTie.latencyMS, 1000.0 / 48_000.0, "positive tie latencyMS")
            expectApprox(positiveTie.preEnergyDB, -180.0, "positive tie preEnergyDB")
            expectApprox(positiveTie.postEnergyDB, 10.0 * log10(0.5), "positive tie postEnergyDB")

            guard let signTie = PhaseMetrics.measure(
                impulse: [0.25, -2.0, 0.5, 2.0],
                rate: 48_000,
                latencyFrames: 0
            ) else {
                fail("opposite-sign tie returned nil")
            }
            let total = 0.25 * 0.25 + 4.0 + 0.5 * 0.5 + 4.0
            expect(signTie.peakIndex == 1, "sign tie peakIndex expected 1, got \(signTie.peakIndex)")
            expectApprox(signTie.latencyMS, 0.0, "sign tie latencyMS")
            expectApprox(signTie.preEnergyDB, 10.0 * log10((0.25 * 0.25) / total), "sign tie preEnergyDB")
            expectApprox(signTie.postEnergyDB, 10.0 * log10((0.5 * 0.5 + 4.0) / total), "sign tie postEnergyDB")
        }

        // 4. Invalid inputs
        do {
            expect(PhaseMetrics.measure(impulse: [], rate: 48_000, latencyFrames: 0) == nil, "empty impulse")
            expect(PhaseMetrics.measure(impulse: [0, 0, -0.0], rate: 48_000, latencyFrames: 0) == nil, "silent impulse")
            expect(PhaseMetrics.measure(impulse: [1, .nan, 1], rate: 48_000, latencyFrames: 0) == nil, "nan sample")
            expect(PhaseMetrics.measure(impulse: [.infinity, 1], rate: 48_000, latencyFrames: 0) == nil, "+inf sample")
            expect(PhaseMetrics.measure(impulse: [1, -.infinity], rate: 48_000, latencyFrames: 0) == nil, "-inf sample after peak")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: 0, latencyFrames: 1) == nil, "zero rate")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: -48_000, latencyFrames: 1) == nil, "negative rate")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: .nan, latencyFrames: 1) == nil, "nan rate")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: .infinity, latencyFrames: 1) == nil, "+inf rate")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: -.infinity, latencyFrames: 1) == nil, "-inf rate")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: 48_000, latencyFrames: -1) == nil, "negative latencyFrames")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: 48_000, latencyFrames: 3) == nil, "latencyFrames == count")
            expect(PhaseMetrics.measure(impulse: [1, -2, 1], rate: 48_000, latencyFrames: 10) == nil, "latencyFrames > count")
        }

        print("PhaseMetricsTests: PASS")
    }
}

extension PhaseMetricsTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Phase metrics")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { PhaseMetricsTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "PhaseMetricsTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "PhaseMetricsTests-stderr.txt")
        }
    }
}
