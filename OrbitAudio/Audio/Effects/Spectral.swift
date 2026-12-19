import Accelerate
import Darwin
import Synchronization

/// Stereo streaming weighted overlap-add processor with optional spectral gain masks.
///
/// Uses periodic Hann analysis and synthesis windows normalized by the 4-hop sum of
/// squared windows (`hop = size / 4`) and maintains an exact fixed `size`-sample
/// (`latencyFrames`) delay with zero-padded initial history.
///
/// All buffers and Accelerate FFT state are preallocated in `init?(size:)` and freed
/// in `deinit`. `process(_:_:_:)` performs no heap allocations, locks, array growth,
/// escaping closures, or logging.
public final class SpectralOLA {
    /// Fixed input-to-output streaming latency in sample frames (equals FFT size `N`).
    public let latencyFrames: Int

    private let fftSize: Int
    private let hopSize: Int
    private let halfSize: Int
    private let ringMask: Int
    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup

    private let analysisWindow: UnsafeMutablePointer<Float>
    private let synthesisWindow: UnsafeMutablePointer<Float>

    private let inRingL: UnsafeMutablePointer<Float>
    private let inRingR: UnsafeMutablePointer<Float>
    private let outRingL: UnsafeMutablePointer<Float>
    private let outRingR: UnsafeMutablePointer<Float>

    private let timeWorkL: UnsafeMutablePointer<Float>
    private let timeWorkR: UnsafeMutablePointer<Float>
    private let specRealL: UnsafeMutablePointer<Float>
    private let specImagL: UnsafeMutablePointer<Float>
    private let specRealR: UnsafeMutablePointer<Float>
    private let specImagR: UnsafeMutablePointer<Float>

    private var ringPos: Int = 0
    private var hopFill: Int = 0

    /// Creates a stereo WOLA processor for a power-of-two FFT size in `512...8192`.
    private let reduction: UnsafeMutablePointer<Atomic<UInt32>>
    func reductionDB() -> [Float] { (0..<64).map { Float(bitPattern:reduction[$0].load(ordering:.relaxed)) } }
    private let maskDSP: SpectralMask
    private let resonanceDSP: ResonanceMask
    private let levels: UnsafeMutablePointer<Float>
    var dynamics = SpectralMask.Settings()
    var suppression = ResonanceMask.Settings()
    public init?(size: Int = 2048, rate: Double = 48000) {
        guard size >= 512, size <= 8192, (size & (size - 1)) == 0 else {
            return nil
        }

        guard let m = SpectralMask(size:size, rate:rate, hop:size/4),
              let q = ResonanceMask(size:size, rate:rate) else { return nil }
        maskDSP = m; resonanceDSP = q
        let log2n = vDSP_Length(size.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return nil
        }

        reduction = .allocate(capacity:64)
        for i in 0..<64 { (reduction+i).initialize(to:Atomic(0)) }
        levels = .allocate(capacity: 6 * (size/2 + 1))
        levels.initialize(repeating: -180, count: 6 * (size/2 + 1))
        let hop = size >> 2
        let half = size >> 1
        let mask = size - 1

        self.fftSize = size
        self.hopSize = hop
        self.halfSize = half
        self.ringMask = mask
        self.latencyFrames = size
        self.log2n = log2n
        self.fftSetup = setup

        let analysisWin = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let synthesisWin = UnsafeMutablePointer<Float>.allocate(capacity: size)

        let inL = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let inR = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: size)

        let workL = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let workR = UnsafeMutablePointer<Float>.allocate(capacity: size)
        let realL = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let imagL = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let realR = UnsafeMutablePointer<Float>.allocate(capacity: half)
        let imagR = UnsafeMutablePointer<Float>.allocate(capacity: half)

        analysisWin.initialize(repeating: 0, count: size)
        synthesisWin.initialize(repeating: 0, count: size)
        inL.initialize(repeating: 0, count: size)
        inR.initialize(repeating: 0, count: size)
        outL.initialize(repeating: 0, count: size)
        outR.initialize(repeating: 0, count: size)
        workL.initialize(repeating: 0, count: size)
        workR.initialize(repeating: 0, count: size)
        realL.initialize(repeating: 0, count: half)
        imagL.initialize(repeating: 0, count: half)
        realR.initialize(repeating: 0, count: half)
        imagR.initialize(repeating: 0, count: half)

        // Periodic Hann window: w[n] = 0.5 * (1 - cos(2 * pi * n / N))
        let twoPiOverN = (2.0 * Double.pi) / Double(size)
        for n in 0..<size {
            analysisWin[n] = Float(0.5 * (1.0 - Darwin.cos(twoPiOverN * Double(n))))
        }

