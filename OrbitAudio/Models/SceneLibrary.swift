import Foundation
import CryptoKit

struct SceneNotes: Codable, Equatable {
    var id = UUID(), folder = "", tags = "", notes = "", favorite = false
    var versions = [SceneState]()
}
struct SceneFile: Codable {
    var version = 1
    let scene: SceneState
    enum Part:String, CaseIterable { case full, reverb, eq, image, character }
    enum Problem:LocalizedError {
        case invalid, incompatible
        var errorDescription:String? {
            self == .invalid ? "Invalid or unsupported Orbit scene. Nothing changed." : "Different routing, safety settings or processing types. Use Recall instead."
        }
    }
    static func decode(_ data:Data, into old:SceneState, part:Part) throws -> SceneState {
        struct Header:Decodable { let version:Int, checksum:String }
        struct Packet:Decodable { let payload:Data }
        guard data.count<=8388608 else { throw Problem.invalid }
        let decoder = JSONDecoder(), header = try decoder.decode(Header.self,from:data)
        guard header.version==1 else { throw Problem.invalid }
        let bytes = try decoder.decode(Packet.self,from:data).payload
        guard hash(bytes)==header.checksum else { throw Problem.invalid }
        let file = try decoder.decode(SceneFile.self,from:bytes), x = file.scene
        guard file.version==1, x.eq.dynamicRejection==nil, x.routeError == nil, rooms.indices.contains(x.room),
              (0...100).contains(x.mix), (0...2).contains(x.volume), (-1...1).contains(x.balance),
              LimiterSettings.ceilingRange.contains(x.limiter.ceiling), (0...1).contains(x.roomIR.mix),
              x.roomIR.mix==0 || x.roomIR.asset != nil, [1,2,4].contains(x.color.quality),
              (0...1).contains(x.color.mix), (0...1).contains(x.reflections.mix) else { throw Problem.invalid }
        try x.roomIR.asset?.validate()
        var result = old
        switch part {
        case .full: result = x
        case .eq: result.eq = x.eq
        case .reverb: result.roomIR = x.roomIR; result.room = x.room; result.mix = x.mix; result.reflections = x.reflections
        case .image: result.imaging = x.imaging; result.angle = x.angle; result.elevation = x.elevation; result.spread = x.spread
        case .character: result.color = x.color
        }
        return result
    }
    private static func hash(_ data:Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
    func encode() throws -> Data {
        struct Packet:Encodable { let version:Int, checksum:String, payload:Data }
        let data = try JSONEncoder().encode(self)
        let output = try JSONEncoder().encode(Packet(version:1,checksum:Self.hash(data),payload:data))
        guard try Self.decode(output,into:SceneState(),part:.full)==scene else { throw Problem.invalid }
        return output
    }
    /// Only continuous controls interpolate. Anything left different after normalization must be refused.
    static func morph(_ a:SceneState,_ b:SceneState,_ amount:Double) throws -> SceneState {
        let t = min(1,max(0,amount))
        func lin(_ x:Double,_ y:Double)->Double { x+(y-x)*t }
        func logMix(_ x:Double,_ y:Double)->Double { exp(lin(log(max(1e-10,x)),log(max(1e-10,y)))) }
        func f(_ x:Float,_ y:Float)->Float { Float(lin(Double(x),Double(y))) }
        var z = a, check = a
        guard a.eq.left.expert.count == b.eq.left.expert.count, a.eq.left.basic.count == b.eq.left.basic.count,
              a.eq.left.tenBand.count == b.eq.left.tenBand.count else { throw Problem.incompatible }
        z.eq.left.basic = zip(a.eq.left.basic,b.eq.left.basic).map(lin)
        z.eq.left.tenBand = zip(a.eq.left.tenBand,b.eq.left.tenBand).map(lin)
        z.eq.left.preamp = lin(a.eq.left.preamp,b.eq.left.preamp)
        check.eq.left.basic = b.eq.left.basic; check.eq.left.tenBand = b.eq.left.tenBand; check.eq.left.preamp = b.eq.left.preamp
        for i in a.eq.left.expert.indices {
            let x = a.eq.left.expert[i], y = b.eq.left.expert[i]
            var band = x; band.id = y.id; band.gain = y.gain; band.frequency = y.frequency; band.q = y.q
            check.eq.left.expert[i] = band
            band.id = x.id; band.gain = lin(x.gain,y.gain); band.frequency = logMix(x.frequency,y.frequency); band.q = logMix(x.q,y.q)
            z.eq.left.expert[i] = band
        }
        for k: WritableKeyPath<SceneState,Float> in [\.mix,\.spread,\.angle,\.balance,\.elevation] {
            z[keyPath:k] = f(a[keyPath:k],b[keyPath:k]); check[keyPath:k] = b[keyPath:k]
        }
        for k:WritableKeyPath<SceneState,Double> in [\.eq.intensity,\.color.mix,\.color.drive,\.color.trim,\.reflections.mix,\.imaging.midWidth,\.imaging.bassWidth,\.imaging.highWidth] {
            z[keyPath:k] = lin(a[keyPath:k],b[keyPath:k]); check[keyPath:k] = b[keyPath:k]
        }
        guard check == b else { throw Problem.incompatible }
        return t==0 ? a : t==1 ? b : z
    }
}