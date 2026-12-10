import AudioToolbox
import CoreAudio
import Foundation

protocol HALBackend: Sendable {
    func has(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool
    func settable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool
    func dataSize(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> (OSStatus, UInt32)
    func get(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: inout UInt32, _ data: UnsafeMutableRawPointer) -> OSStatus
    func set(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: UInt32, _ data: UnsafeRawPointer) -> OSStatus
}

struct LiveHALBackend: HALBackend {
    func has(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr; return AudioObjectHasProperty(id, &a)
    }
    func settable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr, ok = DarwinBoolean(false)
        return AudioObjectHasProperty(id, &a) && AudioObjectIsPropertySettable(id, &a, &ok) == noErr && ok.boolValue
    }
    func dataSize(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> (OSStatus, UInt32) {
        var a = addr, s: UInt32 = 0
        return (AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s), s)
    }
    func get(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: inout UInt32, _ data: UnsafeMutableRawPointer) -> OSStatus {
        var a = addr; return AudioObjectGetPropertyData(id, &a, 0, nil, &size, data)
    }
    func set(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: UInt32, _ data: UnsafeRawPointer) -> OSStatus {
        var a = addr; return AudioObjectSetPropertyData(id, &a, 0, nil, size, data)
    }
}

struct CoreAudioSystem: Sendable {
    static let live = CoreAudioSystem(hal: LiveHALBackend())
    let hal: any HALBackend

    private static let main = kAudioObjectPropertyElementMain
    private static let sys = AudioObjectID(kAudioObjectSystemObject)
    private static let global = kAudioObjectPropertyScopeGlobal
    private static let outScope = kAudioDevicePropertyScopeOutput
    private static let inScope = kAudioDevicePropertyScopeInput

    private func addr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    }

    func defaultOutputDevice() -> AudioDeviceID { read(kAudioHardwarePropertyDefaultOutputDevice, objectID: Self.sys, checkExists: false) ?? AudioDeviceID(kAudioObjectUnknown) }
    func defaultInputDevice() -> AudioDeviceID { read(kAudioHardwarePropertyDefaultInputDevice, objectID: Self.sys, checkExists: false) ?? AudioDeviceID(kAudioObjectUnknown) }

    func setDefaultOutput(_ id: AudioDeviceID) {
        guard write(kAudioHardwarePropertyDefaultOutputDevice, value: id, objectID: Self.sys, label: "set default output") else { return }
        let canSys = read(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, scope: Self.outScope, objectID: id)
            ?? read(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, objectID: id) ?? UInt32(1)
        if canSys != 0 { _ = write(kAudioHardwarePropertyDefaultSystemOutputDevice, value: id, objectID: Self.sys, label: "set system output") }
    }

    func setDefaultInput(_ id: AudioDeviceID) {
        _ = write(kAudioHardwarePropertyDefaultInputDevice, value: id, objectID: Self.sys, label: "set default input")
    }

    func deviceUID(_ id: AudioDeviceID) -> String {
        id == kAudioObjectUnknown ? "" : (readString(kAudioDevicePropertyDeviceUID, objectID: id) ?? "")
    }

    func devices(direction: AudioDirection) -> [AudioDevice] {
        let cur = direction == .output ? defaultOutputDevice() : defaultInputDevice()
        let listed = allDeviceIDs().compactMap { makeDevice($0, direction: direction, currentDefault: cur) }
        return Self.disambiguate(Self.sortDevices(listed))
    }

    func outputControls(deviceID id: AudioDeviceID) -> (volume: Float?, volumeWritable: Bool, balance: Float?, balanceWritable: Bool, muted: Bool, muteWritable: Bool) {
        guard id != kAudioObjectUnknown else { return (nil, false, nil, false, false, false) }
        let vb = volumeBinding(id, Self.outScope), bb = balanceBinding(id, Self.outScope, vb), m = muteState(id, Self.outScope)
        return (readVolume(id, Self.outScope, vb), vb.writable, readBalance(id, Self.outScope, bb), bb.writable, m.value, m.writable)
    }

    func inputControls(deviceID id: AudioDeviceID) -> (volume: Float?, volumeWritable: Bool) {
        guard id != kAudioObjectUnknown else { return (nil, false) }
        let vb = volumeBinding(id, Self.inScope)
        return (readVolume(id, Self.inScope, vb), vb.writable)
    }

    func setOutputVolume(_ volume: Float, balance: Float, deviceID: AudioDeviceID) { setVolume(volume, balance: balance, scope: Self.outScope, deviceID: deviceID) }
    func setInputVolume(_ volume: Float, deviceID: AudioDeviceID) { setVolume(volume, balance: nil, scope: Self.inScope, deviceID: deviceID) }

