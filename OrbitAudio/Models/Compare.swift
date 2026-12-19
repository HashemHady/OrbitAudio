import AVFoundation

struct BlindTrial {
    private var xIsB:Bool
    private(set) var result:Bool?
    init(xIsB:Bool = Bool.random()) { self.xIsB = xIsB }
    func index(_ choice:Int) -> Int { choice == 2 ? (xIsB ? 1:0) : choice }
    mutating func guess(_ b:Bool) { if result == nil { result = b == xIsB } }
}

enum Compare {
    enum Failure:LocalizedError {
        case format, silence, offline
        var errorDescription:String? {
            switch self {
            case .format: return "Choose a stereo file at 44.1 or 48 kHz with at least one second of audio."
            case .silence: return "Cannot match a silent or ungated excerpt."
            case .offline: return "Offline rendering failed. No comparison was loaded."
            }
        }
    }
    static func read(_ url:URL) throws -> AVAudioPCMBuffer {
        let f = try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let format = f.processingFormat
        guard [44100.0,48000.0].contains(format.sampleRate), format.channelCount == 2,
              let b = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(format.sampleRate*10)) else { throw Failure.format }
        try f.read(into:b,frameCount:b.frameCapacity)
        guard Double(b.frameLength)>=format.sampleRate else { throw Failure.format }
        return b
    }
    static func measure(_ b:AVAudioPCMBuffer) throws -> (Double,Double) {
        let meter = Loudness(rate:b.format.sampleRate), p = b.floatChannelData!
        for i in 0..<Int(b.frameLength) {
            guard p[0][i].isFinite,p[1][i].isFinite,abs(p[0][i])<=16,abs(p[1][i])<=16 else { throw Failure.format }
            meter.add(Double(p[0][i]),Double(p[1][i]))
        }
        guard let v = meter.integrated, let peak = meter.truePeak else { throw Failure.silence }
        return (v,peak)
    }
    static func render(_ src:AVAudioPCMBuffer, scene:SceneState) throws -> AVAudioPCMBuffer {
        let s = try Space(rate:src.format.sampleRate,state:scene,preview:src,offline:true)
        defer { s.stop() }
        let skip = s.feed.analyzer.latency+s.limiterKernel.latencySamples
        let out = AVAudioPCMBuffer(pcmFormat:s.stereo,frameCapacity:src.frameLength)!
        out.frameLength = src.frameLength
        let tmp = AVAudioPCMBuffer(pcmFormat:s.stereo,frameCapacity:1024)!
        var offset = -skip
        while offset < Int(out.frameLength) {
            let n = min(1024,Int(out.frameLength)-offset)
            guard try s.engine.renderOffline(AVAudioFrameCount(n),to:tmp) == .success, tmp.frameLength == n else { throw Failure.offline }
            let from = max(0,-offset)
            if from<n {
                for c in 0..<2 { (out.floatChannelData![c]+max(0,offset)).update(from:tmp.floatChannelData![c]+from,count:n-from) }
            }
            offset += n
        }
        return out
    }
    static func pair(_ src:AVAudioPCMBuffer, scene:SceneState) throws -> [AVAudioPCMBuffer] {
        let a = try measure(src), wet = try render(src,scene:scene), b = try measure(wet)
        let target = min(a.0,b.0,a.0-a.1-1,b.0-b.1-1)
        for (buffer,value) in [(src,a.0),(wet,b.0)] {
            let gain = Float(pow(10,(target-value)/20))
            for c in 0..<2 { for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![c][i] *= gain } }
        }
        return [src,wet]
    }
}
