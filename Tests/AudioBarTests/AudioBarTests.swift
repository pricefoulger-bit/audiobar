import AppKit
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import ServiceManagement

@MainActor private var passed = 0
@MainActor private var failed = 0

@MainActor
private func check(_ condition: @autoclosure () -> Bool, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

@MainActor
private func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failed += 1
        let prefix = message.isEmpty ? "" : "\(message): "
        fputs("FAIL [\(file):\(line)]: \(prefix)expected \(expected), got \(actual)\n", stderr)
    }
}

@MainActor
private func checkApprox(_ actual: Float, _ expected: Float, tol: Float = 0.002, _ message: String = "", file: String = #fileID, line: Int = #line) {
    if abs(actual - expected) <= tol {
        passed += 1
    } else {
        failed += 1
        let prefix = message.isEmpty ? "" : "\(message): "
        fputs("FAIL [\(file):\(line)]: \(prefix)expected \(expected)±\(tol), got \(actual)\n", stderr)
    }
}

// MARK: - Strict Mock HAL Backend

private struct PropKey: Hashable {
    var objectID: AudioObjectID
    var selector: AudioObjectPropertySelector
    var scope: AudioObjectPropertyScope
    var element: AudioObjectPropertyElement
}

private final class MockHAL: HALBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var uint32s: [PropKey: UInt32] = [:]
    private var floats: [PropKey: Float32] = [:]
    private var strings: [PropKey: String] = [:]
    private var deviceList: [AudioDeviceID] = []
    private var streams: [PropKey: Int] = [:]
    private var stereoPairs: [PropKey: (UInt32, UInt32)] = [:]
    private var shortReads: [PropKey: UInt32] = [:]
    private var settable: Set<PropKey> = []
    private var failWrite: Set<PropKey> = []
    private(set) var writeLog: [PropKey] = []

    func setDevices(_ ids: [AudioDeviceID]) {
        lock.withLock { deviceList = ids }
    }

    func setUInt32(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        value: UInt32,
        writable: Bool = true
    ) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock {
            uint32s[key] = value
            if writable { settable.insert(key) } else { settable.remove(key) }
        }
    }

    func setFloat(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        value: Float32,
        writable: Bool = true
    ) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock {
            floats[key] = value
            if writable { settable.insert(key) } else { settable.remove(key) }
        }
    }

    func removeFloat(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock {
            floats.removeValue(forKey: key)
            settable.remove(key)
        }
    }

    func setShortRead(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        bytes: UInt32
    ) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock { shortReads[key] = bytes }
    }

    func setString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, value: String) {
        let key = PropKey(objectID: obj, selector: sel, scope: kAudioObjectPropertyScopeGlobal, element: kAudioObjectPropertyElementMain)
        lock.withLock { strings[key] = value }
    }

    func setStreams(_ obj: AudioObjectID, scope: AudioObjectPropertyScope, count: Int) {
        let key = PropKey(objectID: obj, selector: kAudioDevicePropertyStreams, scope: scope, element: kAudioObjectPropertyElementMain)
        lock.withLock { streams[key] = count }
    }

    func setStereoPair(_ obj: AudioObjectID, scope: AudioObjectPropertyScope, pair: (UInt32, UInt32)) {
        let key = PropKey(objectID: obj, selector: kAudioDevicePropertyPreferredChannelsForStereo, scope: scope, element: kAudioObjectPropertyElementMain)
        lock.withLock { stereoPairs[key] = pair }
    }

    func setFailWrite(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock { _ = failWrite.insert(key) }
    }

    func getUInt32(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> UInt32? {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        return lock.withLock { uint32s[key] }
    }

    func getFloat(
        _ obj: AudioObjectID,
        _ sel: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> Float32? {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        return lock.withLock { floats[key] }
    }

    func addDevice(
        id: AudioDeviceID,
        name: String,
        uid: String = "",
        transport: UInt32 = kAudioDeviceTransportTypeBuiltIn,
        outputs: Int = 1,
        inputs: Int = 0,
        hidden: Bool = false,
        alive: Bool = true,
        subDevice: Bool = false,
        canBeDefaultOut: Bool = true,
        canBeDefaultIn: Bool = true
    ) {
        lock.withLock {
            if !deviceList.contains(id) { deviceList.append(id) }
        }
        setString(id, kAudioObjectPropertyName, value: name)
        if !uid.isEmpty { setString(id, kAudioDevicePropertyDeviceUID, value: uid) }
        setUInt32(id, kAudioDevicePropertyTransportType, value: transport, writable: false)
        setUInt32(id, kAudioDevicePropertyIsHidden, value: hidden ? 1 : 0, writable: false)
        setUInt32(id, kAudioDevicePropertyDeviceIsAlive, value: alive ? 1 : 0, writable: false)
        if subDevice {
            setUInt32(id, kAudioObjectPropertyClass, value: kAudioSubDeviceClassID, writable: false)
        }
        setUInt32(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: kAudioDevicePropertyScopeOutput, value: canBeDefaultOut ? 1 : 0, writable: false)
        setUInt32(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: kAudioDevicePropertyScopeInput, value: canBeDefaultIn ? 1 : 0, writable: false)
        if outputs > 0 { setStreams(id, scope: kAudioDevicePropertyScopeOutput, count: outputs) }
        if inputs > 0 { setStreams(id, scope: kAudioDevicePropertyScopeInput, count: inputs) }
    }

    func removeDevice(_ id: AudioDeviceID) {
        lock.withLock { deviceList.removeAll { $0 == id } }
    }

    func has(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock {
            if objectID == AudioObjectID(kAudioObjectSystemObject) && address.mSelector == kAudioHardwarePropertyDevices {
                return true
            }
            return uint32s[key] != nil || floats[key] != nil || strings[key] != nil || streams[key] != nil || stereoPairs[key] != nil
        }
    }

    func settable(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock { settable.contains(key) }
    }

    func dataSize(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> (OSStatus, UInt32) {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock {
            if objectID == AudioObjectID(kAudioObjectSystemObject) && address.mSelector == kAudioHardwarePropertyDevices {
                return (noErr, UInt32(deviceList.count * MemoryLayout<AudioDeviceID>.size))
            }
            if let count = streams[key] {
                return (noErr, UInt32(count * MemoryLayout<AudioStreamID>.size))
            }
            return (kAudioHardwareUnknownPropertyError, 0)
        }
    }

    func get(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, _ size: inout UInt32, _ data: UnsafeMutableRawPointer) -> OSStatus {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock {
            if let shortBytes = shortReads[key] {
                size = shortBytes
                return noErr
            }
            if objectID == AudioObjectID(kAudioObjectSystemObject) && address.mSelector == kAudioHardwarePropertyDevices {
                let bytes = deviceList.count * MemoryLayout<AudioDeviceID>.size
                guard Int(size) >= bytes else { return kAudioHardwareBadPropertySizeError }
                deviceList.withUnsafeBytes { buf in
                    if let base = buf.baseAddress { memcpy(data, base, bytes) }
                }
                size = UInt32(bytes)
                return noErr
            }
            if let val = uint32s[key] {
                data.storeBytes(of: val, as: UInt32.self)
                size = UInt32(MemoryLayout<UInt32>.size)
                return noErr
            }
            if let val = floats[key] {
                data.storeBytes(of: val, as: Float32.self)
                size = UInt32(MemoryLayout<Float32>.size)
                return noErr
            }
            if let str = strings[key] {
                let cf = Unmanaged.passRetained(str as CFString)
                data.storeBytes(of: cf, as: Unmanaged<CFString>.self)
                size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                return noErr
            }
            if let pair = stereoPairs[key] {
                data.storeBytes(of: pair, as: (UInt32, UInt32).self)
                size = UInt32(MemoryLayout<(UInt32, UInt32)>.size)
                return noErr
            }
            return kAudioHardwareUnknownPropertyError
        }
    }

    func set(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, _ size: UInt32, _ data: UnsafeRawPointer) -> OSStatus {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock {
            writeLog.append(key)
            if failWrite.contains(key) { return kAudioHardwareUnsupportedOperationError }
            guard settable.contains(key) else { return kAudioHardwareUnknownPropertyError }
            if size == UInt32(MemoryLayout<Float32>.size), floats[key] != nil {
                floats[key] = data.load(as: Float32.self)
                return noErr
            }
            if size == UInt32(MemoryLayout<UInt32>.size), uint32s[key] != nil {
                uint32s[key] = data.load(as: UInt32.self)
                return noErr
            }
            return kAudioHardwareUnknownPropertyError
        }
    }
}

// MARK: - Tests

@MainActor
func testAudioTypesAndStereoMix() {
    checkEqual(clampUnit(.nan), 0, "clampUnit(.nan)")
    checkEqual(clampUnit(.infinity), 1, "clampUnit(.infinity)")
    checkEqual(clampUnit(-.infinity), 0, "clampUnit(-.infinity)")
    checkEqual(clampUnit(-0.5), 0, "clampUnit(-0.5)")
    checkEqual(clampUnit(1.5), 1, "clampUnit(1.5)")
    checkEqual(clampUnit(0.42), 0.42, "clampUnit(0.42)")

    var snap = AudioSnapshot()
    snap.outputVolume = .nan
    checkEqual(snap.statusToolTip, "AudioBar — 0%", "NaN tooltip safe")

    snap = AudioSnapshot()
    checkEqual(snap.statusSymbol, "speaker.wave.2.fill", "nil volume symbol")
    snap.outputMuted = true
    snap.outputVolume = 0.8
    checkEqual(snap.statusSymbol, "speaker.slash.fill", "muted symbol")
    snap.outputMuted = false
    snap.outputVolume = 0.001
    checkEqual(snap.statusSymbol, "speaker.slash.fill", "zero volume shares slash")
    snap.outputVolume = 0.2
    checkEqual(snap.statusSymbol, "speaker.wave.1.fill", "low volume")
    snap.outputVolume = 0.5
    checkEqual(snap.statusSymbol, "speaker.wave.2.fill", "mid volume")
    snap.outputVolume = 0.9
    checkEqual(snap.statusSymbol, "speaker.wave.3.fill", "high volume")

    let center = StereoMix.channelGains(volume: 0.8, pan: 0.5)
    checkApprox(center.left, 0.8)
    checkApprox(center.right, 0.8)
    let leftOnly = StereoMix.channelGains(volume: 0.8, pan: 0)
    checkApprox(leftOnly.left, 0.8)
    checkApprox(leftOnly.right, 0)
    let rightOnly = StereoMix.channelGains(volume: 0.8, pan: 1)
    checkApprox(rightOnly.left, 0)
    checkApprox(rightOnly.right, 0.8)
    let panLeft = StereoMix.channelGains(volume: 0.6, pan: 0.25)
    let recovered = StereoMix.volumeAndPan(left: panLeft.left, right: panLeft.right)
    checkApprox(recovered.volume, 0.6)
    checkApprox(recovered.pan, 0.25)
    let zero = StereoMix.volumeAndPan(left: 0, right: 0)
    checkApprox(zero.volume, 0)
    checkApprox(zero.pan, 0.5)
    let nanMix = StereoMix.channelGains(volume: .nan, pan: .nan)
    checkApprox(nanMix.left, 0)
    checkApprox(nanMix.right, 0)
}

@MainActor
func testBluetoothAddress() {
    checkEqual(BluetoothAddress.normalize("4C:87:5D:9E:2C:FA"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize(" 4c-87-5d-9e-2c-fa \n"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize("4c 87 5d 9e 2c fa"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize("4c:87:5d:9e:2c"), "")
    checkEqual(BluetoothAddress.normalize("zz:87:5d:9e:2c:fa"), "")
    checkEqual(BluetoothAddress.dashedUpper("4c:87:5d:9e:2c:fa"), "4C-87-5D-9E-2C-FA")

    checkEqual(BluetoothAddress.first(in: "AppleBT-4c-87-5d-9e-2c-fa:output"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.first(in: "bt:4C:87:5D:9E:2C:FA/sco"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.first(in: "aa:bb-cc:dd-ee:ff"), nil, "mixed separators rejected")
    checkEqual(BluetoothAddress.first(in: "1122:33:44:55:66:7788"), nil, "hex-embedded MAC rejected")
}

@MainActor
func testAppConfig() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audiobar-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let first = AppConfig.load(in: dir)
    check(!first.secret.isEmpty, "auto-generated secret non-empty")
    checkEqual(first.peerHost, "")
    let secretPath = dir.appendingPathComponent("secret").path
    let attrs = try? FileManager.default.attributesOfItem(atPath: secretPath)
    let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue
    checkEqual(perms, 0o600, "secret file mode 0600")

    let mirrored = AppConfig.load(in: dir)
    checkEqual(mirrored.secret, first.secret, "mirror secret preserved")

    let json = #"{"peerHost":"fd7a:115c:a1e0::1","secret":"my-secret-123"}"#
    try? json.data(using: .utf8)?.write(to: dir.appendingPathComponent("config.json"))
    let loaded = AppConfig.load(in: dir)
    checkEqual(loaded.peerHost, "fd7a:115c:a1e0::1")
    checkEqual(loaded.secret, "my-secret-123")

    checkEqual(AppConfig.sanitizedHost("evil\r\nX-Injected: 1"), "", "CRLF injection rejected")
    checkEqual(AppConfig.sanitizedHost("bad host"), "", "space rejected")
    checkEqual(AppConfig.sanitizedHost("100.64.1.2"), "100.64.1.2")
    checkEqual(AppConfig.sanitizedHost("fd7a:115c:a1e0::1"), "fd7a:115c:a1e0::1")
}

@MainActor
func testBluetoothClient() {
    check(BluetoothClient.sameAudioName("Bose NC 700 Headphones", "Bose NC 700 Hands-Free"), "same headset folded")
    check(BluetoothClient.sameAudioName("Price's Bose NC 700 Headphones", "Bose NC 700"), "owner possessive prefix folded")
    check(!BluetoothClient.sameAudioName("AirPods", "AirPods Pro"), "AirPods != AirPods Pro")

    let airpods = BluetoothTarget(address: "aa-aa-aa-aa-aa-01", name: "AirPods", isAudio: true)
    let airpodsPro = BluetoothTarget(address: "aa-aa-aa-aa-aa-02", name: "AirPods Pro", isAudio: true)
    let bose = BluetoothTarget(address: "bb-bb-bb-bb-bb-01", name: "Bose NC 700", isAudio: true)
    let tiny = BluetoothTarget(address: "cc-cc-cc-cc-cc-01", name: "A", isAudio: false)

    let devPro = AudioDevice(id: 1, name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth)
    let resolvedPro = BluetoothClient.resolve(devPro, targets: [airpods, airpodsPro], uidLookup: { _ in "no-mac" })
    checkEqual(resolvedPro?.address, airpodsPro.address, "resolve picks exact AirPods Pro over AirPods")

    // Gavel P1 #4: lone "AirPods" must NOT match "AirPods Pro"
    let loneMismatch = BluetoothClient.resolve(devPro, targets: [airpods], uidLookup: { _ in "no-mac" })
    checkEqual(loneMismatch, nil, "lone AirPods does not match AirPods Pro")

    // Owner possessive prefix resolves cleanly
    let devBosePrefixed = AudioDevice(id: 2, name: "Price's Bose NC 700 Headphones", transport: kAudioDeviceTransportTypeBluetooth)
    let resolvedBose = BluetoothClient.resolve(devBosePrefixed, targets: [airpods, bose], uidLookup: { _ in "no-mac" })
    checkEqual(resolvedBose?.address, bose.address, "owner possessive prefix resolves")

    // Gavel P1 #4: conflicting UID address must be excluded from name fallback
    let conflictingMatch = BluetoothClient.match(
        PullCandidate(address: "aa-aa-aa-aa-aa-01", name: "AirPods"),
        devices: [AudioDevice(id: 10, name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth)],
        uidLookup: { _ in "AppleBT-bb-bb-bb-bb-bb-02" }
    )
    checkEqual(conflictingMatch, nil, "conflicting UID excluded from name fallback")

    // Gavel P1 #4: duplicate exact names without UID are ambiguous and return nil
    let dupMatch = BluetoothClient.match(
        PullCandidate(address: "aa-aa-aa-aa-aa-01", name: "AirPods"),
        devices: [
            AudioDevice(id: 10, name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth),
            AudioDevice(id: 11, name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth),
        ],
        uidLookup: { _ in "no-mac" }
    )
    checkEqual(dupMatch, nil, "duplicate exact names without UID rejected")

    let matchedPro = BluetoothClient.match(
        PullCandidate(address: "aa-aa-aa-aa-aa-02", name: "AirPods Pro"),
        devices: [
            AudioDevice(id: 10, name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth),
            AudioDevice(id: 11, name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth),
        ],
        uidLookup: { _ in "no-mac" }
    )
    checkEqual(matchedPro?.id, 11, "match picks exact AirPods Pro")

    let candidates = BluetoothClient.pullCandidates(targets: [airpods, airpodsPro, bose, tiny], coreAudioNames: ["AirPods"])
    checkEqual(candidates.map(\.address), [bose.address, airpods.address, airpodsPro.address], "pullCandidates order and filter")
}

@MainActor
func testPeerServiceProtocolAndSocketPair() {
    // Gavel P1 #1: Int.max, Int.min, huge decimal, negative, malformed Content-Length must NOT crash
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: 9223372036854775807\r\n\r\n".utf8)), nil, "Int.max rejected without overflow")
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: -9223372036854775808\r\n\r\n".utf8)), nil, "Int.min rejected")
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: 99999999999999999999999999\r\n\r\n".utf8)), nil, "oversized decimal rejected")
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: -10\r\n\r\n".utf8)), nil, "negative rejected")
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: abc\r\n\r\n".utf8)), nil, "non-numeric rejected")
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: 9000\r\n\r\n".utf8)), nil, ">8192 rejected")

    let padded = Data("XXXXPOST /disconnect?x=1 HTTP/1.1\r\nX-AudioBar-Secret: s1\r\nContent-Length: 2\r\n\r\n{}".utf8)
    let rawSlice = padded[4...]
    checkEqual(PeerService.parseRequest(rawSlice)?.path, "/disconnect")
    checkEqual(PeerService.parseRequest(rawSlice)?.body, Data("{}".utf8), "non-zero startIndex slice")

    let req6 = String(decoding: PeerService.requestData(host: "fd7a:115c:a1e0::1", port: 47653, secret: "s", body: Data()), as: UTF8.self)
    check(req6.contains("Host: [fd7a:115c:a1e0::1]:47653\r\n"), "IPv6 Host header bracketed")
    checkEqual(PeerService.hostsToTry(for: "mac-mini"), ["mac-mini", "mac-mini.local"])
    checkEqual(PeerService.hostsToTry(for: "100.64.1.2"), ["100.64.1.2"])
    checkEqual(PeerService.hostsToTry(for: "fd7a:115c:a1e0::1"), ["fd7a:115c:a1e0::1"])
    checkEqual(PeerService.hostsToTry(for: "mac-mini.ts.net"), ["mac-mini.ts.net"])

    func ipv4(_ s: String) -> in_addr {
        var a = in_addr()
        _ = s.withCString { inet_pton(AF_INET, $0, &a) }
        return a
    }
    func ipv6(_ s: String) -> in6_addr {
        var a = in6_addr()
        _ = s.withCString { inet_pton(AF_INET6, $0, &a) }
        return a
    }
    check(PeerService.isTailscaleIPv4(ipv4("100.64.0.1")))
    check(PeerService.isTailscaleIPv4(ipv4("100.127.255.254")))
    check(!PeerService.isTailscaleIPv4(ipv4("100.63.255.255")))
    check(!PeerService.isTailscaleIPv4(ipv4("100.128.0.0")))
    check(!PeerService.isTailscaleIPv4(ipv4("127.0.0.1")))
    check(PeerService.isTailscaleIPv6(ipv6("fd7a:115c:a1e0::1")))
    check(PeerService.isTailscaleIPv6(ipv6("::ffff:100.64.5.6")))
    // Gavel P2 #8: fd7a::/16 outside Tailscale /48 must be rejected
    check(!PeerService.isTailscaleIPv6(ipv6("fd7a:dead:beef::1")), "non-Tailscale fd7a::/16 rejected")
    check(!PeerService.isTailscaleIPv6(ipv6("::1")))
    check(!PeerService.isTailscaleIPv6(ipv6("fd7b::1")))
    check(!PeerService.isTailscaleIPv6(ipv6("::ffff:192.168.1.1")))

    check(PeerService.secretsMatch("abc123", "abc123"))
    check(!PeerService.secretsMatch("abc123", "abc124"))
    check(!PeerService.secretsMatch("", ""))

    func exchangeViaSocketPair(_ raw: String, service: PeerService, peer: sockaddr_storage, closePeerEarly: Bool = false) -> String {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return "" }
        defer { close(fds[0]); close(fds[1]) }
        let bytes = Array(raw.utf8)
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress { _ = send(fds[0], base, ptr.count, 0) }
        }
        _ = shutdown(fds[0], SHUT_WR)
        if closePeerEarly {
            close(fds[0])
            fds[0] = -1
        }
        service.handle(client: fds[1], peer: peer)
        _ = shutdown(fds[1], SHUT_WR)
        if closePeerEarly { return "survived" }
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = recv(fds[0], &buf, buf.count, 0)
        return n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
    }

    func makePeer(_ ip: String) -> sockaddr_storage {
        var storage = sockaddr_storage()
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        _ = ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        withUnsafeBytes(of: &addr) { src in
            withUnsafeMutableBytes(of: &storage) { dst in
                dst.copyMemory(from: src)
            }
        }
        return storage
    }

    final class DisconnectTracker: @unchecked Sendable {
        let lock = NSLock()
        var address = ""
        var completed = false
        var shouldSucceed = true
    }

    let tracker = DisconnectTracker()
    var service: PeerService? = PeerService()
    weak let weakService = service
    let started = service!.start(port: 0, secret: "topsecret") { addr, reply in
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            let ok = tracker.lock.withLock {
                tracker.address = addr
                tracker.completed = true
                return tracker.shouldSucceed
            }
            reply(ok)
        }
    }
    check(started && service!.boundPort > 0, "PeerService starts on ephemeral port")

    let tsPeer = makePeer("100.64.10.20")
    let lanPeer = makePeer("192.168.1.50")
    let body = #"{"address":"4C:87:5D:9E:2C:FA"}"#
    let validReq = "POST /disconnect HTTP/1.1\r\nX-AudioBar-Secret: topsecret\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"

    check(exchangeViaSocketPair(validReq, service: service!, peer: lanPeer).hasPrefix("HTTP/1.1 403"), "non-Tailscale peer gets 403")
    check(exchangeViaSocketPair("POST /disconnect HTTP/1.1\r\nContent-Length: 9223372036854775807\r\n\r\n", service: service!, peer: tsPeer).hasPrefix("HTTP/1.1 400"), "Int.max returns 400 safely")
    check(exchangeViaSocketPair("POST /disconnect HTTP/1.1\r\nContent-Length: -10\r\n\r\n", service: service!, peer: tsPeer).hasPrefix("HTTP/1.1 400"), "negative Content-Length returns 400")
    check(exchangeViaSocketPair("GET /health HTTP/1.1\r\nX-AudioBar-Secret: topsecret\r\n\r\n", service: service!, peer: tsPeer).hasPrefix("HTTP/1.1 404"), "wrong path returns 404")
    check(exchangeViaSocketPair("POST /disconnect HTTP/1.1\r\nX-AudioBar-Secret: wrong\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)", service: service!, peer: tsPeer).hasPrefix("HTTP/1.1 401"), "wrong secret returns 401")

    // Gavel P1 #3: SO_NOSIGPIPE prevents SIGPIPE crash when client closes early
    checkEqual(exchangeViaSocketPair(validReq, service: service!, peer: lanPeer, closePeerEarly: true), "survived", "SO_NOSIGPIPE survives closed peer")

    // Gavel P1 #2: 200 OK only returned AFTER disconnect finishes
    let okResp = exchangeViaSocketPair(validReq, service: service!, peer: tsPeer)
    check(okResp.hasPrefix("HTTP/1.1 200"), "valid request returns 200")
    check(tracker.lock.withLock { tracker.completed }, "disconnect completed BEFORE 200 OK sent")
    checkEqual(tracker.lock.withLock { tracker.address }, "4c-87-5d-9e-2c-fa", "callback received normalized MAC")

    // Gavel P1 #2: failed disconnect returns 500, not 200
    tracker.lock.withLock { tracker.shouldSucceed = false }
    let failResp = exchangeViaSocketPair(validReq, service: service!, peer: tsPeer)
    check(failResp.hasPrefix("HTTP/1.1 500"), "failed disconnect returns 500")

    // Gavel P2 #8: stop() + drop last reference deallocates PeerService (no acceptLoop strong-self leak)
    service!.stop()
    checkEqual(service!.boundPort, 0, "stop clears boundPort")
    service = nil
    check(weakService == nil, "PeerService deallocates cleanly after stop")
}

@MainActor
func testCoreAudioSystemWithMockHAL() {
    let hal = MockHAL()
    let sys = AudioObjectID(kAudioObjectSystemObject)
    hal.addDevice(id: 10, name: "MacBook Speakers", transport: kAudioDeviceTransportTypeBuiltIn, outputs: 1, inputs: 0)
    hal.addDevice(id: 11, name: "Hidden", transport: kAudioDeviceTransportTypeVirtual, outputs: 1, hidden: true)
    hal.addDevice(id: 12, name: "Sub", transport: kAudioDeviceTransportTypeUSB, outputs: 1, subDevice: true)
    hal.addDevice(id: 13, name: "AutoAgg", transport: kAudioDeviceTransportTypeAutoAggregate, outputs: 1)
    hal.addDevice(id: 14, name: "UserAgg", transport: kAudioDeviceTransportTypeAggregate, outputs: 1)
    hal.addDevice(id: 15, name: "Dead", transport: kAudioDeviceTransportTypeUSB, outputs: 1, alive: false)
    hal.addDevice(id: 16, name: "CantDefault", transport: kAudioDeviceTransportTypeUSB, outputs: 1, canBeDefaultOut: false)
    hal.addDevice(id: 20, name: "MacBook Mic", transport: kAudioDeviceTransportTypeBuiltIn, outputs: 0, inputs: 1)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice, value: 10, writable: true)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultSystemOutputDevice, value: 10, writable: true)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultInputDevice, value: 20, writable: true)

    let audio = CoreAudioSystem(hal: hal)
    let outs = audio.devices(direction: .output)
    checkEqual(outs.map(\.id), [10, 14], "filtering excludes hidden/sub/autoAgg/dead/cantDefault, keeps built-in + user aggregate")

    hal.setFailWrite(sys, kAudioHardwarePropertyDefaultSystemOutputDevice)
    audio.setDefaultOutput(14)
    checkEqual(hal.getUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice), 14, "main output switched even if system output write fails")

    let dupes = CoreAudioSystem.disambiguate([
        AudioDevice(id: 1, name: "USB Audio CODEC", transport: kAudioDeviceTransportTypeUSB),
        AudioDevice(id: 2, name: "USB Audio CODEC", transport: kAudioDeviceTransportTypeUSB),
        AudioDevice(id: 3, name: "MacBook Pro", transport: kAudioDeviceTransportTypeBuiltIn),
        AudioDevice(id: 4, name: "MacBook Pro", transport: kAudioDeviceTransportTypeUSB),
    ])
    checkEqual(dupes.map(\.name), [
        "USB Audio CODEC (USB) #1",
        "USB Audio CODEC (USB) #2",
        "MacBook Pro (Built-in)",
        "MacBook Pro (USB)",
    ], "disambiguate handles same-transport collisions")

    hal.setFloat(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.7, writable: true)
    hal.setFloat(10, kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: kAudioDevicePropertyScopeOutput, value: 0.4, writable: true)
    hal.setUInt32(10, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: kAudioObjectPropertyElementMain, value: 0, writable: true)
    hal.setUInt32(10, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 1, writable: true)
    let c10 = audio.outputControls(deviceID: 10)
    checkApprox(c10.volume ?? -1, 0.7)
    checkApprox(c10.balance ?? -1, 0.4)
    checkEqual(c10.muted, false, "main mute overrides channel mute")

    hal.setFloat(14, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 0.8, writable: true)
    hal.setFloat(14, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 2, value: 0.4, writable: true)
    hal.setUInt32(14, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 1, writable: true)
    hal.setStereoPair(14, scope: kAudioDevicePropertyScopeOutput, pair: (1, 2))
    let c14 = audio.outputControls(deviceID: 14)
    checkApprox(c14.volume ?? -1, 0.8, "stereo fallback volume")
    checkApprox(c14.balance ?? -1, 0.25, "stereo fallback balance")
    checkEqual(c14.muted, true, "channel-only mute read")
    let tokens = audio.observationTokens(outputs: outs, inputs: [], defaultOutput: 14, defaultInput: AudioDeviceID(kAudioObjectUnknown))
    check(tokens.contains(AudioPropertyToken(objectID: 14, selector: kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1)), "channel-only mute token watched")
    check(tokens.contains(AudioPropertyToken(objectID: 14, selector: kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioDevicePropertyScopeOutput, element: kAudioObjectPropertyElementMain)), "preferred stereo channel topology watched")

    // Gavel P2 #5 & #9: Genuine automatic cache recovery WITHOUT manual invalidation
    hal.removeFloat(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput)
    hal.setFloat(10, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, value: 0.3, writable: true)
    audio.setOutputVolume(0.55, balance: 0.5, deviceID: 10)
    checkApprox(hal.getFloat(10, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput) ?? -1, 0.55, "stale cache auto-invalidated and wrote fallback VolumeScalar")
    checkApprox(audio.fastOutputVolume(deviceID: 10) ?? -1, 0.55, "fastOutputVolume reads recovered fallback")

    // Gavel P2 #5: Short HAL read returns nil instead of uninitialized memory
    hal.setShortRead(10, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, bytes: 2)
    checkEqual(audio.fastOutputVolume(deviceID: 10), nil, "short read returns nil safely")
}