    func setBalance(_ pan: Float, deviceID id: AudioDeviceID) {
        guard id != kAudioObjectUnknown else { return }
        let vb = volumeBinding(id, Self.outScope), bb = balanceBinding(id, Self.outScope, vb)
        guard bb.writable else { return }
        switch bb.kind {
        case .virtualMain: _ = write(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: Self.outScope, value: Float32(clampUnit(pan)), objectID: id, label: "set balance")
        case .stereoPan: _ = write(kAudioDevicePropertyStereoPan, scope: Self.outScope, value: Float32(clampUnit(pan)), objectID: id, label: "set balance")
        case .channels(let l, let r):
            let g = StereoMix.channelGains(volume: readVolume(id, Self.outScope, vb) ?? 1, pan: pan)
            _ = write(kAudioDevicePropertyVolumeScalar, scope: Self.outScope, element: l, value: Float32(clampUnit(g.left)), objectID: id, label: "set balance")
            _ = write(kAudioDevicePropertyVolumeScalar, scope: Self.outScope, element: r, value: Float32(clampUnit(g.right)), objectID: id, label: "set balance")
        case .none: break
        }
    }

    func setOutputMuted(_ muted: Bool, deviceID id: AudioDeviceID) {
        guard id != kAudioObjectUnknown else { return }
        let state = muteState(id, Self.outScope)
        guard state.writable else { return }
        let v: UInt32 = muted ? 1 : 0
        for el in state.elements { _ = write(kAudioDevicePropertyMute, scope: Self.outScope, element: el, value: v, objectID: id, label: "set mute") }
    }

    func observationTokens(outputs: [AudioDevice], inputs: [AudioDevice], defaultOutput: AudioDeviceID, defaultInput: AudioDeviceID) -> Set<AudioPropertyToken> {
        var tokens = Set([kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice].map {
            AudioPropertyToken(objectID: Self.sys, selector: $0, scope: Self.global, element: Self.main)
        })
        for (list, scope) in [(outputs, Self.outScope), (inputs, Self.inScope)] {
            for d in list {
                tokens.insert(AudioPropertyToken(objectID: d.id, selector: kAudioObjectPropertyName, scope: Self.global, element: Self.main))
                consider(d.id, kAudioDevicePropertyDataSource, scope, Self.main, &tokens)
            }
        }
        if defaultOutput != kAudioObjectUnknown { controlTokens(defaultOutput, Self.outScope, &tokens) }
        if defaultInput != kAudioObjectUnknown { controlTokens(defaultInput, Self.inScope, &tokens) }
        return tokens
    }

