import AudioToolbox
import AVFoundation
import Foundation
import Synchronization

struct LimiterSettings: Codable, Equatable {
    var enabled = true
    /// Output ceiling in dBTP (true peak, 8× oversampled detection).
    var ceiling = -1.0
    /// Release time constant in ms.
    var release = 120.0

    static let ceilingRange = -12.0...0.0
    static let releaseRange = 10.0...1_000.0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        ceiling = try c.decodeIfPresent(Double.self, forKey: .ceiling) ?? -1
        release = try c.decodeIfPresent(Double.self, forKey: .release) ?? 120
    }
}

/// Look-ahead true-peak limiter.
///
/// Detection: every input interval [m, m+1) is reconstructed at 8× with a 64-tap-per-phase
/// Kaiser-windowed sinc, and the peak of the interval and its predecessor gives the gain the
/// sample m may carry (r[m] = ceiling / peak). Gain path: sliding minimum over D+1 samples, then a
/// D+1 box average (smooth attack that provably reaches r[m] by the time sample m is output),
/// then one-pole release that only slows gain *increases*. Audio is delayed 32 + D samples.
/// Stereo-linked. Not a mastering loudness maximiser; it is a transparent safety stage.
final class TruePeakLimiterKernel: @unchecked Sendable {
    static let taps = 64, center = 32, phases = 8, ring = 1024
    private static let mask = ring - 1

    private let ceilingBits = Atomic<UInt64>((-1.0).bitPattern)
    private let releaseBits = Atomic<UInt64>(120.0.bitPattern)
    private let enabledFlag = Atomic<Bool>(true)
    private let reductionBits = Atomic<UInt32>(Float(0).bitPattern)

    private(set) var rate = 48_000.0
    private(set) var lookahead = 72
    private var channels = 0
    private let coefficients = UnsafeMutablePointer<Double>.allocate(capacity: (phases - 1) * taps)

    private var history: UnsafeMutablePointer<Float>?   // channels × 16
    private var delay: UnsafeMutablePointer<Float>?     // channels × ring
    private var scratch: UnsafeMutablePointer<Float>?   // channels × maxFrames
    private var maxFrames = 0
    private let minIndex = UnsafeMutablePointer<Int>.allocate(capacity: ring)
    private let minValue = UnsafeMutablePointer<Double>.allocate(capacity: ring)
    private let box = UnsafeMutablePointer<Double>.allocate(capacity: ring)
    private var head = 0, tail = 0, boxSum = 0.0, gain = 1.0, previousPeak = 0.0, n = 0

    init() {
        for phase in 1..<Self.phases {
            let f = Double(phase) / Double(Self.phases)
            var row = (0..<Self.taps).map { j -> Double in
                let t = f - Double(j - (Self.center - 1))
                let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
                let x = t / Double(Self.center)
                return abs(x) >= 1 ? 0 : sinc * Self.besselI0(8 * sqrt(1 - x * x)) / Self.besselI0(8)
            }
            let sum = row.reduce(0, +)
            row = row.map { $0 / sum }
            for j in 0..<Self.taps { coefficients[(phase - 1) * Self.taps + j] = row[j] }
        }
    }

    deinit {
        release()
        minIndex.deallocate(); minValue.deallocate(); box.deallocate(); coefficients.deallocate()
    }

    private func release() {
        history?.deallocate(); delay?.deallocate(); scratch?.deallocate()
        history = nil; delay = nil; scratch = nil
    }

