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
        var a = addr
        return AudioObjectHasProperty(id, &a)
    }

    func settable(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> Bool {
        var a = addr
        var ok = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(id, &a, &ok) == noErr && ok.boolValue
    }

    func dataSize(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress) -> (OSStatus, UInt32) {
        var a = addr
        var s: UInt32 = 0
        return (AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s), s)
    }

    func get(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: inout UInt32, _ data: UnsafeMutableRawPointer) -> OSStatus {
        var a = addr
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, data)
    }

    func set(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ size: UInt32, _ data: UnsafeRawPointer) -> OSStatus {
        var a = addr
        return AudioObjectSetPropertyData(id, &a, 0, nil, size, data)
    }
}

private enum VolumeKind: Sendable, Equatable {
    case virtualMain
    case masterScalar
    case stereo(AudioObjectPropertyElement, AudioObjectPropertyElement)
    case mono(AudioObjectPropertyElement)
    case none
}

private struct VolumeBinding: Sendable {
    var kind: VolumeKind
    var writable: Bool
}

private enum BalanceKind: Sendable, Equatable {
    case virtualMain
    case stereoPan
    case channels(AudioObjectPropertyElement, AudioObjectPropertyElement)
    case none
}

private struct BalanceBinding: Sendable {
    var kind: BalanceKind
    var writable: Bool
}

private struct MuteBinding: Sendable {
    var writable: Bool
    var elements: [AudioObjectPropertyElement]
}

private struct ControlKey: Hashable, Sendable {
    var deviceID: AudioDeviceID
    var scope: AudioObjectPropertyScope
}

private struct CachedControls: Sendable {
    var volume: VolumeBinding
    var balance: BalanceBinding
    var mute: MuteBinding
}

private final class ControlCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ControlKey: CachedControls] = [:]

    func get(_ key: ControlKey) -> CachedControls? {
        lock.withLock { entries[key] }
    }

    func set(_ key: ControlKey, _ value: CachedControls) {
        lock.withLock { entries[key] = value }
    }

    func invalidate(deviceID: AudioDeviceID? = nil) {
        lock.withLock {
            if let id = deviceID {
                entries = entries.filter { $0.key.deviceID != id }
            } else {
                entries.removeAll()
            }
        }
    }
}

struct CoreAudioSystem: Sendable {
    static let live = CoreAudioSystem(hal: LiveHALBackend())
    let hal: any HALBackend
    private let cache = ControlCache()

    private static let main = kAudioObjectPropertyElementMain
    private static let sys = AudioObjectID(kAudioObjectSystemObject)
    private static let global = kAudioObjectPropertyScopeGlobal
    private static let outScope = kAudioDevicePropertyScopeOutput
    private static let inScope = kAudioDevicePropertyScopeInput

    init(hal: any HALBackend) {
        self.hal = hal
    }

    func invalidateControlCache(deviceID: AudioDeviceID? = nil) {
        cache.invalidate(deviceID: deviceID)
    }

    private func addr(
        _ sel: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        _ el: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
    }

    func defaultOutputDevice() -> AudioDeviceID {
        read(kAudioHardwarePropertyDefaultOutputDevice, objectID: Self.sys, default: AudioDeviceID(0))
            ?? AudioDeviceID(kAudioObjectUnknown)
    }

    func defaultInputDevice() -> AudioDeviceID {
        read(kAudioHardwarePropertyDefaultInputDevice, objectID: Self.sys, default: AudioDeviceID(0))
            ?? AudioDeviceID(kAudioObjectUnknown)
    }

    func setDefaultOutput(_ id: AudioDeviceID) {
        guard write(kAudioHardwarePropertyDefaultOutputDevice, value: id, objectID: Self.sys, label: "set default output") else {
            return
        }
        let canSys = read(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, scope: Self.outScope, objectID: id, default: UInt32(0))
            ?? read(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, objectID: id, default: UInt32(0))
            ?? UInt32(1)
        if canSys != 0 {
            _ = write(kAudioHardwarePropertyDefaultSystemOutputDevice, value: id, objectID: Self.sys, label: "set system output")
        }
    }

