import Foundation

/// Oversampled colour stage: Kaiser-windowed sinc interpolation and decimation (β = `beta`, `halfSpan` base-rate
/// samples per side, cutoff at the base Nyquist). Each stage adds `halfSpan` base samples of delay.
final class ToneColor {
    enum Mode:String, Codable, CaseIterable { case clean, softClip, tube, transformer, excite }
    struct Settings:Codable, Equatable {
        var mode = Mode.clean, quality = 2
        var drive = 3.0, mix = 0.0, trim = 0.0
        var factor:Int { mode == .clean ? 0 : quality == 4 ? 4 : quality == 2 ? 2 : 1 }
    }
    private typealias Pair = SIMD2<Double>
    private let input: UnsafeMutablePointer<Pair>, output: UnsafeMutablePointer<Pair>
    private let coeff:[Double], up:Int, split:Double, dc:Double
    static let halfSpan = 24, beta = 10.0
    private static let outMask = 1023          // upsampled ring: holds 2·halfSpan·4+1 = 289 taps
    private var cursor = 0, ocursor = 0, history = Pair.zero, highLP = Pair.zero, prev = Pair.zero, blocked = Pair.zero
    private var blend = 0.0
    var settings = Settings()
    var latency:Int { up == 1 ? 0 : 2*Self.halfSpan }
    init(rate:Double, factor:Int) {
        up = factor; split = 1-exp(-2 * .pi * 3000/(rate*Double(factor))); dc = exp(-2 * .pi * 8/rate)
        input = .allocate(capacity:128); input.initialize(repeating:.zero,count:128)
        output = .allocate(capacity:Self.outMask+1); output.initialize(repeating:.zero,count:Self.outMask+1)
        var taps = [Double]()
        if factor > 1 {
            let m = Self.halfSpan*factor
            func i0(_ x:Double) -> Double { var sum = 1.0, term = 1.0, k = 1.0; while term > 1e-12*sum { term *= (x/(2*k))*(x/(2*k)); sum += term; k += 1 }; return sum }
            let norm = i0(Self.beta)
            for i in -m...m {
                let r = Double(i)/Double(m), v = Double.pi*Double(i)/Double(factor)
                let w = i0(Self.beta*sqrt(max(0,1-r*r)))/norm
                taps.append(w*(i == 0 ? 1 : sin(v)/v))
            }
            let sum = taps.reduce(0,+); taps = taps.map { $0/sum }
        }
        coeff = taps
    }
    deinit { input.deallocate(); output.deallocate() }
    func process(_ l:UnsafeMutablePointer<Float>,_ r:UnsafeMutablePointer<Float>,_ n:Int) {
        let s = settings, g = pow(10,min(30,max(0,s.drive))/20), trim = pow(10,min(6,max(-24,s.trim))/20)
        let target = min(1,max(0,s.mix))
        for i in 0..<n {
            let x = Pair(Double(l[i]),Double(r[i]))
            let base = ocursor
            input[cursor] = x
            let dry = input[(cursor-latency)&127]
            var wet = Pair.zero
            for phase in 0..<up {
                var z = up == 1 ? x : Pair.zero
                var j = phase
                while j < coeff.count { z += input[(cursor-j/up)&127]*(coeff[j]*Double(up)); j += up }
                history += (z-history)*split
                var y = z
                for c in 0..<2 {
                    let v = z[c]*g
                    switch s.mode {
                    case .clean: break
                    case .softClip: y[c] = tanh(v)
                    case .tube: y[c] = tanh(v+0.24)-tanh(0.24)
                    case .transformer: y[c] = tanh(v+0.3*g*history[c])
                    case .excite:
                        let high = (z[c]-history[c])*g
                        highLP[c] += min(1,split*3)*(tanh(high)-highLP[c]); y[c] += 0.35*highLP[c]
                    }
                }
                output[(base+phase)&Self.outMask] = y
                if up == 1 { wet = y }
                else if phase == 0 { for k in coeff.indices { wet += output[(base-k)&Self.outMask]*coeff[k] } }
            }
            blocked = wet-prev+blocked*dc; prev = wet
            blend += min(1/256,max(-1/256,target-blend))
            let result = dry+(blocked*trim-dry)*blend
            l[i] = Float(result.x); r[i] = Float(result.y); cursor = (cursor+1)&127; ocursor = (ocursor+up)&Self.outMask
        }
    }
}
