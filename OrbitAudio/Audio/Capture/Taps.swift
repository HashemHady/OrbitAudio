import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Capture only. Start the caller's AVAudioEngine on the current default output (with a
/// silent ring input) first, so HAL can identify and exclude this process. When stopped,
/// `rate` reports the default output's nominal rate, or zero if it cannot be read.
/// The host needs NSAudioCaptureUsageDescription and system audio recording permission.
/// A route, rate or stream-format change stops capture; the host must flush its ring and
/// restart playback/capture on the new route; there is no interruption callback. This class never changes the default or
/// hardware rate. The render callback must not call any instance method or retain pointers.
@available(macOS 26.0, *)
final class Taps {
    typealias Receive = (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let unknown = AudioObjectID(kAudioObjectUnknown)
    private static let defaultOutput = kAudioHardwarePropertyDefaultOutputDevice
    private static let nominalRate = kAudioDevicePropertyNominalSampleRate
    private static let input = kAudioObjectPropertyScopeInput
    private static let outputScope = kAudioObjectPropertyScopeOutput
    private let control = DispatchQueue(label: "OrbitAudio.Taps.control")
    private var volumes: [String: Float] = [:]
    private var routes = [String:EQState]()
    // Configure while stopped. Active route changes use Studio’s faded rebuild.
    func configure(_ state:SceneState) throws {
        try control.sync {
            guard session == nil, state.routeError == nil else { throw Failure("Invalid app EQ or capture still active.") }
            routes = state.appEQ
        }
    }
    private var session: Session?

    init() {}
    deinit { session?.close(on: control) }

    var rate: Double {
        control.sync {
            session?.rate ?? ((try? Self.deviceRate(Self.defaultDevice())) ?? 0)
        }
    }

    static func output() -> String {
        guard let id = try? defaultDevice() else { return "No default output" }
        return (try? string(id, kAudioObjectPropertyName)) ?? "Unknown output"
    }

    /// Bundle identifiers of HAL-connected processes, not a list of installed apps.
    /// A helper with a different bundle ID is a separate source; unbundled audio is global.
    var isActive: Bool { control.sync { session != nil } }

    static func playing() -> [String] {
        let playing = processes().filter { item in
            item.value != Bundle.main.bundleIdentifier &&
            (try? scalar(item.key, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) == 1
        }
        return Set(playing.values).sorted()
    }

    /// Names of devices that expose output streams (virtual eqMac suffix stripped so one physical device has one name).
    static func outputDevices() -> [String] {
        guard let all = try? ids(system, kAudioHardwarePropertyDevices) else { return [] }
        let names = all.compactMap { id -> String? in
            guard let streams = try? ids(id, kAudioDevicePropertyStreams, outputScope), !streams.isEmpty else { return nil }
            return try? string(id, kAudioObjectPropertyName)
        }
        return Array(Set(names.map(normalized))).sorted()
    }

    static func normalized(_ name: String) -> String {
        name.replacingOccurrences(of: " (eqMac)", with: "").trimmingCharacters(in: .whitespaces)
    }

    static func apps() -> [String] {
        Array(Set(processes().values)).filter { $0 != Bundle.main.bundleIdentifier }.sorted()
    }

    func start(receive: @escaping (UnsafePointer<Float>, UnsafePointer<Float>, Int) -> Void) throws {
        try control.sync {
            guard session == nil else { throw Failure("Capture is already running.") }
            session = try open(receive: receive, volumes: volumes)
        }
    }

    func stop() { control.sync { close() } }

    /// Replaces all selected bundle IDs. Gains are finite nonnegative linear multipliers
    /// (0 = mute, 1 = unity); the sum is not clipped or limited. Changing just the gains
    /// is real-time safe. Changing the keys stops and rebuilds the graph, leaving capture
    /// stopped on failure. The previous selection is retained on failure.
    func setVolumes(_ gains: [String: Float]) throws {
        try control.sync {
            var volumes = gains
            for id in routes.keys where volumes[id] == nil { volumes[id] = 1 }
            let ownBundle = Bundle.main.bundleIdentifier
            guard volumes.allSatisfy({ !$0.key.isEmpty && $0.key != ownBundle &&
                $0.value.isFinite && $0.value >= 0 }) else {
                throw Failure("Enter nonnegative finite gains for nonempty bundle IDs other than OrbitAudio.")
            }
            if let active = session {
                if active.bundles == volumes.keys.sorted() {
                    for (bundle, source) in zip(active.bundles, active.sources.dropFirst()) {
                        source.gain.store(volumes[bundle]!, ordering: .relaxed)
                    }
                } else {
                    let receive = active.receive
                    close()
                    session = try open(receive: receive, volumes: volumes)
                }
            }
            self.volumes = volumes
        }
    }

    private func close() {
        session?.close(on: control)
        session = nil
    }

    private func open(receive: @escaping Receive, volumes: [String: Float]) throws -> Session {
        let output = try Self.defaultDevice()
        let uid = try Self.string(output, kAudioDevicePropertyDeviceUID)
        let name = (try? Self.string(output, kAudioObjectPropertyName)) ?? ""
        let maker = (try? Self.string(output, kAudioObjectPropertyManufacturer)) ?? ""
        let driver = (try? Self.scalar(output, kAudioObjectPropertyOwner, initial: Self.unknown)) ?? Self.unknown
        let driverID = (try? Self.string(driver, kAudioPlugInPropertyBundleID)) ?? ""
        if [uid, name, maker, driverID].contains(where: { $0.lowercased().contains("eqmac") }) {
            throw Failure("eqMac is the active default output. Quit eqMac first, then restart capture.")
        }
        let transport = try Self.scalar(output, kAudioDevicePropertyTransportType, initial: UInt32(0))
        guard transport != kAudioDeviceTransportTypeVirtual else {
            throw Failure("Select a hardware default output. Virtual outputs can cause feedback.")
        }
        // A Multi-Output Device (stacked aggregate) is allowed when every member is real hardware. The tap stays
        // bound to the default device that Orbit plays into, while the private capture aggregate is clocked by the
        // first member, because an aggregate cannot contain another aggregate.
        var clockUID = uid
        var clock = output
        if transport == kAudioDeviceTransportTypeAggregate {
            let members = try Self.members(output)
            guard !members.isEmpty else { throw Failure("This Multi-Output Device has no members.") }
            for member in members {
                guard let id = try? Self.deviceID(forUID: member) else { throw Failure("A Multi-Output member is not connected: \(member)") }
                let t = try Self.scalar(id, kAudioDevicePropertyTransportType, initial: UInt32(0))
                let n = (try? Self.string(id, kAudioObjectPropertyName)) ?? ""
                guard t != kAudioDeviceTransportTypeVirtual, t != kAudioDeviceTransportTypeAggregate, !n.lowercased().contains("eqmac") else {
                    throw Failure("The Multi-Output Device contains a virtual device (\(n)). Use hardware members only.")
                }
            }
            clockUID = members[0]
            clock = try Self.deviceID(forUID: clockUID)
        }
        let rate = try Self.deviceRate(output)
        let ownProcess = try Self.ownProcess()
        let processBundles = Self.processes(excluding: ownProcess)
        let bundles = volumes.keys.sorted()
        let selected = Set(bundles)
        let ownBundle = Bundle.main.bundleIdentifier
        let exclude = processBundles.compactMap { id, bundle in
            selected.contains(bundle) || bundle == ownBundle ? id : nil
        }
        let global = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess] + exclude)
        global.bundleIDs = bundles + (ownBundle.map { [$0] } ?? [])
        let descriptions = [global] + bundles.map { bundle -> CATapDescription in
            let ids = processBundles.compactMap { $0.value == bundle ? $0.key : nil }
            let tap = CATapDescription(stereoMixdownOfProcesses: ids)
            tap.bundleIDs = [bundle]
            return tap
        }
        let active = Session(rate: rate, bundles: bundles, receive: receive)
        var ready = false
        defer { if !ready { active.close(on: control) } }

        var tapUIDs: [String] = []
        for (index, description) in descriptions.enumerated() {
            description.name = index == 0 ? "OrbitAudio Global" : "OrbitAudio \(bundles[index - 1])"
            description.isPrivate = true
            description.isProcessRestoreEnabled = true
            description.muteBehavior = .mutedWhenTapped
            // Bind to the same output as the playback engine; don't capture another route.
            description.deviceUID = uid
            var id = Self.unknown
            try Self.check(AudioHardwareCreateProcessTap(description, &id), "Create \(description.name) tap")
            active.taps.append(id)
            tapUIDs.append(try Self.string(id, kAudioTapPropertyUID))
        }
        let tapList: [[String: Any]] = tapUIDs.map {
            [kAudioSubTapUIDKey: $0, kAudioSubTapDriftCompensationKey: true]
        }
        let spec: [String: Any] = [
            kAudioAggregateDeviceNameKey: "OrbitAudio Capture",
            kAudioAggregateDeviceUIDKey: "OrbitAudio.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: clockUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clockUID]],
            kAudioAggregateDeviceTapListKey: tapList,
            kAudioAggregateDeviceTapAutoStartKey: false
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(spec as CFDictionary, &active.aggregate),
                       "Create private capture aggregate")
        let aggregate = active.aggregate
        guard try Self.deviceRate(aggregate) == rate else {
            throw Failure("The capture aggregate did not adopt the hardware sample rate.")
        }

        let aggregateInputs = try Self.streams(aggregate, Self.input)
        let hardwareInputs = try Self.streams(clock, Self.input)
        let aggregateOutputs = try Self.streams(aggregate, Self.outputScope)
        let tapStreams = Array(aggregateInputs.dropFirst(hardwareInputs.count))
        // HAL presents subdevice inputs followed by one stereo stream per tap, in tap-list
        // order. Reject unexpected layouts rather than ever mixing a hardware input or
        // applying a gain to an unrecognized stream.
        guard tapStreams.count == tapUIDs.count,
              try Self.tapList(aggregate) == tapUIDs else {
            throw Failure("Unexpected capture aggregate tap layout.")
        }
        let hardwareLayout = try Self.bufferChannels(clock, Self.input)
        let channels = try Self.bufferChannels(aggregate, Self.input)
        guard channels.starts(with: hardwareLayout) else {
            throw Failure("Unexpected capture aggregate hardware input layout.")
        }
        var next = hardwareLayout.count
        for (index, stream) in tapStreams.enumerated() {
            let format = try Self.scalar(stream, kAudioStreamPropertyVirtualFormat,
                                         initial: AudioStreamBasicDescription())
            let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let expected: [UInt32] = planar ? [1, 1] : [2]
            let stride: UInt32 = planar ? 4 : 8
            let required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
            guard format.mChannelsPerFrame == 2,
                  format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
                  format.mFormatFlags & required == required,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == kAudioFormatFlagsNativeEndian,
                  format.mBytesPerFrame == stride, format.mFramesPerPacket == 1,
                  format.mBytesPerPacket == stride,
                  channels.dropFirst(next).starts(with: expected) else {
                throw Failure("Capture requires native Float32 stereo at the hardware rate. (rate \(format.mSampleRate) vs \(rate), channels \(format.mChannelsPerFrame), bits \(format.mBitsPerChannel), flags \(format.mFormatFlags), bytes/frame \(format.mBytesPerFrame), buffers \(channels.dropFirst(next).prefix(3).map { String($0) }.joined(separator: ",")), hw inputs \(hardwareLayout.count))")
            }
            let gain: Float = index == 0 ? 1 : volumes[bundles[index - 1]]!
            let source = Source(buffer:next,planar:planar,gain:gain)
            if index > 0, let eq = routes[bundles[index-1]] {
                let processor = EQProcessor(capacity:max(64,eq.bandCapacity*2))
                processor.update(eq,rate:rate); source.eq = processor
            }
            active.sources.append(source)
            next += expected.count
        }
        guard next == channels.count else { throw Failure("Unexpected extra aggregate input buffers.") }
        let mixer = Mixer(sources: active.sources, bufferCount: next,
                          firstTapBuffer: hardwareLayout.count, receive: receive)
        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&active.io, aggregate, nil) {
            _, inputData, _, _, _ in
            // Core Audio zeroes the output buffers; no audio is written by this IOProc.
            mixer.render(inputData)
        }, "Create capture IOProc")
        guard let io = active.io else { throw Failure("Core Audio returned no capture IOProc.") }
        if !hardwareInputs.isEmpty {
            try Self.setUsage(aggregate, Self.input, io, count: aggregateInputs.count,
                              enabledFrom: hardwareInputs.count)
        }
        if !aggregateOutputs.isEmpty {
            try Self.setUsage(aggregate, Self.outputScope, io, count: aggregateOutputs.count,
                              enabledFrom: aggregateOutputs.count)
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self, weak active] _, _ in
            guard let self, let active, self.session === active else { return }
            self.close()
        }
        try active.watch(Self.system, Self.address(Self.defaultOutput), on: control, listener)
        try active.watch(output, Self.address(Self.nominalRate), on: control, listener)
        try active.watch(aggregate, Self.address(Self.nominalRate), on: control, listener)
        try active.watch(aggregate, Self.address(kAudioDevicePropertyStreams, Self.input), on: control, listener)
        for stream in tapStreams {
            try active.watch(stream, Self.address(kAudioStreamPropertyVirtualFormat), on: control, listener)
        }
        guard try Self.defaultDevice() == output, try Self.deviceRate(output) == rate,
              try Self.deviceRate(aggregate) == rate else {
            throw Failure("The default output or sample rate changed during capture setup. Restart capture.")
        }
        try Self.check(AudioDeviceStart(aggregate, io), "Start capture (check System Audio Recording permission)")
        active.started = true
        ready = true
        return active
    }

    private final class Session {
        let rate: Double
        let bundles: [String]
        let receive: Receive
        var sources: [Source] = []
        var aggregate = Taps.unknown
        var taps: [AudioObjectID] = []
        var io: AudioDeviceIOProcID?
        var started = false
        var watches: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

        init(rate: Double, bundles: [String], receive: @escaping Receive) {
            self.rate = rate
            self.bundles = bundles
            self.receive = receive
        }

        func watch(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress,
                   on queue: DispatchQueue, _ listener: @escaping AudioObjectPropertyListenerBlock) throws {
            var address = address
            try Taps.check(AudioObjectAddPropertyListenerBlock(id, &address, queue, listener),
                           "Watch capture route or format")
            watches.append((id, address, listener))
        }

        func close(on queue: DispatchQueue) {
            if let io {
                if started { _ = AudioDeviceStop(aggregate, io) }
                _ = AudioDeviceDestroyIOProcID(aggregate, io)
                self.io = nil
            }
            for (id, var address, listener) in watches {
                _ = AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener)
            }
            watches.removeAll()
            if aggregate != Taps.unknown {
                _ = AudioHardwareDestroyAggregateDevice(aggregate)
                aggregate = Taps.unknown
            }
            for tap in taps.reversed() { _ = AudioHardwareDestroyProcessTap(tap) }
            taps.removeAll()
            started = false
        }
    }

    final class Source {
        let buffer: Int
        let planar: Bool
        var eq:EQProcessor?
        let gain: Atomic<Float>
        init(buffer: Int, planar: Bool, gain: Float) {
            self.buffer = buffer
            self.planar = planar
            self.gain = Atomic(gain)
        }
    }

    final class Mixer {
        private static let capacity = 1024
        private let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        private let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        private let scratch = UnsafeMutablePointer<Float>.allocate(capacity:2048)
        private let sources: [Source]
        private let bufferCount: Int
        private let firstTapBuffer: Int
        private let receive: Receive

        init(sources: [Source], bufferCount: Int, firstTapBuffer: Int, receive: @escaping Receive) {
            self.sources = sources
            self.bufferCount = bufferCount
            self.firstTapBuffer = firstTapBuffer
            self.receive = receive
            left.initialize(repeating: 0, count: Self.capacity)
            right.initialize(repeating: 0, count: Self.capacity)
        }

        deinit {
            scratch.deallocate()
            left.deinitialize(count: Self.capacity)
            right.deinitialize(count: Self.capacity)
            left.deallocate()
            right.deallocate()
        }

        func render(_ input: UnsafePointer<AudioBufferList>) {
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count == bufferCount else { return }
            // Disabled hardware inputs must never carry samples into this IOProc.
            for index in 0..<firstTapBuffer where buffers[index].mData != nil { return }
            var frames = 0
            for source in sources {
                let a = buffers[source.buffer]
                let stride = source.planar ? 4 : 8
                guard a.mNumberChannels == (source.planar ? 1 : 2),
                      Int(a.mDataByteSize) % stride == 0 else { return }
                if source.planar {
                    let b = buffers[source.buffer + 1]
                    guard b.mNumberChannels == 1, b.mDataByteSize == a.mDataByteSize else { return }
                }
                let count = Int(a.mDataByteSize) / stride
                if count == 0 { continue }
                guard frames == 0 || count == frames else { return }
                frames = count
            }
            var offset = 0
            while offset < frames {
                let count = min(Self.capacity, frames - offset)
                left.update(repeating: 0, count: count)
                right.update(repeating: 0, count: count)
                for source in sources {
                    let a = buffers[source.buffer]
                    guard a.mDataByteSize != 0, let data = a.mData else { continue }
                    let g = source.gain.load(ordering: .relaxed)
                    guard g != 0 else { continue }
                    let l = data.assumingMemoryBound(to: Float.self)
                    if let eq = source.eq {
                        let x = scratch, y = scratch+Self.capacity
                        if source.planar {
                            guard let ptr = buffers[source.buffer+1].mData else { continue }
                            x.update(from:l+offset,count:count); y.update(from:ptr.assumingMemoryBound(to:Float.self)+offset,count:count)
                        } else {
                            for i in 0..<count { let j = 2*(offset+i); x[i] = l[j]; y[i] = l[j+1] }
                        }
                        eq.process(x,y,count)
                        for i in 0..<count { left[i] += x[i]*g; right[i] += y[i]*g }
                        continue
                    }
                    if source.planar {
                        guard let dataR = buffers[source.buffer + 1].mData else { continue }
                        let r = dataR.assumingMemoryBound(to: Float.self)
                        for i in 0..<count {
                            left[i] += l[offset + i] * g
                            right[i] += r[offset + i] * g
                        }
                    } else {
                        for i in 0..<count {
                            let j = 2 * (offset + i)
                            left[i] += l[j] * g
                            right[i] += l[j + 1] * g
                        }
                    }
                }
                receive(UnsafePointer(left), UnsafePointer(right), count)
                offset += count
            }
        }
    }

    private struct Failure: LocalizedError {
        var errorDescription: String? { message }
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw Failure("\(operation) failed (Core Audio status \(status)).") }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func scalar<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                  initial: T) throws -> T {
        var a = address(selector)
        var value = initial
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        try withUnsafeMutableBytes(of: &value) { storage in
            try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, storage.baseAddress!), "Read HAL property \(selector)")
        }
        guard size == expected else { throw Failure("Unexpected size for HAL property \(selector).") }
        return value
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        let result = try scalar(id, selector, initial: Optional<Unmanaged<CFString>>.none)
        guard let result else { throw Failure("HAL provided no string for property \(selector).") }
        return result.takeRetainedValue() as String
    }

    private static func tapList(_ id: AudioObjectID) throws -> [String] {
        let result = try scalar(id, kAudioAggregateDevicePropertyTapList, initial: Optional<Unmanaged<CFArray>>.none)
        guard let values = result?.takeRetainedValue() as? [String] else {
            throw Failure("HAL provided no aggregate tap list.")
        }
        return values
    }

    private static func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
        var a = address(selector, scope)
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
        try check(AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size), "Size HAL object list \(selector)")
        guard size.isMultiple(of: stride) else { throw Failure("Invalid HAL object list size.") }
        if size == 0 { return [] }
        var values = [AudioObjectID](repeating: unknown, count: Int(size / stride))
        let capacity = size
        try values.withUnsafeMutableBytes { storage in
            try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, storage.baseAddress!), "Read HAL object list \(selector)")
        }
        guard size <= capacity, size.isMultiple(of: stride) else { throw Failure("HAL object list changed size.") }
        return Array(values.prefix(Int(size / stride)))
    }

    private static func streams(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) throws -> [AudioObjectID] {
        try ids(id, kAudioDevicePropertyStreams, scope)
    }

    private static func bufferChannels(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) throws -> [UInt32] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size), "Size HAL stream configuration")
        if size == 0 { return [] }
        let capacity = size
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try check(AudioObjectGetPropertyData(id, &a, 0, nil, &size, storage), "Read HAL stream configuration")
        let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
        guard size <= capacity, Int(size) >= offset else { throw Failure("Invalid HAL stream configuration.") }
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        guard Int(list.pointee.mNumberBuffers) <= (Int(size) - offset) / MemoryLayout<AudioBuffer>.stride else {
            throw Failure("Invalid HAL stream configuration buffer count.")
        }
        return UnsafeMutableAudioBufferListPointer(list).map(\.mNumberChannels)
    }

    private static func setUsage(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope, _ io: AudioDeviceIOProcID,
                                 count: Int, enabledFrom: Int) throws {
        var a = address(kAudioDevicePropertyIOProcStreamUsage, scope)
        let header = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = header + count * MemoryLayout<UInt32>.stride
        let storage = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.storeBytes(of: unsafeBitCast(io, to: UnsafeRawPointer.self), as: UnsafeRawPointer.self)
        storage.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mNumberStreams)!, as: UInt32.self)
        for i in 0..<count {
            storage.storeBytes(of: UInt32(i >= enabledFrom ? 1 : 0), toByteOffset: header + i * MemoryLayout<UInt32>.stride, as: UInt32.self)
        }
        try check(AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(size), storage), "Disable hardware streams for capture IOProc")
    }

    private static func members(_ id: AudioObjectID) throws -> [String] {
        let result = try scalar(id, kAudioAggregateDevicePropertyFullSubDeviceList, initial: Optional<Unmanaged<CFArray>>.none)
        return (result?.takeRetainedValue() as? [String]) ?? []
    }

    private static func deviceID(forUID uid: String) throws -> AudioObjectID {
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cf = uid as CFString
        var id = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try withUnsafeMutablePointer(to: &cf) { q in
            try check(AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<CFString>.size), q, &size, &id), "Find device \(uid)")
        }
        guard id != unknown else { throw Failure("Device not found: \(uid)") }
        return id
    }

    private static func defaultDevice() throws -> AudioObjectID {
        let id = try scalar(system, defaultOutput, initial: unknown)
        guard id != unknown else { throw Failure("No default audio output is available.") }
        return id
    }

    private static func deviceRate(_ id: AudioObjectID) throws -> Double {
        let value = try scalar(id, nominalRate, initial: Double(0))
        guard value.isFinite, value > 0 else { throw Failure("The audio output has no valid sample rate.") }
        return value
    }

    private static func ownProcess() throws -> AudioObjectID {
        var pid = getpid()
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var id = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &id)
        guard status == noErr, id != unknown, size == MemoryLayout<AudioObjectID>.size else {
            throw Failure("Cannot exclude OrbitAudio from its own tap. Start its playback engine first, then retry capture.")
        }
        return id
    }

    private static func processes(excluding ownProcess: AudioObjectID? = nil) -> [AudioObjectID: String] {
        guard let ids = try? ids(system, kAudioHardwarePropertyProcessObjectList) else { return [:] }
        var result: [AudioObjectID: String] = [:]
        for id in ids where id != ownProcess {
            if let pid = try? scalar(id, kAudioProcessPropertyPID, initial: pid_t(0)), pid == getpid() { continue }
            if let bundle = try? string(id, kAudioProcessPropertyBundleID), !bundle.isEmpty { result[id] = bundle }
        }
        return result
    }
}