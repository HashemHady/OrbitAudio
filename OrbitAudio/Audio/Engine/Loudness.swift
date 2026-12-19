import Foundation
import Synchronization

/// All filters, histogram work and interpolation run on the consumer, not in the mixer tap.
final class Loudness {
    private typealias Pair = SIMD2<Double>
    private struct Biquad {
        let b0:Double,b1:Double,b2:Double,a1:Double,a2:Double
        var z1 = Pair.zero, z2 = Pair.zero
        mutating func tick(_ x:Pair) -> Pair {
            let y = x*b0+z1; z1 = x*b1-y*a1+z2; z2 = x*b2-y*a2; return y
        }
    }
    private var shelf:Biquad, hp:Biquad
    private var frames = 0, energy = 0.0, raw = 0.0, peak = 0.0, blocks = 0
    private let hop:Int
    private var recent = [Double](), history = [Pair](repeating:.zero,count:32), pos = 0
    private var histogram = [Int](repeating:0,count:1201), shortHist = [Int](repeating:0,count:1201)
    private let interpolator:[Double]
    private(set) var momentary:Double?, short:Double?, integrated:Double?, range:Double?, crest:Double?, truePeak:Double?
    init(rate:Double) {
        hop = max(1,Int((rate/10).rounded()))
        let k = tan(.pi*1681.974450955533/rate), q = 0.7071752369554196
        let v = pow(10.0,3.999843853973347/20), h = pow(v,0.4996667741545416), d = 1+k/q+k*k
        shelf = Biquad(b0:(v+h*k/q+k*k)/d,b1:2*(k*k-v)/d,b2:(v-h*k/q+k*k)/d,a1:2*(k*k-1)/d,a2:(1-k/q+k*k)/d)
        let t = tan(.pi*38.13547087602444/rate), u = t/0.5003270373238773, den = 1+u+t*t
        hp = Biquad(b0:1,b1:-2,b2:1,a1:2*(t*t-1)/den,a2:(1-u+t*t)/den)
        interpolator = (0..<96).map { index in
            let x = Double(index%32)-15-Double(index/32+1)/4
            return sin(.pi*x)/(.pi*x)*(0.5+0.5*cos(.pi*x/16))
        }
    }
    private func lu(_ e:Double) -> Double? { e>1e-15 ? -0.691+10*log10(e) : nil }
    private func bin(_ l:Double) -> Int { min(1200,max(0,Int(((l+70)*10).rounded()))) }
    private func average(_ bins:[Int],_ gate:Double) -> Double? {
        var count = 0, sum = 0.0
        for i in bin(gate)...1200 where bins[i]>0 { count += bins[i]; sum += Double(bins[i])*pow(10,Double(i)/100-7) }
        return count>0 ? 10*log10(sum/Double(count)) : nil
    }
    func add(_ left:Double,_ right:Double) {
        let x = Pair(left,right), y = hp.tick(shelf.tick(x))
        energy += y.x*y.x+y.y*y.y; raw += x.x*x.x+x.y*x.y
        history[pos] = x; peak = max(peak,abs(left),abs(right))
        for p in 0..<3 {
            var z = Pair.zero
            for j in 0..<32 { z += history[(pos-j)&31]*interpolator[p*32+j] }
            peak = max(peak,abs(z.x),abs(z.y))
        }
        pos = (pos+1)&31; frames += 1
        guard frames == hop else { return }
        recent.append(energy/Double(hop)); if recent.count>30 { recent.removeFirst() }
        frames = 0; energy = 0; blocks += 1
        if peak>0 { truePeak = 20*log10(peak); crest = 20*log10(peak/sqrt(raw/(2*Double(blocks)*Double(hop)))) }
        if recent.count>=4 {
            momentary = lu(recent.suffix(4).reduce(0,+)/4)
            if let m = momentary, m >= -70 { histogram[bin(m)] += 1 }
            if let mean = average(histogram,-70) { integrated = average(histogram,mean-10) }
        }
        if recent.count == 30 {
            short = lu(recent.reduce(0,+)/30)
            if let v = short, v >= -70 {
                shortHist[bin(v)] += 1
                let start = bin((average(shortHist,-70) ?? -70)-20)
                let n = shortHist[start...].reduce(0,+)
                if n>=2 {
                    var c = 0, lo:Int?
                    for j in start...1200 {
                        c += shortHist[j]; if c>max(0,n/10-1) && lo==nil { lo = j }
                        if c>max(0,95*n/100-1) { range = Double(j-(lo ?? j))/10; break }
                    }
                }
            }
        }
    }
}

/// One mixer producer; the Output panel drains the bounded queue while mounted.
final class LevelTap {
    private let samples = UnsafeMutablePointer<SIMD2<Float>>.allocate(capacity:131072)
    private let end = Atomic<Int>(0), start = Atomic<Int>(0), overflow = Atomic<Bool>(false)
    private let on = Atomic<Bool>(false)
    private var meter:Loudness?
    deinit { samples.deallocate() }
    func enable(_ enabled:Bool) { on.store(enabled,ordering:.releasing) }
    func write(_ l:UnsafePointer<Float>,_ r:UnsafePointer<Float>,_ count:Int) {
        guard on.load(ordering:.acquiring) else { return }
        let e = end.load(ordering:.relaxed)
        guard e+count-start.load(ordering:.acquiring)<=131072 else { overflow.store(true,ordering:.releasing); return }
        for i in 0..<count { samples[(e+i)&131071] = SIMD2(l[i],r[i]) }
        end.store(e+count,ordering:.releasing)
    }
    func reset() { start.store(end.load(ordering:.acquiring),ordering:.releasing); meter = nil }
    func read(rate:Double) -> Loudness {
        if overflow.exchange(false,ordering:.acquiringAndReleasing) { reset() }
        if meter == nil { meter = Loudness(rate:rate) }
        let m = meter!, e = end.load(ordering:.acquiring)
        for i in start.load(ordering:.relaxed)..<e { let x = samples[i&131071]; m.add(Double(x.x),Double(x.y)) }
        start.store(e,ordering:.releasing); return m
    }
}