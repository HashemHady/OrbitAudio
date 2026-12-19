import Testing
import Foundation
import AVFoundation
enum CaptureConcurrencyTests {
    static func main() {
        let f = Feed(), meter = Spectrum(), tasks = DispatchGroup()
        let n = 512, iterations = 1200
        let fmt = AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!
        let buf = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:512)!; buf.frameLength = 512
        buf.floatChannelData![0].update(repeating:0.25,count:n); buf.floatChannelData![1].update(repeating:-0.25,count:n)
        meter.levels.enable(true)
        DispatchQueue.global().async(group:tasks) {
            let l = [Float](repeating:0.25,count:n), r = [Float](repeating:-0.25,count:n)
            for _ in 0..<iterations { f.push(l,r,n); meter.add(buf); usleep(30) }
        }
        DispatchQueue.global().async(group:tasks) {
            var l = [Float](repeating:0,count:n),r = l
            for k in 0..<iterations {
                f.pull(Double(k*n),n,0,&l); f.pull(Double(k*n),n,1,&r)
                precondition(l[100] == -r[100]); usleep(30)
            }
        }
        DispatchQueue.global().async(group:tasks) {
            for _ in 0..<120 { _ = f.captureStats; _ = meter.values(48000); usleep(250) }
        }
        tasks.wait(); let total = f.captureStats.2+f.dropped.load(ordering:.relaxed)
        precondition(total == n*iterations); print("Concurrent capture accounted frames",total)
    }
}

extension CaptureConcurrencyTests {
    /// Runs the check in its own process, so a failed precondition is reported as a failure instead of stopping the run.
    /// Its console output is attached to the test result.
    @Test("Capture concurrency", .enabled(if: ProcessInfo.processInfo.environment["ORBIT_CAPTURE_STRESS"] == "1", "Long concurrency stress; set ORBIT_CAPTURE_STRESS=1 and enable Thread Sanitizer"))
    static func passes() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) { CaptureConcurrencyTests.main() }
        if let result {
            Attachment.record(result.standardOutputContent, named: "CaptureConcurrencyTests-stdout.txt")
            Attachment.record(result.standardErrorContent, named: "CaptureConcurrencyTests-stderr.txt")
        }
    }
}