    static func disambiguate(_ devices: [AudioDevice]) -> [AudioDevice] {
        let counts = Dictionary(devices.map { ($0.name, 1) }, uniquingKeysWith: +)
        let labeled = devices.map { d in counts[d.name, default: 0] > 1 ? AudioDevice(id: d.id, name: "\(d.name) (\(TransportInfo.label(d.transport)))", transport: d.transport) : d }
        let finalCounts = Dictionary(labeled.map { ($0.name, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return labeled.map { d in
            guard finalCounts[d.name, default: 0] > 1 else { return d }
            let n = seen[d.name, default: 0] + 1; seen[d.name] = n
            return AudioDevice(id: d.id, name: "\(d.name) #\(n)", transport: d.transport)
        }
    }

    private func setVolume(_ volume: Float, balance: Float?, scope: AudioObjectPropertyScope, deviceID id: AudioDeviceID) {
        guard id != kAudioObjectUnknown else { return }
        let vb = volumeBinding(id, scope)
        guard vb.writable else { return }
        let v = Float32(clampUnit(volume))
        switch vb.kind {
        case .virtualMain: _ = write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope, value: v, objectID: id, label: "set volume")
        case .masterScalar: _ = write(kAudioDevicePropertyVolumeScalar, scope: scope, value: v, objectID: id, label: "set volume")
        case .stereo(let l, let r):
            let g = balance.map { StereoMix.channelGains(volume: v, pan: $0) } ?? (left: v, right: v)
            _ = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, value: Float32(clampUnit(g.left)), objectID: id, label: "set volume")
            _ = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, value: Float32(clampUnit(g.right)), objectID: id, label: "set volume")
        case .mono(let el): _ = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: el, value: v, objectID: id, label: "set volume")
        case .none: break
        }
    }

    private func makeDevice(_ id: AudioDeviceID, direction: AudioDirection, currentDefault: AudioDeviceID) -> AudioDevice? {
        let (st, sz) = hal.dataSize(id, addr(kAudioDevicePropertyStreams, direction.scope))
        guard st == noErr, Int(sz) / MemoryLayout<AudioStreamID>.size > 0 else { return nil }
        let transport: UInt32 = read(kAudioDevicePropertyTransportType, objectID: id) ?? 0
        if id != currentDefault || currentDefault == kAudioObjectUnknown {
            let hidden = (read(kAudioDevicePropertyIsHidden, objectID: id) ?? UInt32(0)) != 0
            let sub = AudioClassID(read(kAudioObjectPropertyClass, objectID: id) ?? UInt32(0)) == kAudioSubDeviceClassID
            let alive = (read(kAudioDevicePropertyDeviceIsAlive, objectID: id) ?? UInt32(1)) != 0
            let canDef = (read(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: direction.scope, objectID: id) ?? UInt32(1)) != 0
            if hidden || sub || transport == kAudioDeviceTransportTypeAutoAggregate || !alive || !canDef { return nil }
        }
        let name = readString(kAudioObjectPropertyName, objectID: id).flatMap { $0.isEmpty ? nil : $0 }
            ?? readString(kAudioDevicePropertyDeviceUID, objectID: id).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown device"
        return AudioDevice(id: id, name: name, transport: transport)
    }

    private static func sortDevices(_ devices: [AudioDevice]) -> [AudioDevice] {
        devices.sorted { a, b in
            let ab = a.transport == kAudioDeviceTransportTypeBuiltIn, bb = b.transport == kAudioDeviceTransportTypeBuiltIn
            if ab != bb { return ab }
            let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            return cmp == .orderedSame ? a.id < b.id : cmp == .orderedAscending
        }
    }

    private func allDeviceIDs() -> [AudioDeviceID] {
        let a = addr(kAudioHardwarePropertyDevices)
        let (st, size) = hal.dataSize(Self.sys, a)
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        guard st == noErr, count > 0, count <= 512 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let rc = ids.withUnsafeMutableBufferPointer { buf -> OSStatus in
            guard let base = buf.baseAddress else { return kAudioHardwareBadPropertySizeError }
            var s = size; return hal.get(Self.sys, a, &s, base)
        }
        if rc != noErr { NSLog("%@", "AudioBar: read devices failed (\(rc))"); return [] }
        return ids
    }

    private enum VolumeKind { case virtualMain, masterScalar, stereo(AudioObjectPropertyElement, AudioObjectPropertyElement), mono(AudioObjectPropertyElement), none }
    private struct VolumeBinding { var kind: VolumeKind; var writable: Bool }
    private enum BalanceKind { case virtualMain, stereoPan, channels(AudioObjectPropertyElement, AudioObjectPropertyElement), none }
    private struct BalanceBinding { var kind: BalanceKind; var writable: Bool }

    private func volumeBinding(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> VolumeBinding {
        let virt = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope)
        if hal.has(id, virt) { return VolumeBinding(kind: .virtualMain, writable: hal.settable(id, virt)) }
        let mast = addr(kAudioDevicePropertyVolumeScalar, scope)
        if hal.has(id, mast) { return VolumeBinding(kind: .masterScalar, writable: hal.settable(id, mast)) }
        let ch = scalarChannels(id, scope)
        if ch.count >= 2 {
            let w = hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, ch[0])) || hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, ch[1]))
            return VolumeBinding(kind: .stereo(ch[0], ch[1]), writable: w)
        }
        if let only = ch.first { return VolumeBinding(kind: .mono(only), writable: hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, only))) }
        return VolumeBinding(kind: .none, writable: false)
    }

    private func balanceBinding(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ vb: VolumeBinding) -> BalanceBinding {
        guard scope == Self.outScope else { return BalanceBinding(kind: .none, writable: false) }
        let virt = addr(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope)
        if hal.has(id, virt) { return BalanceBinding(kind: .virtualMain, writable: hal.settable(id, virt)) }
        let pan = addr(kAudioDevicePropertyStereoPan, scope)
        if hal.has(id, pan) { return BalanceBinding(kind: .stereoPan, writable: hal.settable(id, pan)) }
        if case .stereo(let l, let r) = vb.kind { return BalanceBinding(kind: .channels(l, r), writable: vb.writable) }
        return BalanceBinding(kind: .none, writable: false)
    }

    private func readVolume(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ b: VolumeBinding) -> Float? {
        switch b.kind {
        case .virtualMain: return read(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope, objectID: id)
        case .masterScalar: return read(kAudioDevicePropertyVolumeScalar, scope: scope, objectID: id)
        case .stereo(let l, let r):
            guard let lv: Float32 = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, objectID: id),
                  let rv: Float32 = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, objectID: id) else { return nil }
            return StereoMix.volumeAndPan(left: lv, right: rv).volume
        case .mono(let el): return read(kAudioDevicePropertyVolumeScalar, scope: scope, element: el, objectID: id)
        case .none: return nil
        }
    }

    private func readBalance(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ b: BalanceBinding) -> Float? {
        switch b.kind {
        case .virtualMain: return (read(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: scope, objectID: id) as Float32?).map(clampUnit)
        case .stereoPan: return (read(kAudioDevicePropertyStereoPan, scope: scope, objectID: id) as Float32?).map(clampUnit)
        case .channels(let l, let r):
            guard let lv: Float32 = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, objectID: id),
                  let rv: Float32 = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, objectID: id) else { return nil }
            return StereoMix.volumeAndPan(left: lv, right: rv).pan
        case .none: return nil
        }
    }

    private func muteState(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> (value: Bool, writable: Bool, elements: [AudioObjectPropertyElement]) {
        let p = preferredStereoChannels(id, scope)
        var seen = Set<AudioObjectPropertyElement>()
        let els = [Self.main, p.0, p.1, 1, 2].filter { seen.insert($0).inserted && hal.has(id, addr(kAudioDevicePropertyMute, scope, $0)) }
        guard let first = els.first else { return (false, false, []) }
        let used = first == Self.main ? [Self.main] : els
        let val = used.contains { (read(kAudioDevicePropertyMute, scope: scope, element: $0, objectID: id) ?? UInt32(0)) != 0 }
        let w = used.contains { hal.settable(id, addr(kAudioDevicePropertyMute, scope, $0)) }
        return (val, w, used)
    }

    private func scalarChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [AudioObjectPropertyElement] {
        let p = preferredStereoChannels(id, scope)
        var seen = Set<AudioObjectPropertyElement>()
        return [p.0, p.1, 1, 2].filter { $0 != Self.main && seen.insert($0).inserted && hal.has(id, addr(kAudioDevicePropertyVolumeScalar, scope, $0)) }
    }

    private func preferredStereoChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> (AudioObjectPropertyElement, AudioObjectPropertyElement) {
        let a = addr(kAudioDevicePropertyPreferredChannelsForStereo, scope)
        guard hal.has(id, a) else { return (1, 2) }
        var ch = (AudioObjectPropertyElement(0), AudioObjectPropertyElement(0))
        var size = UInt32(MemoryLayout<(AudioObjectPropertyElement, AudioObjectPropertyElement)>.size)
        let st = withUnsafeMutablePointer(to: &ch) { hal.get(id, a, &size, UnsafeMutableRawPointer($0)) }
        return st == noErr && ch.0 != 0 && ch.1 != 0 ? ch : (1, 2)
    }

    private func controlTokens(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ tokens: inout Set<AudioPropertyToken>) {
        var sels = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        if scope == Self.outScope { sels += [kAudioHardwareServiceDeviceProperty_VirtualMainBalance, kAudioDevicePropertyStereoPan] }
        for s in sels { consider(id, s, scope, Self.main, &tokens) }
        for el in Set(scalarChannels(id, scope)).union([1, 2]) {
            consider(id, kAudioDevicePropertyVolumeScalar, scope, el, &tokens)
            consider(id, kAudioDevicePropertyMute, scope, el, &tokens)
        }
    }

    private func consider(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ el: AudioObjectPropertyElement, _ tokens: inout Set<AudioPropertyToken>) {
        if hal.has(id, addr(sel, scope, el)) { tokens.insert(AudioPropertyToken(objectID: id, selector: sel, scope: scope, element: el)) }
    }

    private func read<T>(_ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, objectID: AudioObjectID, checkExists: Bool = true) -> T? {
        let a = addr(sel, scope, element)
        if checkExists && !hal.has(objectID, a) { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let buf = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { buf.deallocate() }
        return hal.get(objectID, a, &size, buf) == noErr ? buf.pointee : nil
    }

    private func write<T>(_ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, value: T, objectID: AudioObjectID, label: String) -> Bool {
        var stored = value
        let st = withUnsafePointer(to: &stored) { hal.set(objectID, addr(sel, scope, element), UInt32(MemoryLayout<T>.size), $0) }
        if st != noErr { NSLog("%@", "AudioBar: \(label) failed (\(st))") }
        return st == noErr
    }

    private func readString(_ sel: AudioObjectPropertySelector, objectID: AudioObjectID) -> String? {
        let a = addr(sel)
        guard hal.has(objectID, a) else { return nil }
        var unmanaged: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = withUnsafeMutablePointer(to: &unmanaged) { hal.get(objectID, a, &size, UnsafeMutableRawPointer($0)) }
        guard st == noErr, let unmanaged else { return nil }
        return (unmanaged.takeRetainedValue() as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
