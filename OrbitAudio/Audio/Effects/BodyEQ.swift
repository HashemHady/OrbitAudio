import Foundation

/// Complementary low/high shelves on the onset and sustain paths. No render-time buffers allocated.
final class BodyEQ {
    struct Settings: Codable, Equatable {
        var enabled = false
        var attackDB = 0.0, sustainDB = 0.0, attackTilt = 0.0, sustainTilt = 0.0
    }
    private let splitter: TransientSplit
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 2048)
    private let crossover: Float, slew: Float
    private var low = SIMD4<Float>.zero
    private var gain = SIMD4<Float>(repeating: 1)
    var settings = Settings()
    init(rate: Double) {
        splitter = TransientSplit(rate: rate)!
        crossover = Float(1 - exp(-2 * .pi * 1000 / rate))
        slew = Float(1 - exp(-200 / rate))
    }
    deinit { scratch.deallocate() }
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        let s = settings
        guard s.enabled else { return }
        func bound(_ v: Double) -> Double { min(12,max(-12,v)) }
        func amp(_ g: Double, _ t: Double) -> Float { Float(pow(10,(bound(g) + bound(t)/2)/20)) }
        let target = SIMD4(amp(s.attackDB,-s.attackTilt), amp(s.attackDB,s.attackTilt),
                           amp(s.sustainDB,-s.sustainTilt), amp(s.sustainDB,s.sustainTilt))
        let a = scratch, b = a+512, c = b+512, d = c+512
        var start = 0
        while start < n {
            let count = min(512,n-start)
            splitter.process(l+start,r+start,attackL:a,attackR:b,sustainL:c,sustainR:d,count:count)
            for i in 0..<count {
                let x = SIMD4(a[i],b[i],c[i],d[i])
                low += (x-low)*crossover
                gain += (target-gain)*slew
                let y = low * SIMD4(gain.x,gain.x,gain.z,gain.z) + (x-low) * SIMD4(gain.y,gain.y,gain.w,gain.w)
                l[start+i] = y.x + y.z; r[start+i] = y.y + y.w
            }
            start += count
        }
    }
}