    func setDefaultInput(_ id: AudioDeviceID) {
        _ = write(kAudioHardwarePropertyDefaultInputDevice, value: id, objectID: Self.sys, label: "set default input")
    }

    func deviceUID(_ id: AudioDeviceID) -> String {
        id == kAudioObjectUnknown ? "" : (readString(kAudioDevicePropertyDeviceUID, objectID: id) ?? "")
    }

    func devices(direction: AudioDirection) -> [AudioDevice] {
        let pair = allDevices(defaultOutput: defaultOutputDevice(), defaultInput: defaultInputDevice())
        return direction == .output ? pair.outputs : pair.inputs
    }

    func allDevices(defaultOutput: AudioDeviceID, defaultInput: AudioDeviceID) -> (outputs: [AudioDevice], inputs: [AudioDevice]) {
        var outs: [AudioDevice] = []
        var ins: [AudioDevice] = []
        outs.reserveCapacity(8)
        ins.reserveCapacity(8)
        for id in allDeviceIDs() {
            let hasOut = hasStreams(id, Self.outScope)
            let hasIn = hasStreams(id, Self.inScope)
            guard hasOut || hasIn else { continue }
            let isCurOut = hasOut && id == defaultOutput && defaultOutput != kAudioObjectUnknown
            let isCurIn = hasIn && id == defaultInput && defaultInput != kAudioObjectUnknown
            let transport = read(kAudioDevicePropertyTransportType, objectID: id, default: UInt32(0)) ?? 0
            var globalAllowed: Bool?
            func checkGlobal() -> Bool {
                if let g = globalAllowed { return g }
                let hidden = (read(kAudioDevicePropertyIsHidden, objectID: id, default: UInt32(0)) ?? 0) != 0
                let sub = AudioClassID(read(kAudioObjectPropertyClass, objectID: id, default: UInt32(0)) ?? 0) == kAudioSubDeviceClassID
                let alive = (read(kAudioDevicePropertyDeviceIsAlive, objectID: id, default: UInt32(0)) ?? 1) != 0
                let ok = !hidden && !sub && transport != kAudioDeviceTransportTypeAutoAggregate && alive
                globalAllowed = ok
                return ok
            }
            let includeOut = hasOut && (isCurOut || (checkGlobal() && canBeDefault(id, Self.outScope)))
            let includeIn = hasIn && (isCurIn || (checkGlobal() && canBeDefault(id, Self.inScope)))
            guard includeOut || includeIn else { continue }
            let name = readString(kAudioObjectPropertyName, objectID: id).flatMap { $0.isEmpty ? nil : $0 }
                ?? readString(kAudioDevicePropertyDeviceUID, objectID: id).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Unknown device"
            let dev = AudioDevice(id: id, name: name, transport: transport)
            if includeOut { outs.append(dev) }
            if includeIn { ins.append(dev) }
        }
        return (Self.disambiguate(Self.sortDevices(outs)), Self.disambiguate(Self.sortDevices(ins)))
    }

    func outputControls(deviceID id: AudioDeviceID) -> (volume: Float?, volumeWritable: Bool, balance: Float?, balanceWritable: Bool, muted: Bool, muteWritable: Bool) {
        guard id != kAudioObjectUnknown else {
            return (nil, false, nil, false, false, false)
        }
        var c = cachedControls(id, Self.outScope)
        var vol = readVolume(id, Self.outScope, c.volume)
        var bal = readBalance(id, Self.outScope, c.balance)
        if (c.volume.kind != .none && vol == nil) || (c.balance.kind != .none && bal == nil) {
            invalidateControlCache(deviceID: id)
            c = cachedControls(id, Self.outScope)
            vol = readVolume(id, Self.outScope, c.volume)
            bal = readBalance(id, Self.outScope, c.balance)
        }
        let muted = readMuted(id, Self.outScope, c.mute)
        return (vol, c.volume.writable, bal, c.balance.writable, muted, c.mute.writable)
    }

    func inputControls(deviceID id: AudioDeviceID) -> (volume: Float?, volumeWritable: Bool) {
        guard id != kAudioObjectUnknown else { return (nil, false) }
        var c = cachedControls(id, Self.inScope)
        var vol = readVolume(id, Self.inScope, c.volume)
        if c.volume.kind != .none && vol == nil {
            invalidateControlCache(deviceID: id)
            c = cachedControls(id, Self.inScope)
            vol = readVolume(id, Self.inScope, c.volume)
        }
        return (vol, c.volume.writable)
    }