@MainActor
func testAudioModelAndPopoverLayout() {
    let hal = MockHAL()
    let sys = AudioObjectID(kAudioObjectSystemObject)
    hal.addDevice(id: 30, name: "Mystery Headset Headphones", uid: "no-mac-out", transport: kAudioDeviceTransportTypeBluetooth, outputs: 1, inputs: 0)
    hal.addDevice(id: 31, name: "Mystery Headset Hands-Free", uid: "no-mac-in", transport: kAudioDeviceTransportTypeBluetooth, outputs: 0, inputs: 1)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice, value: 30, writable: true)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultSystemOutputDevice, value: 30, writable: true)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultInputDevice, value: 31, writable: true)

    let suiteName = "audiobar-test-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var closedAddresses: [String] = []
    var openedAddresses: [String] = []
    var deps = AudioModelDeps()
    deps.audio = CoreAudioSystem(hal: hal)
    deps.defaults = defaults
    deps.registerHALListeners = false
    deps.deferInitialBluetooth = false
    deps.loginStatus = { .requiresApproval }
    deps.btTargets = {
        [
            BluetoothTarget(address: "aa-bb-cc-dd-ee-01", name: "Bose NC 700", isAudio: true),
            BluetoothTarget(address: "aa-bb-cc-dd-ee-02", name: "AirPods Pro", isAudio: true),
        ]
    }
    deps.btClose = { addr in closedAddresses.append(addr); return true }
    deps.btOpen = { addr in openedAddresses.append(addr); return true }
    deps.btIsConnected = { addr in openedAddresses.contains(addr) }
    deps.loadConfig = { AppConfig(peerHost: "mac-mini", secret: "sec") }
    deps.askPeer = { _, _, _, cb in cb(.unreachable) }
    deps.pullOpenDelay = 0.01
    deps.pullPollDelay = 0.02
    deps.pullWaitTimeout = 0.20
    deps.pullOutputOnlyGrace = 0.10
    deps.peerReleaseSettleDelay = 0.02

    let model = AudioModel(deps: deps)
    model.start()

    check(model.snapshot.perRowDisconnectIDs.isEmpty, "single unresolved BT headset stays in column disconnect mode")
    check(model.snapshot.showColumnDisconnect, "showColumnDisconnect true")
    check(model.snapshot.columnDisconnectEnabled, "columnDisconnectEnabled true")

    // No Bluetooth candidates marks statusIsError
    var emptyDeps = deps
    emptyDeps.btTargets = { [] }
    let emptyModel = AudioModel(deps: emptyDeps)
    emptyModel.start()
    emptyModel.pullBluetooth(address: "")
    checkEqual(emptyModel.snapshot.statusText, "No Bluetooth device to pull")
    checkEqual(emptyModel.snapshot.statusIsError, true, "no-device pull marks statusIsError")

    // Unreachable peer fallback + columnDisconnectEnabled restoration
    model.pullBluetooth(address: "aa-bb-cc-dd-ee-01")
    checkEqual(model.snapshot.pullInProgress, true)
    checkEqual(model.snapshot.columnDisconnectEnabled, false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.30))
    checkEqual(model.snapshot.pullInProgress, false, "pull finishes")
    checkEqual(model.snapshot.columnDisconnectEnabled, true, "columnDisconnectEnabled restored after pull")
    check(openedAddresses.contains("aa-bb-cc-dd-ee-01"), "local connect attempted despite unreachable peer")

    // Gavel P2 #6 & #9: .released handoff + stale snapshot refresh + HAL notification burst doesn't cut deadline
    let hal2 = MockHAL()
    hal2.addDevice(id: 40, name: "Built-in", transport: kAudioDeviceTransportTypeBuiltIn, outputs: 1, inputs: 1)
    hal2.addDevice(id: 41, name: "Bose NC 700", uid: "AppleBT-aa-bb-cc-dd-ee-01", transport: kAudioDeviceTransportTypeBluetooth, outputs: 1, inputs: 0)
    hal2.setUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice, value: 40, writable: true)
    hal2.setUInt32(sys, kAudioHardwarePropertyDefaultSystemOutputDevice, value: 40, writable: true)
    hal2.setUInt32(sys, kAudioHardwarePropertyDefaultInputDevice, value: 40, writable: true)

    var opened2: [String] = []
    var relDeps = deps
    relDeps.audio = CoreAudioSystem(hal: hal2)
    relDeps.askPeer = { _, _, _, cb in cb(.released) }
    relDeps.btOpen = { addr in opened2.append(addr); return true }
    relDeps.btIsConnected = { _ in false }
    relDeps.pullWaitTimeout = 0.25
    relDeps.pullOutputOnlyGrace = 0.15
    relDeps.pullPollDelay = 0.03
    let relModel = AudioModel(deps: relDeps)
    relModel.start()
    // Remove device 41 from HAL without refreshing relModel so relModel's snapshot is STALE
    hal2.removeDevice(41)
    relModel.pullBluetooth(address: "aa-bb-cc-dd-ee-01")
    RunLoop.main.run(until: Date().addingTimeInterval(0.06))
    check(opened2.contains("aa-bb-cc-dd-ee-01"), "stale snapshot does not skip btOpen")
    // Send 15 unrelated HAL device-list bursts — monotonic deadline must NOT expire prematurely
    for _ in 0..<15 {
        relModel.handleHALChange(selectors: [kAudioHardwarePropertyDevices])
    }
    checkEqual(relModel.snapshot.pullInProgress, true, "HAL bursts do not exhaust monotonic wait deadline")
    // Now headset arrives on HAL (output + input)
    hal2.addDevice(id: 42, name: "Bose NC 700", uid: "AppleBT-aa-bb-cc-dd-ee-01", transport: kAudioDeviceTransportTypeBluetooth, outputs: 1, inputs: 1)
    relModel.handleHALChange(selectors: [kAudioHardwarePropertyDevices])
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    checkEqual(relModel.snapshot.pullInProgress, false, "pull completes immediately when audio endpoint arrives")
    checkEqual(relModel.snapshot.defaultOutputID, 42, "new BT output selected as default")
    checkEqual(relModel.snapshot.defaultInputID, 42, "new BT input selected as default")
    checkEqual(relModel.snapshot.statusText, "Other Mac released it. Connected")

    // Gavel P2 #9: AppKit layout non-intersection AND hide/show width preservation cycle
    _ = NSApplication.shared
    let vc = PopoverViewController(model: model)
    _ = vc.view
    func verifyLayout(_ phase: String) {
        vc.render()
        vc.view.frame = NSRect(origin: .zero, size: vc.preferredContentSize)
        vc.view.layoutSubtreeIfNeeded()
        checkEqual(vc.preferredContentSize.width, Layout.width, "\(phase): width matches Layout.width")
        check(vc.preferredContentSize.height > 200, "\(phase): height fits content")
        guard let mainStack = vc.view.subviews.first as? NSStackView else {
            check(false, "\(phase): expected mainStack")
            return
        }
        let visible = mainStack.arrangedSubviews.filter { !$0.isHidden }
        for (i, sub) in visible.enumerated() {
            let aligned = sub.alignmentRect(forFrame: sub.frame)
            check(aligned.height > 0, "\(phase): \(type(of: sub)) positive height")
            check(abs(aligned.width - Layout.contentWidth) < 1.0, "\(phase): \(type(of: sub)) keeps contentWidth")
            for j in (i + 1)..<visible.count {
                let other = visible[j].alignmentRect(forFrame: visible[j].frame)
                check(!aligned.intersects(other), "\(phase): subview \(i) does not overlap subview \(j)")
            }
        }
    }
    model.setStatus("No Bluetooth device to pull", isError: true)
    verifyLayout("visible-all")
    model.setStatus("", isError: false)
    verifyLayout("status-hidden")
    model.setStatus("Re-shown status", isError: false)
    verifyLayout("status-reshown")

    // Deferred BT launch + control-only HAL update (including read-only input volume)
    var btCalls = 0
    var deferredDeps = deps
    deferredDeps.deferInitialBluetooth = true
    deferredDeps.btTargets = { btCalls += 1; return [] }
    let deferredModel = AudioModel(deps: deferredDeps)
    deferredModel.start()
    checkEqual(btCalls, 0, "deferInitialBluetooth skips sync btTargets during start()")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    checkEqual(btCalls, 1, "deferred btTargets runs asynchronously after start()")

    hal.setFloat(30, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.4, writable: true)
    hal.setFloat(31, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeInput, value: 0.25, writable: false)
    deferredModel.reload()
    let btBefore = btCalls
    hal.setFloat(30, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.75, writable: true)
    hal.setFloat(31, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeInput, value: 0.60, writable: false)
    deferredModel.handleHALChange(selectors: [kAudioHardwareServiceDeviceProperty_VirtualMainVolume])
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    checkApprox(deferredModel.snapshot.outputVolume ?? -1, 0.75, "control-only HAL updates output volume")
    checkApprox(deferredModel.snapshot.inputVolume ?? -1, 0.60, "control-only HAL updates read-only input volume")
    checkEqual(btCalls, btBefore, "control-only HAL skips Bluetooth scan")
}

@main
struct AudioBarTestsMain {
    @MainActor
    static func main() {
        testAudioTypesAndStereoMix()
        testBluetoothAddress()
        testAppConfig()
        testBluetoothClient()
        testPeerServiceProtocolAndSocketPair()
        testCoreAudioSystemWithMockHAL()
        testAudioModelAndPopoverLayout()
        print("AudioBarTests: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
