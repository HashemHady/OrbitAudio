import AVFoundation
import Synchronization
import Accelerate

let rooms = ["Small room","Medium room","Large room","Medium hall","Large hall","Plate","Medium chamber","Large chamber","Cathedral","Large room II","Medium hall II","Medium hall III","Large hall II"]
struct SceneState: Codable, Equatable {
    var spatial = true, room = 3, mix: Float = 15, angle: Float = 0, spread: Float = 42, elevation: Float = 0
    var volume: Float = 0.75, balance: Float = 0, mono = false
    var roomIR = RoomIR()
    var reflections = Reflections.Settings()
    var color = ToneColor.Settings()
    var quiet = QuietCurve.Settings()
    var imaging = Imaging.Settings()
    var bodyEQ = BodyEQ.Settings()
    var spectral = SpectralMask.Settings()
    var suppression = ResonanceMask.Settings()
    var usesFFT: Bool { spectral.enabled || suppression.depthDB > 0 }
    var eq = EQState()
    var appEQ = [String:EQState]()
    var colorFirst = false
    var routeError:String? {
        guard appEQ.count <= 4 else { return "Use at most four simultaneous app EQs." }
        for (id,eq) in appEQ {
            if id.isEmpty || id == Bundle.main.bundleIdentifier || eq.phase != .minimum || eq.dynamicRejection != nil || eq.bandCapacity>128 || !eq.activeDynamicBands().isEmpty { return "App EQ requires a static minimum-phase preset within 128 sections." }
        }
        return nil
    }
    var levels: [String:Float] = [:]
    var limiter = LimiterSettings()
    init() {}
    /// Tolerates presets saved by older builds: any missing key keeps its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = SceneState.defaults
        spatial = try c.decodeIfPresent(Bool.self, forKey: .spatial) ?? d.spatial
        room = try c.decodeIfPresent(Int.self, forKey: .room) ?? d.room
        mix = try c.decodeIfPresent(Float.self, forKey: .mix) ?? d.mix
        angle = try c.decodeIfPresent(Float.self, forKey: .angle) ?? d.angle
        spread = try c.decodeIfPresent(Float.self, forKey: .spread) ?? d.spread
        elevation = try c.decodeIfPresent(Float.self, forKey: .elevation) ?? d.elevation
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? d.volume
        balance = try c.decodeIfPresent(Float.self, forKey: .balance) ?? d.balance
        mono = try c.decodeIfPresent(Bool.self, forKey: .mono) ?? d.mono
        roomIR = try c.decodeIfPresent(RoomIR.self, forKey:.roomIR) ?? d.roomIR
        reflections = try c.decodeIfPresent(Reflections.Settings.self, forKey:.reflections) ?? d.reflections
        color = try c.decodeIfPresent(ToneColor.Settings.self, forKey:.color) ?? d.color
        quiet = try c.decodeIfPresent(QuietCurve.Settings.self, forKey:.quiet) ?? d.quiet
        imaging = try c.decodeIfPresent(Imaging.Settings.self, forKey:.imaging) ?? d.imaging
        bodyEQ = try c.decodeIfPresent(BodyEQ.Settings.self, forKey:.bodyEQ) ?? d.bodyEQ
        spectral = try c.decodeIfPresent(SpectralMask.Settings.self, forKey:.spectral) ?? d.spectral
        suppression = try c.decodeIfPresent(ResonanceMask.Settings.self, forKey:.suppression) ?? d.suppression
        eq = try c.decodeIfPresent(EQState.self, forKey: .eq) ?? d.eq
        appEQ = try c.decodeIfPresent([String:EQState].self,forKey:.appEQ) ?? [:]
        colorFirst = try c.decodeIfPresent(Bool.self,forKey:.colorFirst) ?? false
        levels = try c.decodeIfPresent([String:Float].self, forKey: .levels) ?? d.levels
        limiter = try c.decodeIfPresent(LimiterSettings.self, forKey: .limiter) ?? d.limiter
    }
    private static let defaults = SceneState()
}
final class Feed {
    let eq: EQProcessor
    /// Present when the EQ runs in linear phase; replaces the biquad cascade for this engine's lifetime.
    let linear: LinearPhaseEQ?
    let dynamics: DynamicEQ
    /// Pre-EQ / post-dynamics taps (render only copies into preallocated rings); see Analyzer.swift.
    let analyzer: Analyzer
    /// T11 momentary audition (solo / sweep / delta / delayed dry). Runs after the dynamics and before mono/fade and the
    /// master limiter, so protection always processes its output. Never part of SceneState or any saved setting.
    let audition: Audition
    let gate = SceneGate()
    let auditionMono = Atomic<Bool>(false)
    private var monoBlend: Float = 0
    let ir: LinearPhaseEQ?, reflections: Reflections, color: ToneColor?, quiet: QuietCurve
    var pendingRoom = Reflections.Settings(), pendingColor = ToneColor.Settings()
    var pendingQuiet = QuietCurve.Settings(), pendingVolume = 1.0
    let factor: Int
    private var colorFirst = false
    var pendingOrder = false
    private func finish(_ l:UnsafeMutablePointer<Float>,_ r:UnsafeMutablePointer<Float>,_ n:Int) {
        if colorFirst { color?.process(l,r,n) }
        imaging.process(l,r,n); ir?.process(l,r,n); reflections.process(l,r,n)
        if !colorFirst { color?.process(l,r,n) }
        quiet.process(l,r,n)
    }
    let imaging: Imaging
    var pendingImage = Imaging.Settings()
    let bodyEQ: BodyEQ
    var pendingBody = BodyEQ.Settings()
    let fft: SpectralOLA?
    // Producer writes only under gate.hold; render copies only during admitted windows.
    var pendingMask = SpectralMask.Settings()
    var pendingCut = ResonanceMask.Settings()
    private func adoptEnhance() {
        guard gate.admitted else { return }
        colorFirst = pendingOrder
        reflections.settings = pendingRoom; color?.settings = pendingColor
        quiet.settings = pendingQuiet; quiet.volume = pendingVolume
        imaging.settings = pendingImage
        bodyEQ.settings = pendingBody
        fft?.dynamics = pendingMask
        fft?.suppression = pendingCut
    }
    /// Test seam, nil in production: called on the render thread inside the adoption window, after the static/FIR part
    /// has processed and before the dynamic part does (the exact spot a producer interleaving used to split a scene).
    var windowHook: (() -> Void)?
    private let sampleRate: Double
    // Master fade (output of the whole feed): producer sets target/frames, render ramps per sample.
    private let fadeTarget = Atomic<UInt32>(Float(1).bitPattern), fadeFrames = Atomic<Int>(480), fadeRequest = Atomic<Int>(0), fadeAck = Atomic<Int>(0)
    private var fadeSeen = 0, fadeGoal = 1.0, fadeGain = 1.0, fadeStep = 0.0
    init(capacity:Int = 64, phase:EQPhase = .minimum, rate:Double = 48_000, dynamicCapacity:Int = DynamicEQ.defaultCapacity, fadeIn:Bool = false, spectralEnabled:Bool = false, impulse:Bool = false, quality:Int = 0, length:Int? = nil) {
        factor = quality
        ir = impulse ? LinearPhaseEQ(phase:.minimum,rate:rate,impulseCapacity:ImpulseAsset.limit) : nil
        reflections = Reflections(rate:rate); quiet = QuietCurve(rate:rate)
        color = quality == 0 ? nil : ToneColor(rate:rate,factor:quality)
        imaging = Imaging(rate:rate)
        bodyEQ = BodyEQ(rate:rate)
        fft = spectralEnabled ? SpectralOLA(rate:rate) : nil
        sampleRate = rate
        dynamics = DynamicEQ(capacity:dynamicCapacity)
        eq = EQProcessor(capacity:capacity)
        linear = phase == .minimum ? nil : LinearPhaseEQ(phase:phase, rate:rate, impulseCapacity:length)
        let added = (ir?.block ?? 0) + (color?.latency ?? 0)
        analyzer = Analyzer(rate: rate, latency: (linear?.latencySamples ?? 0) + (fft?.latencyFrames ?? 0) + added)
        audition = Audition(sampleRate: rate); audition.setLatency((linear?.latencySamples ?? 0) + (fft?.latencyFrames ?? 0) + added)
        dryA.initialize(repeating:0,count:16384); dryB.initialize(repeating:0,count:16384)
        wetPtrs.initialize(repeating:UnsafePointer(a),count:2); dryPtrs.initialize(repeating:UnsafePointer(dryA),count:2); outPtrs.initialize(repeating:a,count:2)
        wetPtrs[1] = UnsafePointer(b); dryPtrs[1] = UnsafePointer(dryB); outPtrs[1] = b
        eq.gate = gate; dynamics.gate = gate; linear?.gate = gate
        dynamics.boundaryDriven = linear != nil       // adopts where the FIR adopts (its internal block boundary), see pull()
        dynamics.maxFadeFrames = linear?.block ?? .max
        if fadeIn { fadeGain = 0; fadeStep = 1 / max(1, rate * 0.010) }
    }
    /// Ramp the feed's output to `level` (0…1) over `milliseconds`, linearly, without clicks. Any thread.
    /// Returns a ticket; `fadeAcknowledged(ticket)` turns true only after the render callback itself has finished
    /// producing the ramp (so it never turns true if callbacks have stopped, e.g. the device is gone).
    @discardableResult
    func fade(to level: Double, milliseconds: Double) -> Int {
        fadeFrames.store(max(1, Int(sampleRate * milliseconds / 1000)), ordering: .relaxed)
        fadeTarget.store(Float(min(1, max(0, level))).bitPattern, ordering: .relaxed)
        return fadeRequest.add(1, ordering: .releasing).newValue
    }
    func fadeAcknowledged(_ ticket: Int) -> Bool { fadeAck.load(ordering: .acquiring) >= ticket }
    // One aggregate tap produces stereo frames. Only the render consumer advances read.
    private let fifo = UnsafeMutablePointer<SIMD2<Float>>.allocate(capacity:65536)
    private let published = Atomic<Int>(0), consumed = Atomic<Int>(0), chunk = Atomic<Int>(512)
    let dropped = Atomic<Int>(0)
    private var read = 0, ready = false
    private let peakBits = Atomic<UInt32>(0), edges = Atomic<Int>(0), received = Atomic<Int>(0)
    var captureStats: (Float,Int,Int) {
        let n = received.load(ordering:.acquiring)
        return (Float(bitPattern:peakBits.load(ordering:.relaxed)),edges.load(ordering:.relaxed),n)
    }
    private let a = UnsafeMutablePointer<Float>.allocate(capacity:16384), b = UnsafeMutablePointer<Float>.allocate(capacity:16384)
    var last = -Double.infinity, demo: AVAudioPCMBuffer?, cursor = 0, mono = false
    var captured: Float = 0
    var crossings = 0, frames = 0, previous: Float = 0
    // Dry (pre-EQ) copy and channel pointer tables for the audition, allocated once; pull() never exceeds 16384 frames.
    private let dryA = UnsafeMutablePointer<Float>.allocate(capacity:16384), dryB = UnsafeMutablePointer<Float>.allocate(capacity:16384)
    private let wetPtrs = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity:2), dryPtrs = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity:2), outPtrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity:2)
    deinit { fifo.deallocate(); a.deallocate(); b.deallocate(); dryA.deallocate(); dryB.deallocate(); wetPtrs.deallocate(); dryPtrs.deallocate(); outPtrs.deallocate() }
    func push(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n:Int) {
        guard n > 0 else { return }
        let end = published.load(ordering:.relaxed)
        guard n <= 65536 - (end-consumed.load(ordering:.acquiring)) else {
            dropped.add(n,ordering:.relaxed); return
        }
        for i in 0..<n {
            fifo[(end+i)&65535] = .init(l[i],r[i])
            captured = max(captured,abs(l[i]),abs(r[i]))
            if (previous < 0) != (l[i] < 0), abs(l[i]) > 0.002 { crossings += 1 }
            previous = l[i]
        }
        frames += n
        peakBits.store(captured.bitPattern,ordering:.relaxed); edges.store(crossings,ordering:.relaxed)
        received.store(frames,ordering:.releasing); chunk.store(n,ordering:.relaxed)
        published.store(end+n,ordering:.releasing)
    }
    func pull(_ t: Double, _ n:Int, _ channel:Int, _ out:UnsafeMutablePointer<Float>) {
        guard n <= 16384 else { out.update(repeating:0,count:n); return }
        if last != t {
            last = t
            if fadeRequest.load(ordering: .acquiring) != fadeSeen {
                fadeSeen = fadeRequest.load(ordering: .acquiring)
                fadeGoal = Double(Float(bitPattern: fadeTarget.load(ordering: .relaxed)))
                fadeStep = (fadeGoal - fadeGain) / Double(max(1, fadeFrames.load(ordering: .relaxed)))
            }
            if let d = demo, let p = d.floatChannelData, d.frameLength > 0 {
                for i in 0..<n { a[i] = p[0][cursor]; b[i] = p[1][cursor]; cursor = (cursor+1) % Int(d.frameLength) }
            } else {
                let end = published.load(ordering:.acquiring), block = max(n,chunk.load(ordering:.relaxed))
                if end-read > max(block*4,4096) { read = end-min(block*2,65536) }
                if end-read >= max(n*2,1024) { ready = true }
                for i in 0..<n {
                    if read == end { ready = false }
                    let v = ready ? fifo[read & 65535] : .zero
                    if ready { read += 1 }; a[i] = v.x; b[i] = v.y
                }
                consumed.store(read,ordering:.releasing)
            }
            analyzer.writePre(a, b, n)                    // before EQ
            dryA.update(from:a,count:n); dryB.update(from:b,count:n)
            // Every adoption point is one gate window: the FIR, the static biquads and the dynamic EQ take the same
            // decision, and the producer cannot begin publishing a new scene while the window is open.
            if let linear {
                // Split at the FIR's own block boundaries: the FIR adopts a pending filter exactly when it completes a
                // block, so the dynamic EQ adopts the same scene at that very sample, independent of callback sizes.
                var done = 0
                while done < n {
                    let seg = min(n - done, linear.framesToBoundary)
                    gate.openWindow()
                    linear.process(a + done, b + done, seg)
                    windowHook?()                         // tests only: where a producer could interleave
                    dynamics.process(a + done, b + done, seg)
                    if linear.framesToBoundary == linear.block { dynamics.adoptAtBoundary() }
                    bodyEQ.process(a+done,b+done,seg)
                    fft?.process(a+done,b+done,seg)
                    finish(a+done,b+done,seg)
                    if linear.framesToBoundary == linear.block { adoptEnhance() }
                    gate.closeWindow()
                    done += seg
                }
            } else {
                gate.openWindow()
                eq.process(a,b,n)
                windowHook?()
                dynamics.process(a,b,n)
                adoptEnhance()
                gate.closeWindow()
            }
            if linear == nil { bodyEQ.process(a,b,n); fft?.process(a,b,n); finish(a,b,n) }
            analyzer.writePost(a, b, n)                   // after dynamics, before mono/fade
            audition.process(wet:wetPtrs, dry:dryPtrs, out:UnsafePointer(outPtrs), channels:2, frames:n)   // upstream of mono/fade and the limiter
            let target: Float = auditionMono.load(ordering:.relaxed) ? 1 : 0
            if mono || target > 0 || monoBlend > 0 {
                for i in 0..<n {
                    monoBlend += max(-1/128,min(1/128,target-monoBlend))
                    let mid = (a[i]+b[i])*0.5
                    if mono || monoBlend == 1 { a[i] = mid; b[i] = mid }
                    else { a[i] += (mid-a[i])*monoBlend; b[i] += (mid-b[i])*monoBlend }
                }
            }
            if fadeGain != 1 || fadeStep != 0 {
                for i in 0..<n {
                    let g = Float(fadeGain); a[i] *= g; b[i] *= g
                    if fadeGain != fadeGoal { fadeGain += fadeStep; if (fadeStep > 0 && fadeGain >= fadeGoal) || (fadeStep < 0 && fadeGain <= fadeGoal) { fadeGain = fadeGoal; fadeStep = 0 } }
                }
            }
            if fadeGain == fadeGoal, fadeAck.load(ordering: .relaxed) != fadeSeen { fadeAck.store(fadeSeen, ordering: .releasing) }
        }
        out.update(from:channel == 0 ? a : b,count:n)
    }
}
/// Waits for a feed's fade-out to be acknowledged by the render callback, with a hard bound: if the callbacks have
/// stopped (device removed, engine not running) it gives up after `timeout` and reports `false`. Scheduler and clock
/// are injectable so the bound is testable without a device.
final class FadeWait {
    static func run(feed: Feed, to level: Double = 0, milliseconds: Double = 15, timeout: Double = 0.25, settle: Double = 0.010,
                    isRunning: @escaping () -> Bool, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
                    after: @escaping (Double, @escaping () -> Void) -> Void = { d, f in DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: f) },
                    done: @escaping (Bool) -> Void) {
        let ticket = feed.fade(to: level, milliseconds: milliseconds)
        let deadline = now() + milliseconds / 1000 + timeout
        func poll() {
            if feed.fadeAcknowledged(ticket) { after(settle) { done(true) } }
            else if !isRunning() || now() >= deadline { done(false) }
            else { after(0.003, poll) }
        }
        poll()
    }
}
final class Spectrum {
    let levels = LevelTap()
    private let leftPeak = Atomic<UInt32>(0), rightPeak = Atomic<UInt32>(0)
    var consolePeaks: (Float,Float) {
        (Float(bitPattern:leftPeak.load(ordering:.relaxed)),Float(bitPattern:rightPeak.load(ordering:.relaxed)))
    }
    private let x = UnsafeMutablePointer<Atomic<UInt32>>.allocate(capacity:2048)
    private let pos = Atomic<Int>(0)
    let setup = vDSP_create_fftsetup(11,FFTRadix(kFFTRadix2))!
    init() { for k in 0..<2048 { (x+k).initialize(to:Atomic(0)) } }
    deinit { x.deinitialize(count:2048); x.deallocate(); vDSP_destroy_fftsetup(setup) }
    func add(_ buf:AVAudioPCMBuffer) {
        guard let data = buf.floatChannelData, !buf.format.isInterleaved else { return }
        let l = data[0], r = data[Int(buf.format.channelCount)-1], n = Int(buf.frameLength)
        levels.write(l,r,n)
        if n > 0 {
            var a:Float = 0, b:Float = 0
            vDSP_maxmgv(l,1,&a,vDSP_Length(n)); vDSP_maxmgv(r,1,&b,vDSP_Length(n))
            leftPeak.store(a.bitPattern,ordering:.relaxed); rightPeak.store(b.bitPattern,ordering:.relaxed)
        }
        var p = pos.load(ordering:.relaxed)
        for i in 0..<n { x[p].store(((l[i]+r[i])*0.5).bitPattern,ordering:.relaxed); p = (p+1)&2047 }
        pos.store(p,ordering:.releasing)
    }
    func values(_ rate:Double)->[Float] {
        let p = pos.load(ordering:.acquiring)
        var re = (0..<2048).map { Float(bitPattern:x[(p+$0)&2047].load(ordering:.relaxed)) }
        var im = [Float](repeating:0,count:2048), w = im
        vDSP_hann_window(&w,2048,Int32(vDSP_HANN_NORM)); vDSP_vmul(re,1,w,1,&re,1,2048)
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            var c = DSPSplitComplex(realp:r.baseAddress!,imagp:i.baseAddress!); vDSP_fft_zip(setup,&c,1,11,FFTDirection(FFT_FORWARD))
        }}
        return (0..<56).map { j in
            func bin(_ k:Int)->Int { min(1023,max(1,Int(30*pow(650,Double(k)/56)*2048/rate))) }
            var peak:Float = 0
            for i in bin(j)...bin(j+1) { peak = max(peak,hypotf(re[i],im[i])) }
            return min(1,max(0,(20*log10f(peak/512+0.00001)+78)/78))
        }
    }
}
final class Space {
    let engine = AVAudioEngine(), env = AVAudioEnvironmentNode(), verb = AVAudioUnitReverb(), gain = AVAudioMixerNode(), feed: Feed, meter = Spectrum()
    var analyzer: Analyzer { feed.analyzer }
    let stereo:AVAudioFormat, sources:[AVAudioSourceNode]
    let limiterKernel: TruePeakLimiterKernel
    var selected = -1
    init(rate:Double, state:SceneState, preview:AVAudioPCMBuffer? = nil, offline:Bool = false) throws {
        if let reason = state.eq.dynamicRejection { throw NSError(domain:"Orbit",code:2,userInfo:[NSLocalizedDescriptionKey:reason]) }
        stereo = AVAudioFormat(standardFormatWithSampleRate:rate,channels:2)!
        let mono = AVAudioFormat(standardFormatWithSampleRate:rate,channels:1)!
        feed = Feed(capacity: 2 * state.eq.bandCapacity, phase: state.eq.phase, rate: rate, dynamicCapacity: max(DynamicEQ.defaultCapacity, DynamicEQ.requiredCapacity(state.eq, rate: rate)), fadeIn: !offline, spectralEnabled: state.usesFFT, impulse:state.roomIR.active, quality:state.color.factor,length:state.eq.effectiveLength(rate))
        let input = feed; input.demo = preview; input.mono = state.mono
        sources = (0...1).map { ch in AVAudioSourceNode(format:mono) { _, ts, frames, list in
            guard let p = list.pointee.mBuffers.mData else { return -50 }
            input.pull(ts.pointee.mSampleTime,Int(frames),ch,p.assumingMemoryBound(to:Float.self)); return noErr
        }}
        if offline { try engine.enableManualRenderingMode(.offline,format:stereo,maximumFrameCount:1024) }
        engine.attach(env); engine.attach(verb); engine.attach(gain)
        env.outputType = .headphones
        for (i,s) in sources.enumerated() {
            engine.attach(s); engine.connect(s,to:env,fromBus:0,toBus:AVAudioNodeBus(i),format:mono)
        }
        engine.connect(env,to:verb,format:stereo); engine.connect(verb,to:gain,format:stereo)
        _ = TruePeakLimiterUnit.registered
        let limiter = AVAudioUnitEffect(audioComponentDescription:TruePeakLimiterUnit.componentDescription)
        guard let unit = limiter.auAudioUnit as? TruePeakLimiterUnit else { throw NSError(domain:"Orbit",code:1,userInfo:[NSLocalizedDescriptionKey:"The true-peak limiter could not be created."]) }
        limiterKernel = unit.kernel
        engine.attach(limiter); engine.connect(gain,to:limiter,format:stereo); engine.connect(limiter,to:engine.mainMixerNode,format:stereo)
        if !offline { engine.mainMixerNode.installTap(onBus:0,bufferSize:1024,format:nil) { [meter] buf,_ in meter.add(buf) } }
        engine.prepare()
        guard apply(state) else { throw NSError(domain: "Orbit", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not prepare all EQ bands."]) }
        try engine.start()
        if !offline { analyzer.start() }
    }
    private var lastEQ: EQState?
    private var lastIR: RoomIR?
    private func stageEnhancements(_ st:SceneState) {
        feed.pendingOrder = st.colorFirst
        feed.pendingRoom = st.reflections; feed.pendingColor = st.color
        feed.pendingVolume = Double(st.volume); feed.pendingQuiet = st.quiet
    }
    /// How long `apply` waits for an open render window before giving up (tests shorten it).
    var holdTimeout = 0.25
    /// False when the dynamic bands do not fit this engine, or the scene gate could not be taken within `holdTimeout`
    /// (render window stuck open): nothing of the EQ is changed (previous sound kept) and the caller rejects the edit.
    @discardableResult
    func apply(_ st: SceneState) -> Bool {
        guard st.eq.effectiveLength(stereo.sampleRate) == (feed.linear?.taps ?? 0) else { return false }
        guard st.usesFFT == (feed.fft != nil) else { return false }
        guard st.roomIR.active == (feed.ir != nil), st.color.factor == feed.factor else { return false }
        var impulse: [[Float]]?
        if st.roomIR.active && st.roomIR != lastIR {
            guard let h = try? st.roomIR.filters(rate:stereo.sampleRate) else { return false }; impulse = h
        }
        if st.eq != lastEQ {
            guard st.eq.dynamicRejection == nil else { return false }
            // All slow design (static FIRs, dynamic coefficient tables) runs before the hold; the render thread keeps the
            // previous scene meanwhile. The hold covers only the copy-and-exchange of already prepared parts.
            let firs = feed.linear?.design(st.eq,rate:stereo.sampleRate)
            let prepared = feed.dynamics.prepare(st.eq,rate:stereo.sampleRate)
            guard case .success(let dyn) = prepared else { return false }
            // Static, linear-phase and dynamic parts are adopted together at one block boundary. If the gate cannot be
            // taken, publish no part at all (a partial scene would split static and dynamic) and keep lastEQ.
            guard feed.gate.hold(timeout: holdTimeout) else { return false }
            defer { feed.gate.release() }
            stageEnhancements(st)
            feed.pendingImage = st.imaging
            feed.pendingBody = st.bodyEQ
            feed.pendingMask = st.spectral; feed.pendingCut = st.suppression
            lastEQ = st.eq
            feed.dynamics.publish(dyn)
            if let linear = feed.linear { if let firs { linear.publish(firs) } } else { feed.eq.update(st.eq,rate:stereo.sampleRate) }
        } else if feed.pendingOrder != st.colorFirst || feed.pendingRoom != st.reflections || feed.pendingQuiet != st.quiet || feed.pendingVolume != Double(st.volume) || feed.pendingColor != st.color || feed.pendingImage != st.imaging || feed.pendingBody != st.bodyEQ || feed.pendingMask != st.spectral || feed.pendingCut != st.suppression {
            guard feed.gate.hold(timeout: holdTimeout) else { return false }
            stageEnhancements(st)
            feed.pendingImage = st.imaging
            feed.pendingBody = st.bodyEQ
            feed.pendingMask = st.spectral; feed.pendingCut = st.suppression
            feed.gate.release()
        }
        if let impulse { feed.ir?.publish(impulse); lastIR = st.roomIR }
        if selected != st.room { selected = st.room; verb.loadFactoryPreset(AVAudioUnitReverbPreset(rawValue:st.room) ?? .mediumHall) }
        verb.wetDryMix = st.spatial ? st.mix : 0
        for (j,s) in sources.enumerated() {
            let side: Float = j == 0 ? -1 : 1
            let angle = (st.angle + side*st.spread)*Float.pi/180, up = st.elevation*Float.pi/180
            s.renderingAlgorithm = st.spatial ? .HRTFHQ : .equalPowerPanning
            s.position = st.spatial ? .init(x:sin(angle)*cos(up),y:sin(up),z: -cos(angle)*cos(up)) : .init(x:side,y:0,z:0)
        }
        gain.pan = st.balance; gain.outputVolume = st.volume
        limiterKernel.set(st.limiter)
        return true
    }
    func stop() { analyzer.stop(); feed.audition.reset(); engine.stop() }
}
func previewSound(rate: Double) -> AVAudioPCMBuffer {
    let fmt = AVAudioFormat(standardFormatWithSampleRate:rate,channels:2)!, n = Int(rate*8)
    let b = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:AVAudioFrameCount(n))!; b.frameLength = b.frameCapacity
    let notes = [220.0,329.63,440,554.37,659.25,554.37,440,329.63,196,293.66,392,493.88,587.33,493.88,392,293.66]
    for i in 0..<n {
        let time = Double(i)/rate, beat = Int(time*2), t = time-Double(beat)/2, phase = notes[beat]*t*2*Double.pi
        let sample = Float(0.13*min(1,t*120)*exp(-10*t)*(sin(phase)+0.34*sin(phase*2.01)+0.16*sin(phase*4.05)))
        b.floatChannelData![0][i] = beat%2 == 0 ? sample : 0; b.floatChannelData![1][i] = beat%2 == 1 ? sample : 0
    }; return b
}