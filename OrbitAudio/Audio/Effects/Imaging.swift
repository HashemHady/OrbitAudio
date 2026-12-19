import Foundation

/// Stereo stage upstream of the space renderer. Residual bands sum to dry with no crossover delay.
final class Imaging {
    struct Settings: Codable, Equatable {
        var enabled = false
        var bassWidth = 1.0, midWidth = 1.0, highWidth = 1.0
        var bassPan = 0.0, midPan = 0.0, highPan = 0.0
        var monoBassHz = 0.0, leftMS = 0.0, rightMS = 0.0
        var leftPhaseHz = 0.0, rightPhaseHz = 0.0
        var invertLeft = false, invertRight = false
    }
    var settings = Settings()
    private typealias Pair = SIMD2<Double>
    private let rate: Double, bass: Double, treble: Double, mask: Int
    private let ring: UnsafeMutablePointer<Pair>
    private var low = Pair.zero, lower = Pair.zero, phaseState = Pair.zero
    private var hp1 = 0.0, hp2 = 0.0, cursor = 0, filled = 0
    private var delays = Pair.zero, mix = 0.0, primed = false
    init(rate:Double) {
        self.rate = rate
        bass = 1-exp(-2 * .pi * 200/rate); treble = 1-exp(-2 * .pi * 3500/rate)
        var n = 4
        while Double(n) < rate*0.021+2 { n *= 2 }
        mask = n-1; ring = .allocate(capacity:n); ring.initialize(repeating:.zero,count:n)
    }
    deinit { ring.deallocate() }
    @inline(__always) private func place(_ x:Pair,_ width:Double,_ pan:Double) -> Pair {
        let m = (x.x+x.y)*0.5, side = (x.x-x.y)*0.5*min(2,max(0,width))
        return Pair(m+side,m-side)*Pair(1-max(0,min(1,pan)),1+min(0,max(-1,pan)))
    }
    func process(_ l:UnsafeMutablePointer<Float>,_ r:UnsafeMutablePointer<Float>,_ count:Int) {
        let s = settings
        if !s.enabled && mix == 0 { filled = 0; low = .zero; lower = .zero; phaseState = .zero; hp1 = 0; hp2 = 0; delays = .zero; return }
        func coefficient(_ hz:Double) -> Double {
            let t = tan(.pi*min(rate*0.45,max(10,hz))/rate)
            return (t-1)/(t+1)
        }
        let phase = Pair(coefficient(s.leftPhaseHz),coefficient(s.rightPhaseHz))
        let target = Pair(min(20,max(0,s.leftMS)),min(20,max(0,s.rightMS)))*(rate/1000)
        let p = exp(-2 * .pi * min(500,max(1,s.monoBassHz))/rate)
        let neutral = s.bassWidth == 1 && s.midWidth == 1 && s.highWidth == 1 && s.bassPan == 0 && s.midPan == 0 && s.highPan == 0
        let sign = Pair(s.invertLeft ? -1:1,s.invertRight ? -1:1)
        if !primed { mix = 1; delays = target; primed = true }
        for i in 0..<count {
            let x = Pair(Double(l[i]),Double(r[i]))
            low += (x-low)*bass; lower += (x-lower)*treble
            var y = neutral ? x : place(low,s.bassWidth,s.bassPan) + place(lower-low,s.midWidth,s.midPan) + place(x-lower,s.highWidth,s.highPan)
            if s.monoBassHz > 0 {
                let side = (y.x-y.y)*0.5
                hp1 += (1-p)*(side-hp1)
                let h = (side-hp1)*(1+p)/(2*p)
                hp2 += (1-p)*(h-hp2)
                let change = (h-hp2)*(1+p)/(2*p)-side
                y += Pair(change,-change)
            } else { hp1 = 0; hp2 = 0 }
            let filtered = phase*y + phaseState
            phaseState = y-phase*filtered
            if s.leftPhaseHz > 0 { y.x = filtered.x }
            if s.rightPhaseHz > 0 { y.y = filtered.y }
            ring[cursor] = y*sign
            filled = min(mask+1,filled+1)
            for c in 0..<2 {
                delays[c] += min(0.125,max(-0.125,target[c]-delays[c]))
                let whole = Int(delays[c]), frac = delays[c]-Double(whole)
                let near = filled > whole ? ring[(cursor-whole)&mask][c] : 0
                let far = filled > whole+1 ? ring[(cursor-whole-1)&mask][c] : 0
                y[c] = near*(1-frac)+far*frac
            }
            cursor = (cursor+1)&mask
            mix = min(1,max(0,mix+(s.enabled ? 1 : -1)/256.0))
            let out = x+(y-x)*mix
            l[i] = Float(out.x); r[i] = Float(out.y)
        }
    }
}