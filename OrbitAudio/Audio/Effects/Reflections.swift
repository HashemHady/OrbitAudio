import Foundation

final class Reflections {
    struct Settings: Codable, Equatable {
        var mix = 0.0, preMS = 12.0, earlyMS = 9.0, spread = 0.6, earlyDB = -6.0
        var low = 1.4, mid = 1.0, high = 0.65
    }
    private typealias Pair = SIMD2<Double>
    private let ring: UnsafeMutablePointer<Pair>, rate: Double, mask: Int
    private var pos = 0, filled = 0, mix = 0.0, age = 0.0, width = 0.0
    private var low = Pair.zero, upper = Pair.zero
    private let tails: UnsafeMutablePointer<Pair>
    var settings = Settings()
    init(rate:Double) {
        self.rate = rate
        var n = 1; while Double(n)<rate*0.5 { n *= 2 }; mask = n-1
        ring = .allocate(capacity:n); ring.initialize(repeating:.zero,count:n)
        tails = .allocate(capacity:n*3); tails.initialize(repeating:.zero,count:n*3)
    }
    deinit { ring.deallocate(); tails.deallocate() }
    private func tap(_ delay:Double) -> Pair {
        let k = Int(delay), f = delay-Double(k)
        let near = filled>k ? ring[(pos-k)&mask] : .zero
        let far = filled>k+1 ? ring[(pos-k-1)&mask] : .zero
        return near*(1-f)+far*f
    }
    func process(_ l:UnsafeMutablePointer<Float>,_ r:UnsafeMutablePointer<Float>,_ n:Int) {
        let s = settings, target = max(0,min(1,s.mix))
        guard target>0 || mix>0 else { filled = 0; low = .zero; upper = .zero; return }
        let delay = rate*0.001*(max(0,min(200,s.preMS))+max(1,min(80,s.earlyMS)))
        let spread = rate*0.008*max(0,min(1,s.spread))
        if filled == 0 { age = delay; width = spread }
        let gain = pow(10,min(0,max(-48,s.earlyDB))/20)
        let a = 1-exp(-2 * .pi * 250/rate), b = 1-exp(-2 * .pi * 4000/rate)
        let periods = SIMD4<Int32>(Int32(rate*0.037),Int32(rate*0.031),Int32(rate*0.023),0)
        var feedback = SIMD4<Double>.zero
        for k in 0..<3 {
            let t = k == 0 ? s.low : k == 1 ? s.mid : s.high
            feedback[k] = pow(0.001,Double(periods[k])/(rate*min(5,max(0.1,t))))
        }
        for i in 0..<n {
            let x = Pair(Double(l[i]),Double(r[i])); ring[pos] = x; filled = min(mask,filled+1)
            age += max(-0.1,min(0.1,delay-age)); width += max(-0.1,min(0.1,spread-width))
            let early = Pair(tap(age).x,tap(age+width).y)
            low += (early-low)*a; upper += (early-upper)*b
            var wet = early*gain
            for k in 0..<3 {
                let offset = k*(mask+1), d = Int(periods[k])
                let old = filled>d ? tails[offset+((pos-d)&mask)] : Pair.zero
                let band = k == 0 ? low : k == 1 ? upper-low : early-upper
                tails[offset+pos] = band+old*feedback[k]
                wet += old*0.22
            }
            mix += max(-1/512,min(1/512,target-mix))
            let y = x+(wet-x)*mix
            l[i] = Float(y.x); r[i] = Float(y.y); pos = (pos+1)&mask
        }
    }
}

/// Relative to Orbit's own gain only. Reserve the larger shelf boost before summing.
final class QuietCurve {
    struct Settings: Codable, Equatable {
        var enabled = false, reference = 0.75, bass = 6.0, treble = 3.0, span = 30.0
        func amount(_ volume:Double) -> Double {
            guard enabled else { return 0 }
            return min(1,max(0,20*log10(max(0.01,min(1,reference))/max(volume,1e-6))/max(1,span)))
        }
    }
    var settings = Settings(), volume = 1.0
    private let a:Double,b:Double,slew:Double
    private var low = SIMD2<Double>.zero, upper = SIMD2<Double>.zero
    private var gains = SIMD4<Double>(1,1,1,0)
    init(rate:Double) { a = 1-exp(-2 * .pi * 160/rate); b = 1-exp(-2 * .pi * 5500/rate); slew = 1-exp(-40/rate) }
    func process(_ l:UnsafeMutablePointer<Float>,_ r:UnsafeMutablePointer<Float>,_ n:Int) {
        let f = settings.amount(volume)
        if f == 0 && gains.y > 0.99999999 { gains = SIMD4(1,1,1,0); return }
        let bass = min(12,max(0,settings.bass))*f, high = min(12,max(0,settings.treble))*f
        let reserve = max(bass,high)
        let target = SIMD4(pow(10,(bass-reserve)/20),pow(10,-reserve/20),pow(10,(high-reserve)/20),0.0)
        for i in 0..<n {
            let x = SIMD2(Double(l[i]),Double(r[i])); gains += (target-gains)*slew
            low += (x-low)*a; upper += (x-upper)*b
            let y = x*gains.y+low*(gains.x-gains.y)+(x-upper)*(gains.z-gains.y)
            l[i] = Float(y.x); r[i] = Float(y.y)
        }
    }
}
