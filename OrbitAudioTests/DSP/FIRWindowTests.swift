import Testing
import Foundation

struct FIRWindowTests {
    private var failures: [String] = []

    static func main() {
        var check = FIRWindowTests()
        check.run()
    }

    private mutating func run() {
        checkBounds()
        checkKnownHannN5()
        checkSymmetryAndUnityCenter()
        checkKaiserBetaBehavior()
        checkCodableAndCases()

        if failures.isEmpty {
            print("FIRWindowTests: PASS")
        } else {
            for failure in failures {
                print("FAIL: \(failure)")
            }
            exit(1)
        }
    }

    private mutating func expect(_ condition: Bool, _ message: String) {
        if !condition {
            failures.append(message)
        }
    }

    private mutating func checkBounds() {
        let outOfRangeCounts = [Int.min, -100, -1, 0, 131_074, 200_000, Int.max]
        for window in OrbitWindow.allCases {
            for count in outOfRangeCounts {
                let w = window.weights(count: count)
                expect(w.isEmpty, "\(window.rawValue) count=\(count) expected empty, got \(w.count)")
            }

            let single = window.weights(count: 1)
            expect(single == [1.0], "\(window.rawValue) count=1 expected [1.0], got \(single)")

            let maxCount = 131_073
            let large = window.weights(count: maxCount)
            expect(large.count == maxCount, "\(window.rawValue) count=\(maxCount) length mismatch: \(large.count)")
            if large.count == maxCount {
                expect(
                    large[maxCount / 2] == 1.0,
                    "\(window.rawValue) count=\(maxCount) center expected 1.0, got \(large[maxCount / 2])"
                )
                var symmetric = true
                var finiteAndBounded = true
                for i in 0..<(maxCount / 2) {
                    let a = large[i]
                    let b = large[maxCount - 1 - i]
                    if a.bitPattern != b.bitPattern {
                        symmetric = false
                        break
                    }
                    if !a.isFinite || a < 0.0 || a > 1.0 {
                        finiteAndBounded = false
                        break
                    }
                }
                expect(symmetric, "\(window.rawValue) count=\(maxCount) failed bit symmetry")
                expect(finiteAndBounded, "\(window.rawValue) count=\(maxCount) had out-of-range or nonfinite weight")
            }
        }
    }

    private mutating func checkKnownHannN5() {
        let w = OrbitWindow.hann.weights(count: 5)
        let expected: [Double] = [0.0, 0.5, 1.0, 0.5, 0.0]
        expect(w.count == 5, "hann N=5 expected count 5, got \(w.count)")
        if w.count == 5 {
            expect(w[0] == 0.0 && w[4] == 0.0, "hann N=5 endpoints expected 0.0, got [\(w[0]), \(w[4])]")
            expect(w[2] == 1.0, "hann N=5 center expected 1.0, got \(w[2])")
            expect(w[1].bitPattern == w[3].bitPattern, "hann N=5 mirror [1]/[3] not bit-identical")
            for i in 0..<5 {
                expect(
                    abs(w[i] - expected[i]) <= 1e-12,
                    "hann N=5 index \(i) expected \(expected[i]), got \(w[i])"
                )
            }
        }
    }

    private mutating func checkSymmetryAndUnityCenter() {
        let oddCounts = [1, 3, 5, 7, 17, 65, 1025]
        let evenCounts = [2, 4, 6, 16, 64, 1024]

        for window in OrbitWindow.allCases {
            for count in oddCounts + evenCounts {
                let w = window.weights(count: count)
                expect(w.count == count, "\(window.rawValue) count=\(count) wrong length \(w.count)")
                guard w.count == count else { continue }

                var bitSymmetric = true
                var validRange = true
                for i in 0..<count {
                    let a = w[i]
                    let b = w[count - 1 - i]
                    if a.bitPattern != b.bitPattern {
                        bitSymmetric = false
                        break
                    }
                    if !a.isFinite || a < 0.0 || a > 1.0 {
                        validRange = false
                        break
                    }
                }
                expect(bitSymmetric, "\(window.rawValue) count=\(count) not bit-symmetric")
                expect(validRange, "\(window.rawValue) count=\(count) weight outside [0, 1] or nonfinite")

                if count % 2 == 1 {
                    let center = w[count / 2]
                    expect(center == 1.0, "\(window.rawValue) odd count=\(count) center expected 1.0, got \(center)")
                }
            }
        }
    }

    private mutating func checkKaiserBetaBehavior() {
        for count in [1, 2, 4, 5, 16, 33] {
            let rect = OrbitWindow.kaiser.weights(count: count, beta: 0)
            expect(rect.count == count, "kaiser beta=0 count=\(count) wrong length")
            expect(rect.allSatisfy { $0 == 1.0 }, "kaiser beta=0 count=\(count) expected rectangular all 1.0")

            let negClamped = OrbitWindow.kaiser.weights(count: count, beta: -5)
            expect(
                negClamped.count == rect.count && zip(negClamped, rect).allSatisfy { $0.bitPattern == $1.bitPattern },
                "kaiser beta=-5 count=\(count) should clamp to beta=0"
            )
        }

        let count = 33
        let defaultW = OrbitWindow.kaiser.weights(count: count)
        let explicit8 = OrbitWindow.kaiser.weights(count: count, beta: 8)
        let nanW = OrbitWindow.kaiser.weights(count: count, beta: .nan)
        let posInfW = OrbitWindow.kaiser.weights(count: count, beta: .infinity)
        let negInfW = OrbitWindow.kaiser.weights(count: count, beta: -.infinity)

        for (label, candidate) in [("explicit 8", explicit8), ("nan", nanW), ("+inf", posInfW), ("-inf", negInfW)] {
            expect(
                candidate.count == defaultW.count && zip(candidate, defaultW).allSatisfy { $0.bitPattern == $1.bitPattern },
                "kaiser \(label) should match default beta=8"
            )
        }

        let beta16 = OrbitWindow.kaiser.weights(count: count, beta: 16)
        let betaOver = OrbitWindow.kaiser.weights(count: count, beta: 42)
        expect(
            beta16.count == betaOver.count && zip(beta16, betaOver).allSatisfy { $0.bitPattern == $1.bitPattern },
            "kaiser beta=42 should clamp to beta=16"
        )
        expect(beta16[count / 2] == 1.0, "kaiser beta=16 odd center expected 1.0")
        expect(
            beta16[0] > 0.0 && beta16[0] < defaultW[0] && defaultW[0] < 1.0,
            "kaiser endpoint taper should decrease with beta"
        )
    }

    private mutating func checkCodableAndCases() {
        expect(OrbitWindow.allCases == [.hann, .blackman, .kaiser], "OrbitWindow.allCases mismatch")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        do {
            let data = try encoder.encode(OrbitWindow.allCases)
            let decoded = try decoder.decode([OrbitWindow].self, from: data)
            expect(decoded == OrbitWindow.allCases, "Codable round-trip mismatch")
        } catch {
            expect(false, "Codable round-trip threw: \(error)")
        }
    }
}

extension FIRWindowTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("FIR window")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { FIRWindowTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "FIRWindowTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "FIRWindowTests-stderr.txt")
        }
    }
}
