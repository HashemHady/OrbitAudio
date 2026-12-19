import Testing
import Foundation
struct FIRLabTests {
    static func main() {
        func make(_ n: Int, _ window: OrbitWindow, _ frequencies: [Double] = [20, 500, 1000, 2000, 20000]) -> [Float]? {
            FIRDesign.makeLab(taps: n, rate: 48000, grid: frequencies, db: [0,0,6,0,0], window: window, beta: 8)
        }
        precondition(make(65536, .hann) == nil && make(3000, .hann) == nil)
        precondition(make(4096, .kaiser, [20,500,500,2000,20000]) == nil)
        for w in OrbitWindow.allCases {
            for n in [1024,8192,32768] {
                let h = make(n,w)!
                precondition(h.count == n && h[0] == 0 && h.allSatisfy { $0.isFinite })
                precondition((1..<n/2).allSatisfy { h[n/2+$0] == h[n/2-$0] })
                var gain = 0.0
                for i in h.indices { gain += Double(h[i])*cos(2*Double.pi*1000*Double(i-n/2)/48000) }
                let db = 20*log10(gain)
                precondition(abs(db-6) < 0.6)
                print(w,n,db,Double(EQPhase.block+n/2)/48,"ms")
            }
        }
    }
}

extension FIRLabTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("FIR lab")
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { FIRLabTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "FIRLabTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "FIRLabTests-stderr.txt")
        }
    }
}