    func fastOutputVolume(deviceID id: AudioDeviceID) -> Float? {
        guard id != kAudioObjectUnknown else { return nil }
        let c = cachedControls(id, Self.outScope)
        if let v = readVolume(id, Self.outScope, c.volume) { return v }
        guard c.volume.kind != .none else { return nil }
        invalidateControlCache(deviceID: id)
        return readVolume(id, Self.outScope, cachedControls(id, Self.outScope).volume)
    }

    func fastOutputMuted(deviceID id: AudioDeviceID) -> Bool {
        id == kAudioObjectUnknown ? false : readMuted(id, Self.outScope, cachedControls(id, Self.outScope).mute)
    }

    func fastOutputBalance(deviceID id: AudioDeviceID) -> Float? {
        guard id != kAudioObjectUnknown else { return nil }
        let c = cachedControls(id, Self.outScope)
        if let b = readBalance(id, Self.outScope, c.balance) { return b }
        guard c.balance.kind != .none else { return nil }
        invalidateControlCache(deviceID: id)
        return readBalance(id, Self.outScope, cachedControls(id, Self.outScope).balance)
    }

    func setOutputVolume(_ volume: Float, balance: Float, deviceID: AudioDeviceID) {
        setVolume(volume, balance: balance, scope: Self.outScope, deviceID: deviceID, retry: true)
    }

    func setInputVolume(_ volume: Float, deviceID: AudioDeviceID) {
        setVolume(volume, balance: nil, scope: Self.inScope, deviceID: deviceID, retry: true)
    }

    func setBalance(_ pan: Float, deviceID id: AudioDeviceID) {
        setBalance(pan, deviceID: id, retry: true)
    }

    private func setBalance(_ pan: Float, deviceID id: AudioDeviceID, retry: Bool) {
        guard id != kAudioObjectUnknown else { return }
        let c = cachedControls(id, Self.outScope)
        guard c.balance.writable else {
            if retry {
                invalidateControlCache(deviceID: id)
                setBalance(pan, deviceID: id, retry: false)
            }
            return
        }
        let ok: Bool
        switch c.balance.kind {
        case .virtualMain:
            ok = write(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: Self.outScope, value: Float32(clampUnit(pan)), objectID: id, label: "set balance")
        case .stereoPan:
            ok = write(kAudioDevicePropertyStereoPan, scope: Self.outScope, value: Float32(clampUnit(pan)), objectID: id, label: "set balance")
        case .channels(let l, let r):
            let g = StereoMix.channelGains(volume: readVolume(id, Self.outScope, c.volume) ?? 1, pan: pan)
            let okL = write(kAudioDevicePropertyVolumeScalar, scope: Self.outScope, element: l, value: Float32(clampUnit(g.left)), objectID: id, label: "set balance")
            let okR = write(kAudioDevicePropertyVolumeScalar, scope: Self.outScope, element: r, value: Float32(clampUnit(g.right)), objectID: id, label: "set balance")
            ok = okL && okR
        case .none:
            return
        }
        if !ok && retry {
            invalidateControlCache(deviceID: id)
            setBalance(pan, deviceID: id, retry: false)
        }
    }

    func setOutputMuted(_ muted: Bool, deviceID id: AudioDeviceID) {
        setOutputMuted(muted, deviceID: id, retry: true)
    }

    private func setOutputMuted(_ muted: Bool, deviceID id: AudioDeviceID, retry: Bool) {
        guard id != kAudioObjectUnknown else { return }
        let m = cachedControls(id, Self.outScope).mute
        guard m.writable else {
            if retry {
                invalidateControlCache(deviceID: id)
                setOutputMuted(muted, deviceID: id, retry: false)
            }
            return
        }
        let v: UInt32 = muted ? 1 : 0
        var ok = true
        for el in m.elements {
            ok = write(kAudioDevicePropertyMute, scope: Self.outScope, element: el, value: v, objectID: id, label: "set mute") && ok
        }
        if !ok && retry {
            invalidateControlCache(deviceID: id)
            setOutputMuted(muted, deviceID: id, retry: false)
        }
    }

