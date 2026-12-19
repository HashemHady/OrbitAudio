import Testing
import Foundation

// Measures flatTilt: pivot accuracy, slope linearity over 20 Hz–20 kHz, extremes, stability, identity.
struct TiltFilterTests {
    static func total(_ s: [EQCoefficients], _ hz: Double, _ rate: Double) -> Double { s.reduce(0) { $0 + $1.db(hz: hz, rate: rate) } }

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        var b = try! JSONDecoder().decode(EQBand.self, from: Data(#"{"kind":"TILT","gain":12}"#.utf8))
        precondition(!b.flatTilt && b.sectionCount == 1)
        b.flatTilt = true
        let restored = try! JSONDecoder().decode(EQBand.self, from: JSONEncoder().encode(b))
        precondition(restored == b && b.sectionCount == FilterDesign.flatTiltCount)
        var channel = EQChannelSettings(); channel.mode = .expert; channel.expert = [b]
        let grid = [20.0, 1000, 20000]
        let response = channel.targetDB(grid, rate: 48000)
        precondition(response[0] < -5 && abs(response[1]) < 1e-6 && response[2] > 4)
        precondition(FilterDesign.flatTilt(pivot: 1000, gain: 0, rate: 48_000).allSatisfy { $0 == EQCoefficients() })
        precondition(FilterDesign.flatTilt(pivot: 1000, gain: 0, rate: 48_000).count == FilterDesign.flatTiltCount)
        var worstPivot = 0.0, worstLine = 0.0, worstEnds = 0.0, worstBoost = 0.0
        for rate in [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000] {
            for pivot in [50.0, 500, 1_000, 3_000, 10_000] {
                for gain in [-12.0, -6, -3, 3, 6, 12, 24, -24, 60, -60] {
                    let s = FilterDesign.flatTilt(pivot: pivot, gain: gain, rate: rate)
                    precondition(s.count == FilterDesign.flatTiltCount && s.allSatisfy(\.isStable), "unstable/count")
                    let eg = min(max(gain, -24), 24)
                    let e = abs(total(s, pivot, rate)); worstPivot = max(worstPivot, e)
                    // Ideal: eg dB per 3 decades through the pivot, measured on 1/12-octave grid, 20 Hz–min(20k, 0.45 rate).
                    var err = 0.0, hz = 20.0
                    while hz <= min(20_000, rate * 0.45) {
                        let ideal = eg / 3 * log10(hz / pivot)
                        err = max(err, abs(total(s, hz, rate) - ideal)); hz *= pow(2, 1.0 / 12)
                    }
                    // Ripple excluding edge half-steps is what matters; edges are inside this measure.
                    worstLine = max(worstLine, err / max(1, abs(eg)) * 12)
                    let lo = total(s, 20, rate) - total(s, pivot, rate), hi = total(s, min(20_000, rate * 0.45), rate) - total(s, pivot, rate)
                    worstEnds = max(worstEnds, abs(hi - lo - eg * (min(20_000, rate * 0.45) > 19_000 ? 1 : 0)))
                    // Extremes: any frequency incl. DC-ish and Nyquist.
                    for f in [1.0, 5, rate * 0.499, rate * 0.25] {
                        worstBoost = max(worstBoost, abs(total(s, f, rate)))
                    }
                    if rate == 48_000 && pivot == 1_000 && abs(gain) == 12 || (rate == 192_000 && pivot == 1_000 && abs(gain) == 6) || (rate == 44_100 && pivot == 1_000 && abs(gain) == 12) {
                        print(String(format: "rate %6.0f pivot %5.0f gain %+4.0f: pivot err %.4f dB, max line err %.3f dB, 20Hz %+.2f 20k %+.2f", rate, pivot, gain,
                                     e, err, total(s, 20, rate) - total(s, pivot, rate), total(s, min(20_000, rate * 0.45), rate) - total(s, pivot, rate)))
                    }
                }
            }
        }
        print(String(format: "worst pivot err %.5f dB; worst line err per 12 dB of tilt %.3f dB; worst span err %.3f dB; worst |response| anywhere %.2f dB", worstPivot, worstLine, worstEnds, worstBoost))
        precondition(worstPivot < 1e-6)
        precondition(worstLine < 1.0, "line")
        print("OrbitTilt OK")
    }
}

extension TiltFilterTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Tilt filter")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { TiltFilterTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "TiltFilterTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "TiltFilterTests-stderr.txt")
        }
    }
}