    private static func besselI0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-12 * sum { term *= (x / (2 * k)) * (x / (2 * k)); sum += term; k += 1 }
        return sum
    }

    var latencySamples: Int { Self.center + lookahead }
    var latencySeconds: TimeInterval { Double(latencySamples) / rate }

    /// Current gain reduction in dB (positive number), peak over the last render block.
    var reduction: Float { Float(bitPattern: reductionBits.load(ordering: .relaxed)) }

    func set(_ settings: LimiterSettings) {
        ceilingBits.store(EQLimits.clamp(settings.ceiling, LimiterSettings.ceilingRange, fallback: -1).bitPattern, ordering: .relaxed)
        releaseBits.store(EQLimits.clamp(settings.release, LimiterSettings.releaseRange, fallback: 120).bitPattern, ordering: .relaxed)
        enabledFlag.store(settings.enabled, ordering: .relaxed)
    }

    /// Non-realtime. Allocates all buffers and resets state.
    func prepare(rate: Double, channels: Int, maxFrames: Int, lookaheadSeconds: Double = 0.0015) {
        release()
        self.rate = EQLimits.rateIsValid(rate) ? rate : 48_000
        self.channels = max(1, channels)
        self.maxFrames = max(1, maxFrames)
        lookahead = min(Self.ring - Self.center - 4, max(1, Int((self.rate * lookaheadSeconds).rounded())))
        history = .allocate(capacity: self.channels * Self.taps); history!.initialize(repeating: 0, count: self.channels * Self.taps)
        delay = .allocate(capacity: self.channels * Self.ring); delay!.initialize(repeating: 0, count: self.channels * Self.ring)
        scratch = .allocate(capacity: self.channels * self.maxFrames); scratch!.initialize(repeating: 0, count: self.channels * self.maxFrames)
        box.initialize(repeating: 1, count: Self.ring)
        head = 0; tail = 0; boxSum = Double(lookahead + 1); gain = 1; previousPeak = 0; n = 0
        reductionBits.store(Float(0).bitPattern, ordering: .relaxed)
    }

    func scratch(_ channel: Int) -> UnsafeMutableRawPointer? {
        guard let scratch, channel < channels else { return nil }
        return UnsafeMutableRawPointer(scratch + channel * maxFrames)
    }

    /// Realtime: no allocation, no locks. Processes `frames` of non-interleaved Float32 in place.
    func process(_ list: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard let history, let delay, frames > 0 else { return }
        let count = min(list.count, channels)
        for ch in 0..<count where list[ch].mData == nil { return }
        func buffer(_ ch: Int) -> UnsafeMutablePointer<Float> { list[ch].mData!.assumingMemoryBound(to: Float.self) }
        let ceiling = pow(10, Double(bitPattern: ceilingBits.load(ordering: .relaxed)) / 20)
        let releaseMs = Double(bitPattern: releaseBits.load(ordering: .relaxed))
        let releaseCoefficient = 1 - exp(-1 / (releaseMs * 0.001 * rate))
        let enabled = enabledFlag.load(ordering: .relaxed)
        let d = lookahead, window = d + 1, mask = Self.mask
        var lowest = gain
        let coef = coefficients
        do {
            for i in 0..<frames {
                var peak = 0.0
                for ch in 0..<count {
                    let x = buffer(ch)[i]
                    let h = history + ch * Self.taps
                    h[n & (Self.taps - 1)] = x.isFinite ? x : 0
                    delay[ch * Self.ring + (n & mask)] = h[n & (Self.taps - 1)]
                    // Interval starting at sample m = n − center, reconstructed at 8×.
                    peak = max(peak, Double(abs(h[(n - Self.center) & (Self.taps - 1)])))
                    for phase in 0..<(Self.phases - 1) {
                        var acc = 0.0
                        let c = coef + phase * Self.taps
                        for j in 0..<Self.taps { acc += c[j] * Double(h[(n - (Self.taps - 1) + j) & (Self.taps - 1)]) }
                        peak = max(peak, abs(acc))
                    }
                }
                let spanning = max(peak, previousPeak)
                previousPeak = peak
                let required = enabled && spanning > ceiling ? ceiling / spanning : 1
                // Sliding minimum over the last D+1 required gains (monotonic deque).
                while tail != head && minValue[(tail - 1) & mask] >= required { tail -= 1 }
                minIndex[tail & mask] = n; minValue[tail & mask] = required; tail += 1
                while minIndex[head & mask] <= n - window { head += 1 }
                let windowMin = minValue[head & mask]
                // Box average of the windowed minimum: smooth attack that lands on time.
                boxSum += windowMin - box[(n - window) & mask]
                box[n & mask] = windowMin
                if n & 4095 == 0 { boxSum = (0..<window).reduce(0) { $0 + box[(n - $1) & mask] } }
                let target = min(1, boxSum / Double(window))
                gain = target < gain ? target : gain + (target - gain) * releaseCoefficient
                lowest = min(lowest, gain)
                let out = Float(gain)
                for ch in 0..<count {
                    buffer(ch)[i] = delay[ch * Self.ring + ((n - Self.center - d) & mask)] * out
                }
                n += 1
            }
        }
        reductionBits.store(Float(-20 * log10(max(1e-6, lowest))).bitPattern, ordering: .relaxed)
    }
}

final class TruePeakLimiterUnit: AUAudioUnit {
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x6f74_706c /* otpl */,
        componentManufacturer: 0x4f72_6274 /* Orbt */, componentFlags: 0, componentFlagsMask: 0)

    /// Registers the in-process component once. Call before instantiating.
    static let registered: Bool = {
        AUAudioUnit.registerSubclass(TruePeakLimiterUnit.self, as: componentDescription, name: "Orbit: True-Peak Limiter", version: 1)
        return true
    }()

    let kernel = TruePeakLimiterKernel()
    private var input: AUAudioUnitBus!
    private var output: AUAudioUnitBus!
    private var inputArray: AUAudioUnitBusArray!
    private var outputArray: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        input = try AUAudioUnitBus(format: format)
        output = try AUAudioUnitBus(format: format)
        inputArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [input])
        outputArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
        maximumFramesToRender = 4_096
    }

    override var inputBusses: AUAudioUnitBusArray { inputArray }
    override var outputBusses: AUAudioUnitBusArray { outputArray }
    override var canProcessInPlace: Bool { true }
    override var latency: TimeInterval { kernel.latencySeconds }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        guard input.format.channelCount == output.format.channelCount else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported)) }
        kernel.prepare(rate: output.format.sampleRate, channels: Int(output.format.channelCount), maxFrames: Int(maximumFramesToRender))
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let kernel = kernel
        return { _, timestamp, frames, _, outputData, _, pullInput in
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            let list = UnsafeMutableAudioBufferListPointer(outputData)
            for i in 0..<list.count where list[i].mData == nil {
                list[i].mData = kernel.scratch(i)
                list[i].mDataByteSize = frames * 4
            }
            var flags = AudioUnitRenderActionFlags()
            let status = pullInput(&flags, timestamp, frames, 0, outputData)
            guard status == noErr else { return status }
            kernel.process(list, frames: Int(frames))
            return noErr
        }
    }
}