    func observationTokens(
        outputs: [AudioDevice],
        inputs: [AudioDevice],
        defaultOutput: AudioDeviceID,
        defaultInput: AudioDeviceID
    ) -> Set<AudioPropertyToken> {
        let sysSelectors = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDefaultSystemOutputDevice,
        ]
        var tokens = Set(sysSelectors.map {
            AudioPropertyToken(objectID: Self.sys, selector: $0, scope: Self.global, element: Self.main)
        })
        for (list, scope) in [(outputs, Self.outScope), (inputs, Self.inScope)] {
            for d in list {
                tokens.insert(AudioPropertyToken(objectID: d.id, selector: kAudioObjectPropertyName, scope: Self.global, element: Self.main))
                consider(d.id, kAudioDevicePropertyDataSource, scope, Self.main, &tokens)
            }
        }
        if defaultOutput != kAudioObjectUnknown {
            controlTokens(defaultOutput, Self.outScope, &tokens)
        }
        if defaultInput != kAudioObjectUnknown {
            controlTokens(defaultInput, Self.inScope, &tokens)
        }
        return tokens
    }

    static func disambiguate(_ devices: [AudioDevice]) -> [AudioDevice] {
        let counts = Dictionary(devices.map { ($0.name, 1) }, uniquingKeysWith: +)
        let labeled = devices.map { d -> AudioDevice in
            guard counts[d.name, default: 0] > 1 else { return d }
            return AudioDevice(id: d.id, name: "\(d.name) (\(TransportInfo.label(d.transport)))", transport: d.transport)
        }
        let finalCounts = Dictionary(labeled.map { ($0.name, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return labeled.map { d in
            guard finalCounts[d.name, default: 0] > 1 else { return d }
            let n = seen[d.name, default: 0] + 1
            seen[d.name] = n
            return AudioDevice(id: d.id, name: "\(d.name) #\(n)", transport: d.transport)
        }
    }

    private func cachedControls(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> CachedControls {
        let key = ControlKey(deviceID: id, scope: scope)
        if let hit = cache.get(key) { return hit }
        let vb = volumeBinding(id, scope)
        let bb = balanceBinding(id, scope, vb)
        let mb = scope == Self.outScope ? muteBinding(id, scope) : MuteBinding(writable: false, elements: [])
        let entry = CachedControls(volume: vb, balance: bb, mute: mb)
        cache.set(key, entry)
        return entry
    }

    private func setVolume(_ volume: Float, balance: Float?, scope: AudioObjectPropertyScope, deviceID id: AudioDeviceID, retry: Bool) {
        guard id != kAudioObjectUnknown else { return }
        let vb = cachedControls(id, scope).volume
        guard vb.writable else {
            if retry {
                invalidateControlCache(deviceID: id)
                setVolume(volume, balance: balance, scope: scope, deviceID: id, retry: false)
            }
            return
        }
        let v = Float32(clampUnit(volume))
        let ok: Bool
        switch vb.kind {
        case .virtualMain:
            ok = write(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope, value: v, objectID: id, label: "set volume")
        case .masterScalar:
            ok = write(kAudioDevicePropertyVolumeScalar, scope: scope, value: v, objectID: id, label: "set volume")
        case .stereo(let l, let r):
            let g = balance.map { StereoMix.channelGains(volume: v, pan: $0) } ?? (left: v, right: v)
            let okL = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, value: Float32(clampUnit(g.left)), objectID: id, label: "set volume")
            let okR = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, value: Float32(clampUnit(g.right)), objectID: id, label: "set volume")
            ok = okL && okR
        case .mono(let el):
            ok = write(kAudioDevicePropertyVolumeScalar, scope: scope, element: el, value: v, objectID: id, label: "set volume")
        case .none:
            return
        }
        if !ok && retry {
            invalidateControlCache(deviceID: id)
            setVolume(volume, balance: balance, scope: scope, deviceID: id, retry: false)
        }
    }

    private func hasStreams(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        let (st, sz) = hal.dataSize(id, addr(kAudioDevicePropertyStreams, scope))
        return st == noErr && Int(sz) / MemoryLayout<AudioStreamID>.size > 0
    }

    private func canBeDefault(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        (read(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: scope, objectID: id, default: UInt32(0)) ?? 1) != 0
    }

    private static func sortDevices(_ devices: [AudioDevice]) -> [AudioDevice] {
        devices.sorted { a, b in
            let ab = a.transport == kAudioDeviceTransportTypeBuiltIn
            let bb = b.transport == kAudioDeviceTransportTypeBuiltIn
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
            var s = size
            return hal.get(Self.sys, a, &s, base)
        }
        if rc != noErr {
            NSLog("%@", "AudioBar: read devices failed (\(rc))")
            return []
        }
        return ids
    }

    private func volumeBinding(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> VolumeBinding {
        let virt = addr(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope)
        if hal.has(id, virt) {
            return VolumeBinding(kind: .virtualMain, writable: hal.settable(id, virt))
        }
        let mast = addr(kAudioDevicePropertyVolumeScalar, scope)
        if hal.has(id, mast) {
            return VolumeBinding(kind: .masterScalar, writable: hal.settable(id, mast))
        }
        let ch = scalarChannels(id, scope)
        if ch.count >= 2 {
            let w = hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, ch[0]))
                || hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, ch[1]))
            return VolumeBinding(kind: .stereo(ch[0], ch[1]), writable: w)
        }
        if let only = ch.first {
            let w = hal.settable(id, addr(kAudioDevicePropertyVolumeScalar, scope, only))
            return VolumeBinding(kind: .mono(only), writable: w)
        }
        return VolumeBinding(kind: .none, writable: false)
    }

    private func balanceBinding(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ vb: VolumeBinding) -> BalanceBinding {
        guard scope == Self.outScope else { return BalanceBinding(kind: .none, writable: false) }
        let virt = addr(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope)
        if hal.has(id, virt) {
            return BalanceBinding(kind: .virtualMain, writable: hal.settable(id, virt))
        }
        let pan = addr(kAudioDevicePropertyStereoPan, scope)
        if hal.has(id, pan) {
            return BalanceBinding(kind: .stereoPan, writable: hal.settable(id, pan))
        }
        if case .stereo(let l, let r) = vb.kind {
            return BalanceBinding(kind: .channels(l, r), writable: vb.writable)
        }
        return BalanceBinding(kind: .none, writable: false)
    }

    private func muteBinding(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> MuteBinding {
        let p = preferredStereoChannels(id, scope)
        var seen = Set<AudioObjectPropertyElement>()
        let els = [Self.main, p.0, p.1, 1, 2].filter {
            seen.insert($0).inserted && hal.has(id, addr(kAudioDevicePropertyMute, scope, $0))
        }
        guard let first = els.first else { return MuteBinding(writable: false, elements: []) }
        let used = first == Self.main ? [Self.main] : els
        let w = used.contains { hal.settable(id, addr(kAudioDevicePropertyMute, scope, $0)) }
        return MuteBinding(writable: w, elements: used)
    }

    private func readVolume(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ b: VolumeBinding) -> Float? {
        switch b.kind {
        case .virtualMain:
            return read(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope, objectID: id, default: Float32(0))
        case .masterScalar:
            return read(kAudioDevicePropertyVolumeScalar, scope: scope, objectID: id, default: Float32(0))
        case .stereo(let l, let r):
            guard let lv = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, objectID: id, default: Float32(0)),
                  let rv = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, objectID: id, default: Float32(0)) else {
                return nil
            }
            return StereoMix.volumeAndPan(left: lv, right: rv).volume
        case .mono(let el):
            return read(kAudioDevicePropertyVolumeScalar, scope: scope, element: el, objectID: id, default: Float32(0))
        case .none:
            return nil
        }
    }

    private func readBalance(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ b: BalanceBinding) -> Float? {
        switch b.kind {
        case .virtualMain:
            return read(kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: scope, objectID: id, default: Float32(0)).map(clampUnit)
        case .stereoPan:
            return read(kAudioDevicePropertyStereoPan, scope: scope, objectID: id, default: Float32(0)).map(clampUnit)
        case .channels(let l, let r):
            guard let lv = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: l, objectID: id, default: Float32(0)),
                  let rv = read(kAudioDevicePropertyVolumeScalar, scope: scope, element: r, objectID: id, default: Float32(0)) else {
                return nil
            }
            return StereoMix.volumeAndPan(left: lv, right: rv).pan
        case .none:
            return nil
        }
    }

    private func readMuted(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ m: MuteBinding) -> Bool {
        m.elements.contains {
            (read(kAudioDevicePropertyMute, scope: scope, element: $0, objectID: id, default: UInt32(0)) ?? 0) != 0
        }
    }

    private func scalarChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> [AudioObjectPropertyElement] {
        let p = preferredStereoChannels(id, scope)
        var seen = Set<AudioObjectPropertyElement>()
        return [p.0, p.1, 1, 2].filter {
            $0 != Self.main && seen.insert($0).inserted && hal.has(id, addr(kAudioDevicePropertyVolumeScalar, scope, $0))
        }
    }

    private func preferredStereoChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> (AudioObjectPropertyElement, AudioObjectPropertyElement) {
        let a = addr(kAudioDevicePropertyPreferredChannelsForStereo, scope)
        var ch = (AudioObjectPropertyElement(0), AudioObjectPropertyElement(0))
        let expected = UInt32(MemoryLayout<(AudioObjectPropertyElement, AudioObjectPropertyElement)>.size)
        var size = expected
        let st = withUnsafeMutablePointer(to: &ch) { hal.get(id, a, &size, UnsafeMutableRawPointer($0)) }
        return st == noErr && size == expected && ch.0 != 0 && ch.1 != 0 ? ch : (1, 2)
    }

    private func controlTokens(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope, _ tokens: inout Set<AudioPropertyToken>) {
        var sels = [
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            kAudioDevicePropertyVolumeScalar,
            kAudioDevicePropertyMute,
            kAudioDevicePropertyPreferredChannelsForStereo,
        ]
        if scope == Self.outScope {
            sels += [kAudioHardwareServiceDeviceProperty_VirtualMainBalance, kAudioDevicePropertyStereoPan]
        }
        for s in sels {
            consider(id, s, scope, Self.main, &tokens)
        }
        consider(id, kAudioObjectPropertyOwnedObjects, Self.global, Self.main, &tokens)
        for el in Set(scalarChannels(id, scope)).union([1, 2]) {
            consider(id, kAudioDevicePropertyVolumeScalar, scope, el, &tokens)
            consider(id, kAudioDevicePropertyMute, scope, el, &tokens)
        }
    }

    private func consider(
        _ id: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope,
        _ el: AudioObjectPropertyElement,
        _ tokens: inout Set<AudioPropertyToken>
    ) {
        if hal.has(id, addr(sel, scope, el)) {
            tokens.insert(AudioPropertyToken(objectID: id, selector: sel, scope: scope, element: el))
        }
    }

    private func read<T>(
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        objectID: AudioObjectID,
        default initial: T
    ) -> T? {
        var value = initial
        let expected = UInt32(MemoryLayout<T>.size)
        var size = expected
        let status = withUnsafeMutablePointer(to: &value) {
            hal.get(objectID, addr(sel, scope, element), &size, UnsafeMutableRawPointer($0))
        }
        guard status == noErr, size == expected else { return nil }
        return value
    }

    private func write<T>(
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        value: T,
        objectID: AudioObjectID,
        label: String
    ) -> Bool {
        var stored = value
        let st = withUnsafePointer(to: &stored) {
            hal.set(objectID, addr(sel, scope, element), UInt32(MemoryLayout<T>.size), $0)
        }
        if st != noErr {
            NSLog("%@", "AudioBar: \(label) failed (\(st))")
        }
        return st == noErr
    }

    private func readString(_ sel: AudioObjectPropertySelector, objectID: AudioObjectID) -> String? {
        let a = addr(sel)
        var unmanaged: Unmanaged<CFString>?
        let expected = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var size = expected
        let st = withUnsafeMutablePointer(to: &unmanaged) {
            hal.get(objectID, a, &size, UnsafeMutableRawPointer($0))
        }
        guard st == noErr, size == expected, let unmanaged else { return nil }
        return (unmanaged.takeRetainedValue() as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
