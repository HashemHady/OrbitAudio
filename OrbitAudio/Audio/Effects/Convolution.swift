import AVFoundation
import CryptoKit

/// Canonical content is embedded in the scene. No external paths are needed for recall.
struct ImpulseAsset: Codable, Equatable {
    let id: String, rate: Double, channels: [[Float]]
    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "Use a non-silent mono/stereo IR or one FIR tap per line (up to 65,536 frames at playback rate)." }
    }
    static let limit = 65536
    static func digest(_ x:[[Float]], _ rate:Double) -> String {
        var h = SHA256()
        withUnsafeBytes(of:rate) { h.update(bufferPointer:$0) }
        for c in x { c.withUnsafeBytes { h.update(bufferPointer:$0) } }
        return h.finalize().map { String(format:"%02x",$0) }.joined()
    }
    init(_ samples:[[Float]], rate:Double) throws {
        self.rate = rate; channels = samples; id = Self.digest(samples,rate)
        try validate()
    }
    func validate() throws {
        guard (8000...384000).contains(rate), (1...2).contains(channels.count),
              (1...Self.limit).contains(channels[0].count),
              channels.allSatisfy({ $0.count == channels[0].count && $0.allSatisfy { $0.isFinite && abs($0)<=16 } }),
              channels.contains(where: { $0.contains { $0 != 0 } }), id == Self.digest(channels,rate) else { throw Failure.invalid }
    }
    static func load(_ url:URL, rate:Double) throws -> Self {
        guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 8388608 else { throw Failure.invalid }
        if ["txt","fir"].contains(url.pathExtension.lowercased()) {
            let x = try String(contentsOf:url,encoding:.utf8).split(whereSeparator:{$0.isWhitespace}).map { t -> Float in
                guard let f = Float(t) else { throw Failure.invalid }; return f
            }
            return try Self([x],rate:rate)
        }
        let file = try AVAudioFile(forReading:url,commonFormat:.pcmFormatFloat32,interleaved:false)
        let fmt = file.processingFormat
        guard (1...2).contains(fmt.channelCount), file.length>0, file.length<=Self.limit,
              let b = AVAudioPCMBuffer(pcmFormat:fmt,frameCapacity:AVAudioFrameCount(file.length)) else { throw Failure.invalid }
        try file.read(into:b)
        guard b.frameLength == file.length, let data = b.floatChannelData else { throw Failure.invalid }
        return try Self((0..<Int(fmt.channelCount)).map { Array(UnsafeBufferPointer(start:data[$0],count:Int(b.frameLength))) },rate:fmt.sampleRate)
    }
    func render(at hz:Double) throws -> [[Float]] {
        try validate()
        guard (8000...384000).contains(hz) else { throw Failure.invalid }
        if rate == hz { return channels }
        let n = Int(ceil(Double(channels[0].count)*hz/rate))
        guard n <= Self.limit else { throw Failure.invalid }
        // Windowed sinc, normalized for impulse area rather than waveform amplitude.
        let cutoff = min(1,hz/rate), radius = Int(ceil(24/cutoff))
        return channels.map { x in (0..<n).map { k -> Float in
            let t = Double(k)*rate/hz
            var y = 0.0
            for j in max(0,Int(t)-radius)..<min(x.count,Int(t)+radius+1) {
                let u = t-Double(j), a = Double.pi*u*cutoff
                let sinc = abs(a)<1e-10 ? 1 : sin(a)/a
                y += Double(x[j])*sinc*(0.5+0.5*cos(.pi*u/Double(radius)))
            }
            return Float(y*cutoff*rate/hz)
        } }
    }
    var peak: Float { channels.reduce(Float.zero) { max($0,$1.map(abs).max() ?? 0) } }
}

struct RoomIR: Codable, Equatable {
    var asset: ImpulseAsset?
    var mix = 0.0, trim = -6.0
    var active: Bool { asset != nil && mix > 0 }
    func filters(rate: Double) throws -> [[Float]] {
        guard let asset, (0...1).contains(mix), (-48...6).contains(trim) else { throw ImpulseAsset.Failure.invalid }
        let gain = Float(mix*pow(10,trim/20))
        return try asset.render(at:rate).map { channel in
            var result = channel.map { $0*gain }; result[0] += Float(1-mix); return result
        }
    }
}