        // Normalize synthesis window by the 4-hop sum of squared windows and fold
        // the inverse DFT 1/N scale factor (vDSP forward 2x is removed by 0.5 after FFT).
        let invN = 1.0 / Double(size)
        for n in 0..<size {
            var sumSq = 0.0
            for m in 0..<4 {
                let idx = (n + m * hop) & mask
                let w = Double(analysisWin[idx])
                sumSq += w * w
            }
            synthesisWin[n] = Float((Double(analysisWin[n]) / sumSq) * invN)
        }

        self.analysisWindow = analysisWin
        self.synthesisWindow = synthesisWin
        self.inRingL = inL
        self.inRingR = inR
        self.outRingL = outL
        self.outRingR = outR
        self.timeWorkL = workL
        self.timeWorkR = workR
        self.specRealL = realL
        self.specImagL = imagL
        self.specRealR = realR
        self.specImagR = imagR
    }

    deinit {
        reduction.deinitialize(count:64); reduction.deallocate()
        levels.deallocate()
        vDSP_destroy_fftsetup(fftSetup)
        analysisWindow.deallocate()
        synthesisWindow.deallocate()
        inRingL.deallocate()
        inRingR.deallocate()
        outRingL.deallocate()
        outRingR.deallocate()
        timeWorkL.deallocate()
        timeWorkR.deallocate()
        specRealL.deallocate()
        specImagL.deallocate()
        specRealR.deallocate()
        specImagR.deallocate()
    }

    /// Resets all ring buffers, scratch buffers, and hop alignment to zero-padded initial state.
    public func reset() {
        maskDSP.reset()
        let nLen = vDSP_Length(fftSize)
        let halfLen = vDSP_Length(halfSize)
        vDSP_vclr(inRingL, 1, nLen)
        vDSP_vclr(inRingR, 1, nLen)
        vDSP_vclr(outRingL, 1, nLen)
        vDSP_vclr(outRingR, 1, nLen)
        vDSP_vclr(timeWorkL, 1, nLen)
        vDSP_vclr(timeWorkR, 1, nLen)
        vDSP_vclr(specRealL, 1, halfLen)
        vDSP_vclr(specImagL, 1, halfLen)
        vDSP_vclr(specRealR, 1, halfLen)
        vDSP_vclr(specImagR, 1, halfLen)
        ringPos = 0
        hopFill = 0
    }

    /// Processes `count` stereo sample frames in place with exact `latencyFrames` delay.
    public func process(
        _ left: UnsafeMutablePointer<Float>,
        _ right: UnsafeMutablePointer<Float>,
        _ count: Int
    ) {
        guard count > 0 else { return }

        var offset = 0
        var remaining = count

        while remaining > 0 {
            let untilHop = hopSize - hopFill
            let chunk = remaining < untilHop ? remaining : untilHop
            let pos = ringPos

            // Invariant: hopFill == ringPos % hopSize and fftSize == 4 * hopSize,
            // so pos ..< (pos + chunk) never wraps past fftSize.
            for i in 0..<chunk {
                let ioIndex = offset + i
                let ringIndex = pos + i
                let inL = left[ioIndex]
                let inR = right[ioIndex]
                left[ioIndex] = outRingL[ringIndex]
                right[ioIndex] = outRingR[ringIndex]
                outRingL[ringIndex] = 0
                outRingR[ringIndex] = 0
                inRingL[ringIndex] = inL
                inRingR[ringIndex] = inR
            }

            offset += chunk
            remaining -= chunk
            ringPos = (pos + chunk) & ringMask
            hopFill += chunk

            if hopFill == hopSize {
                hopFill = 0
                processHop()
            }
        }
    }

    @inline(__always)
    private func copyRingToWork(
        _ ring: UnsafeMutablePointer<Float>,
        _ work: UnsafeMutablePointer<Float>
    ) {
        let tail = fftSize - ringPos
        let floatStride = MemoryLayout<Float>.stride
        memcpy(work, ring.advanced(by: ringPos), tail * floatStride)
        if ringPos > 0 {
            memcpy(work.advanced(by: tail), ring, ringPos * floatStride)
        }
    }

    @inline(__always)
    private func overlapAddWorkToRing(
        _ work: UnsafeMutablePointer<Float>,
        _ ring: UnsafeMutablePointer<Float>
    ) {
        let tail = fftSize - ringPos
        let ringTail = ring.advanced(by: ringPos)
        vDSP_vadd(ringTail, 1, work, 1, ringTail, 1, vDSP_Length(tail))
        if ringPos > 0 {
            vDSP_vadd(ring, 1, work.advanced(by: tail), 1, ring, 1, vDSP_Length(ringPos))
        }
    }

    private func processHop() {
        let nLen = vDSP_Length(fftSize)
        let halfLen = vDSP_Length(halfSize)

        // 1. Gather chronological N-sample input frames from history rings.
        copyRingToWork(inRingL, timeWorkL)
        copyRingToWork(inRingR, timeWorkR)

        // 2. Apply periodic Hann analysis window.
        vDSP_vmul(timeWorkL, 1, analysisWindow, 1, timeWorkL, 1, nLen)
        vDSP_vmul(timeWorkR, 1, analysisWindow, 1, timeWorkR, 1, nLen)

        // 3. Pack even/odd real samples into vDSP split-complex format.
        var splitL = DSPSplitComplex(realp: specRealL, imagp: specImagL)
        var splitR = DSPSplitComplex(realp: specRealR, imagp: specImagR)

        timeWorkL.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &splitL, 1, halfLen)
        }
        timeWorkR.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
            vDSP_ctoz(complexPtr, 2, &splitR, 1, halfLen)
        }

        // 4. Forward real FFT. vDSP scales forward real FFT by 2x; scale by 0.5
        //    so spectra at the processing point have standard DFT amplitude.
        vDSP_fft_zrip(fftSetup, &splitL, 1, log2n, FFTDirection(kFFTDirection_Forward))
        vDSP_fft_zrip(fftSetup, &splitR, 1, log2n, FFTDirection(kFFTDirection_Forward))

        var forwardScale: Float = 0.5
        vDSP_vsmul(specRealL, 1, &forwardScale, specRealL, 1, halfLen)
        vDSP_vsmul(specImagL, 1, &forwardScale, specImagL, 1, halfLen)
        vDSP_vsmul(specRealR, 1, &forwardScale, specRealR, 1, halfLen)
        vDSP_vsmul(specImagR, 1, &forwardScale, specImagR, 1, halfLen)

        // 5. Process both stereo spectra together with explicit DC/Nyquist handling.
        processStereoSpectra()

        // 6. Inverse real FFT (produces N * time frame; 1/N is folded into synthesisWindow).
        vDSP_fft_zrip(fftSetup, &splitL, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        vDSP_fft_zrip(fftSetup, &splitR, 1, log2n, FFTDirection(kFFTDirection_Inverse))

        // 7. Unpack split-complex result back to real time-domain frames.
        timeWorkL.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
            vDSP_ztoc(&splitL, 1, complexPtr, 2, halfLen)
        }
        timeWorkR.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
            vDSP_ztoc(&splitR, 1, complexPtr, 2, halfLen)
        }

        // 8. Apply normalized periodic Hann synthesis window (includes 1 / (sum(w^2) * N)).
        vDSP_vmul(timeWorkL, 1, synthesisWindow, 1, timeWorkL, 1, nLen)
        vDSP_vmul(timeWorkR, 1, synthesisWindow, 1, timeWorkR, 1, nLen)

        // 9. Overlap-add synthesized frames into output rings starting at ringPos.
        overlapAddWorkToRing(timeWorkL, outRingL)
        overlapAddWorkToRing(timeWorkR, outRingR)
    }

    @inline(__always)
    private func processStereoSpectra() {
        guard dynamics.enabled || suppression.depthDB > 0 else { return }
        let stride = halfSize + 1
        let l = levels, r = l + stride, linked = r + stride
        let gL = linked + stride, gR = gL + stride, cut = gR + stride
        // Periodic Hann coherent gain = 1/2; forward FFT already divided by two.
        let scale = Float(4) / Float(fftSize)
        for k in 1..<halfSize {
            l[k] = 20 * log10f(max(1e-9, hypotf(specRealL[k], specImagL[k]) * scale))
            r[k] = 20 * log10f(max(1e-9, hypotf(specRealR[k], specImagR[k]) * scale))
            linked[k] = max(l[k], r[k])
        }
        maskDSP.apply(leftDB:l, rightDB:r, gainL:gL, gainR:gR, settings:dynamics)
        resonanceDSP.apply(levelDB:linked, gain:cut, settings:suppression)
        for i in 0..<64 {
            var floor: Float = 1
            for k in max(1,i*halfSize/64)..<max(1,(i+1)*halfSize/64) { floor = min(floor,cut[k]) }
            reduction[i].store((-20*log10f(max(1e-6,floor))).bitPattern,ordering:.relaxed)
        }
        // Packed DC and Nyquist remain untouched.
        for k in 1..<halfSize {
            let a = gL[k] * cut[k], b = gR[k] * cut[k]
            specRealL[k] *= a; specImagL[k] *= a
            specRealR[k] *= b; specImagR[k] *= b
        }
    }
}