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

// MARK: - Mock HAL Backend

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
    private var settable: Set<PropKey> = []
    private var failWrite: Set<PropKey> = []
    private(set) var writeLog: [PropKey] = []

    func setDevices(_ ids: [AudioDeviceID]) {
        lock.withLock { deviceList = ids }
    }

    func setUInt32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, value: UInt32, writable: Bool = true) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock {
            uint32s[key] = value
            if writable { settable.insert(key) } else { settable.remove(key) }
        }
    }

    func setFloat(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, value: Float32, writable: Bool = true) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock {
            floats[key] = value
            if writable { settable.insert(key) } else { settable.remove(key) }
        }
    }

    func setString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, value: String) {
        let key = PropKey(objectID: obj, selector: sel, scope: kAudioObjectPropertyScopeGlobal, element: kAudioObjectPropertyElementMain)
        lock.withLock { strings[key] = value }
    }

    func setStreams(_ obj: AudioObjectID, scope: AudioObjectPropertyScope, count: Int) {
        let key = PropKey(objectID: obj, selector: kAudioDevicePropertyStreams, scope: scope, element: kAudioObjectPropertyElementMain)
        lock.withLock { streams[key] = count }
    }

    func setFailWrite(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        lock.withLock { _ = failWrite.insert(key) }
    }

    func getUInt32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> UInt32? {
        let key = PropKey(objectID: obj, selector: sel, scope: scope, element: element)
        return lock.withLock { uint32s[key] }
    }

    func getFloat(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Float32? {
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

    func has(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        let key = PropKey(objectID: objectID, selector: address.mSelector, scope: address.mScope, element: address.mElement)
        return lock.withLock {
            if objectID == AudioObjectID(kAudioObjectSystemObject) && address.mSelector == kAudioHardwarePropertyDevices { return true }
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
                return noErr
            }
            if let val = floats[key] {
                data.storeBytes(of: val, as: Float32.self)
                return noErr
            }
            if let str = strings[key] {
                let cf = Unmanaged.passRetained(str as CFString)
                data.storeBytes(of: cf, as: Unmanaged<CFString>.self)
                return noErr
            }
            if let pair = stereoPairs[key] {
                data.storeBytes(of: pair, as: (UInt32, UInt32).self)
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
            if size == UInt32(MemoryLayout<Float32>.size) && floats[key] != nil {
                floats[key] = data.load(as: Float32.self)
                return noErr
            }
            if size == UInt32(MemoryLayout<UInt32>.size) {
                uint32s[key] = data.load(as: UInt32.self)
                return noErr
            }
            return noErr
        }
    }
}

// MARK: - Tests

@MainActor func testAudioTypesAndStereoMix() {
    // Bug #3: clampUnit NaN & infinity safety
    checkEqual(clampUnit(.nan), 0, "clampUnit(.nan)")
    checkEqual(clampUnit(.infinity), 1, "clampUnit(.infinity)")
    checkEqual(clampUnit(-.infinity), 0, "clampUnit(-.infinity)")
    checkEqual(clampUnit(-0.5), 0, "clampUnit(-0.5)")
    checkEqual(clampUnit(1.5), 1, "clampUnit(1.5)")
    checkEqual(clampUnit(0.42), 0.42, "clampUnit(0.42)")

    // Bug #3: statusToolTip with NaN does not trap
    var snap = AudioSnapshot()
    snap.outputVolume = .nan
    checkEqual(snap.statusToolTip, "AudioBar — 0%", "NaN tooltip safe")

    // Clue #20: statusSymbol thresholds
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

    // StereoMix roundtrips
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

@MainActor func testBluetoothAddress() {
    checkEqual(BluetoothAddress.normalize("4C:87:5D:9E:2C:FA"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize(" 4c-87-5d-9e-2c-fa \n"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize("4c 87 5d 9e 2c fa"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.normalize("4c:87:5d:9e:2c"), "")
    checkEqual(BluetoothAddress.normalize("zz:87:5d:9e:2c:fa"), "")
    checkEqual(BluetoothAddress.dashedUpper("4c:87:5d:9e:2c:fa"), "4C-87-5D-9E-2C-FA")

    // Valid embedded MACs
    checkEqual(BluetoothAddress.first(in: "AppleBT-4c-87-5d-9e-2c-fa:output"), "4c-87-5d-9e-2c-fa")
    checkEqual(BluetoothAddress.first(in: "bt:4C:87:5D:9E:2C:FA/sco"), "4c-87-5d-9e-2c-fa")

    // Bug #7: reject mixed separators and hex substrings
    checkEqual(BluetoothAddress.first(in: "aa:bb-cc:dd-ee:ff"), nil, "mixed separators rejected")
    checkEqual(BluetoothAddress.first(in: "1122:33:44:55:66:7788"), nil, "hex-embedded MAC rejected")
}

@MainActor func testAppConfig() {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audiobar-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Auto-generate secret + 0o600 permissions
    let first = AppConfig.load(in: dir)
    check(!first.secret.isEmpty, "auto-generated secret non-empty")
    checkEqual(first.peerHost, "")
    let secretPath = dir.appendingPathComponent("secret").path
    let attrs = try? FileManager.default.attributesOfItem(atPath: secretPath)
    let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue
    checkEqual(perms, 0o600, "secret file mode 0600")

    // Reload picks up mirrored secret when config.json missing
    let mirrored = AppConfig.load(in: dir)
    checkEqual(mirrored.secret, first.secret, "mirror secret preserved")

    // Reads config.json host + secret (including IPv6)
    let json = #"{"peerHost":"fd7a:115c:a1e0::1","secret":"my-secret-123"}"#
    try? json.data(using: .utf8)?.write(to: dir.appendingPathComponent("config.json"))
    let loaded = AppConfig.load(in: dir)
    checkEqual(loaded.peerHost, "fd7a:115c:a1e0::1")
    checkEqual(loaded.secret, "my-secret-123")

    // Bug #5: HTTP header injection rejected by sanitizedHost
    checkEqual(AppConfig.sanitizedHost("evil\r\nX-Injected: 1"), "", "CRLF injection rejected")
    checkEqual(AppConfig.sanitizedHost("bad host"), "", "space rejected")
    checkEqual(AppConfig.sanitizedHost("100.64.1.2"), "100.64.1.2")
    checkEqual(AppConfig.sanitizedHost("fd7a:115c::1"), "fd7a:115c::1")
}

@MainActor func testBluetoothClient() {
    // Bug #6: exact folded match prevents AirPods vs AirPods Pro collision
    check(BluetoothClient.sameAudioName("Bose NC 700 Headphones", "Bose NC 700 Hands-Free"), "same headset folded")
    check(!BluetoothClient.sameAudioName("AirPods", "AirPods Pro"), "AirPods != AirPods Pro")

    let airpods = BluetoothTarget(address: "aa-aa-aa-aa-aa-01", name: "AirPods", isAudio: true)
    let airpodsPro = BluetoothTarget(address: "aa-aa-aa-aa-aa-02", name: "AirPods Pro", isAudio: true)
    let bose = BluetoothTarget(address: "bb-bb-bb-bb-bb-01", name: "Bose NC 700", isAudio: true)
    let tiny = BluetoothTarget(address: "cc-cc-cc-cc-cc-01", name: "A", isAudio: false)

    let devPro = AudioDevice(id: 1, name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth)
    let resolvedPro = BluetoothClient.resolve(devPro, targets: [airpods, airpodsPro], uidLookup: { _ in "no-mac" })
    checkEqual(resolvedPro?.address, airpodsPro.address, "resolve picks exact AirPods Pro over AirPods")

    // Unambiguous prefix variant still resolves
    let devBosePrefixed = AudioDevice(id: 2, name: "Price's Bose NC 700 Headphones", transport: kAudioDeviceTransportTypeBluetooth)
    let resolvedBose = BluetoothClient.resolve(devBosePrefixed, targets: [airpods, bose], uidLookup: { _ in "no-mac" })
    checkEqual(resolvedBose?.address, bose.address, "unambiguous prefix resolves")

    // Match candidate prefers exact over substring
    let matchedPro = BluetoothClient.match(
        PullCandidate(address: "aa-aa-aa-aa-aa-02", name: "AirPods Pro"),
        devices: [
            AudioDevice(id: 10, name: "AirPods", transport: kAudioDeviceTransportTypeBluetooth),
            AudioDevice(id: 11, name: "AirPods Pro", transport: kAudioDeviceTransportTypeBluetooth),
        ],
        uidLookup: { _ in "no-mac" }
    )
    checkEqual(matchedPro?.id, 11, "match picks exact AirPods Pro")

    // pullCandidates ignores 1-char non-audio name & puts Bose NC 700 first
    let candidates = BluetoothClient.pullCandidates(targets: [airpods, airpodsPro, bose, tiny], coreAudioNames: ["AirPods"])
    checkEqual(candidates.map(\.address), [bose.address, airpods.address, airpodsPro.address], "pullCandidates order and filter")
}

@MainActor func testPeerServiceProtocolAndLoopback() {
    // Bug #1: negative Content-Length must NOT crash
    let negReq = Data("POST /disconnect HTTP/1.1\r\nContent-Length: -10\r\n\r\n".utf8)
    checkEqual(PeerService.parseRequest(negReq), nil, "negative Content-Length rejected safely")

    // Malformed / oversized Content-Length
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: abc\r\n\r\n".utf8)), nil)
    checkEqual(PeerService.parseRequest(Data("POST /disconnect HTTP/1.1\r\nContent-Length: 9000\r\n\r\n".utf8)), nil)

    // Bug #2: non-zero startIndex Data slice
    let padded = Data("XXXXPOST /disconnect?x=1 HTTP/1.1\r\nX-AudioBar-Secret: s1\r\nContent-Length: 2\r\n\r\n{}".utf8)
    let slice = padded.subdata(in: 4..<padded.count)
    let rawSlice = padded[4...]
    checkEqual(PeerService.parseRequest(slice)?.path, "/disconnect")
    checkEqual(PeerService.parseRequest(rawSlice)?.body, Data("{}".utf8), "non-zero startIndex slice")

    // Bug #4: IPv6 Host bracketing & hostsToTry skipping .local on IPs/FQDNs
    let req6 = String(decoding: PeerService.requestData(host: "fd7a:115c::1", port: 47653, secret: "s", body: Data()), as: UTF8.self)
    check(req6.contains("Host: [fd7a:115c::1]:47653\r\n"), "IPv6 Host header bracketed")
    checkEqual(PeerService.hostsToTry(for: "mac-mini"), ["mac-mini", "mac-mini.local"])
    checkEqual(PeerService.hostsToTry(for: "100.64.1.2"), ["100.64.1.2"])
    checkEqual(PeerService.hostsToTry(for: "fd7a:115c::1"), ["fd7a:115c::1"])
    checkEqual(PeerService.hostsToTry(for: "mac-mini.ts.net"), ["mac-mini.ts.net"])

    // Tailscale IPv4 & IPv6 CIDR checks
    func ipv4(_ s: String) -> in_addr { var a = in_addr(); _ = s.withCString { inet_pton(AF_INET, $0, &a) }; return a }
    func ipv6(_ s: String) -> in6_addr { var a = in6_addr(); _ = s.withCString { inet_pton(AF_INET6, $0, &a) }; return a }
    check(PeerService.isTailscaleIPv4(ipv4("100.64.0.1")))
    check(PeerService.isTailscaleIPv4(ipv4("100.127.255.254")))
    check(!PeerService.isTailscaleIPv4(ipv4("100.63.255.255")))
    check(!PeerService.isTailscaleIPv4(ipv4("100.128.0.0")))
    check(!PeerService.isTailscaleIPv4(ipv4("127.0.0.1")))
    check(PeerService.isTailscaleIPv6(ipv6("fd7a:115c:a1e0::1")))
    check(PeerService.isTailscaleIPv6(ipv6("::ffff:100.64.5.6")))
    check(!PeerService.isTailscaleIPv6(ipv6("::1")))
    check(!PeerService.isTailscaleIPv6(ipv6("fd7b::1")))
    check(!PeerService.isTailscaleIPv6(ipv6("::ffff:192.168.1.1")))

    // Constant-time secret check
    check(PeerService.secretsMatch("abc123", "abc123"))
    check(!PeerService.secretsMatch("abc123", "abc124"))
    check(!PeerService.secretsMatch("", ""))

    // In-process socketpair HTTP integration tests (runs deterministically in sandbox & CI; Bugs #1, #13)
    func exchangeViaSocketPair(_ raw: String, service: PeerService, peer: sockaddr_storage) -> String {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return "" }
        defer { close(fds[0]); close(fds[1]) }
        let bytes = Array(raw.utf8)
        bytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress { _ = send(fds[0], base, ptr.count, 0) }
        }
        _ = shutdown(fds[0], SHUT_WR)
        service.handle(client: fds[1], peer: peer)
        _ = shutdown(fds[1], SHUT_WR)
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

    let service = PeerService()
    let disconnectedSem = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var value = "" }
    let receivedBox = Box()
    let started = service.start(port: 0, secret: "topsecret") { addr in
        receivedBox.value = addr
        disconnectedSem.signal()
    }
    check(started && service.boundPort > 0, "PeerService starts on ephemeral port")

    let tsPeer = makePeer("100.64.10.20")
    let lanPeer = makePeer("192.168.1.50")

    // 1) Non-Tailscale peer -> 403 Forbidden
    let body = #"{"address":"4C:87:5D:9E:2C:FA"}"#
    let validReq = "POST /disconnect HTTP/1.1\r\nX-AudioBar-Secret: topsecret\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    check(exchangeViaSocketPair(validReq, service: service, peer: lanPeer).hasPrefix("HTTP/1.1 403"), "non-Tailscale peer gets 403")

    // 2) Pre-auth negative Content-Length -> 400 Bad Request immediately (no crash, no 2s stall)
    let negResp = exchangeViaSocketPair("POST /disconnect HTTP/1.1\r\nContent-Length: -10\r\n\r\n", service: service, peer: tsPeer)
    check(negResp.hasPrefix("HTTP/1.1 400"), "negative Content-Length returns 400")

    // 3) Wrong path -> 404 Not Found
    let badPath = exchangeViaSocketPair("GET /health HTTP/1.1\r\nX-AudioBar-Secret: topsecret\r\n\r\n", service: service, peer: tsPeer)
    check(badPath.hasPrefix("HTTP/1.1 404"), "wrong path returns 404")

    // 4) Wrong secret -> 401 Unauthorized
    let badAuth = exchangeViaSocketPair("POST /disconnect HTTP/1.1\r\nX-AudioBar-Secret: wrong\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)", service: service, peer: tsPeer)
    check(badAuth.hasPrefix("HTTP/1.1 401"), "wrong secret returns 401")

    // 5) Valid Tailscale request -> 200 OK + normalized MAC callback
    let okResp = exchangeViaSocketPair(validReq, service: service, peer: tsPeer)
    check(okResp.hasPrefix("HTTP/1.1 200"), "valid request returns 200")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    _ = disconnectedSem.wait(timeout: .now() + 1)
    checkEqual(receivedBox.value, "4c-87-5d-9e-2c-fa", "callback received normalized MAC")

    service.stop()
    checkEqual(service.boundPort, 0, "stop clears boundPort")
}

@MainActor func testCoreAudioSystemWithMockHAL() {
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
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice, value: 10)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultInputDevice, value: 20)

    let audio = CoreAudioSystem(hal: hal)
    let outs = audio.devices(direction: .output)
    checkEqual(outs.map(\.id), [10, 14], "filtering excludes hidden/sub/autoAgg/dead/cantDefault, keeps built-in + user aggregate")

    // Clue #17: setDefaultOutput sets system output & survives system-output failure
    hal.setFailWrite(sys, kAudioHardwarePropertyDefaultSystemOutputDevice)
    audio.setDefaultOutput(14)
    checkEqual(hal.getUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice), 14, "main output switched even if system output write fails")

    // Bug #12: disambiguate colliding identical name + transport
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

    // Clue #19: volume/balance fallback priority (virtualMain -> masterScalar -> stereo -> mono -> none)
    hal.setFloat(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.7, writable: true)
    hal.setFloat(10, kAudioHardwareServiceDeviceProperty_VirtualMainBalance, scope: kAudioDevicePropertyScopeOutput, value: 0.4, writable: true)
    // Clue #18: main mute overrides channel mute
    hal.setUInt32(10, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: kAudioObjectPropertyElementMain, value: 0, writable: true)
    hal.setUInt32(10, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 1, writable: true)
    let c10 = audio.outputControls(deviceID: 10)
    checkApprox(c10.volume ?? -1, 0.7)
    checkApprox(c10.balance ?? -1, 0.4)
    checkEqual(c10.muted, false, "main mute overrides channel mute")

    // Stereo per-channel fallback & channel-only mute listener (Clues #18, #19)
    hal.setFloat(14, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 0.8, writable: true)
    hal.setFloat(14, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 2, value: 0.4, writable: true)
    hal.setUInt32(14, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1, value: 1, writable: true)
    let c14 = audio.outputControls(deviceID: 14)
    checkApprox(c14.volume ?? -1, 0.8, "stereo fallback volume")
    checkApprox(c14.balance ?? -1, 0.25, "stereo fallback balance")
    checkEqual(c14.muted, true, "channel-only mute read")
    let tokens = audio.observationTokens(outputs: outs, inputs: [], defaultOutput: 14, defaultInput: AudioDeviceID(kAudioObjectUnknown))
    check(tokens.contains(AudioPropertyToken(objectID: 14, selector: kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 1)), "channel-only mute token watched")

    // Opt 3 safety: cached binding invalidates & recovers on capability change
    hal.setFailWrite(10, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput)
    hal.setFloat(10, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, value: 0.3, writable: true)
    audio.setOutputVolume(0.55, balance: 0.5, deviceID: 10)
    audio.invalidateControlCache(deviceID: 10)
    checkApprox(audio.outputControls(deviceID: 10).volume ?? -1, 0.7, "cache invalidation re-probes cleanly")
}

@MainActor
func testAudioModelAndPopoverLayout() {
    let hal = MockHAL()
    let sys = AudioObjectID(kAudioObjectSystemObject)
    // Bug #8: single unresolved BT headset with separate output & input IDs
    hal.addDevice(id: 30, name: "Mystery Headset Headphones", uid: "no-mac-out", transport: kAudioDeviceTransportTypeBluetooth, outputs: 1, inputs: 0)
    hal.addDevice(id: 31, name: "Mystery Headset Hands-Free", uid: "no-mac-in", transport: kAudioDeviceTransportTypeBluetooth, outputs: 0, inputs: 1)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultOutputDevice, value: 30)
    hal.setUInt32(sys, kAudioHardwarePropertyDefaultInputDevice, value: 31)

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
    deps.pullPollDelay = 0.01
    deps.peerReleaseSettleDelay = 0

    let model = AudioModel(deps: deps)
    model.start()

    // Bug #8: single unresolved headset should NOT trigger per-row disconnect
    check(model.snapshot.perRowDisconnectIDs.isEmpty, "single unresolved BT headset stays in column disconnect mode")
    check(model.snapshot.showColumnDisconnect, "showColumnDisconnect true")
    check(model.snapshot.columnDisconnectEnabled, "columnDisconnectEnabled true")

    // Bug #11: "No Bluetooth device to pull" sets statusIsError = true
    var emptyDeps = deps
    emptyDeps.btTargets = { [] }
    let emptyModel = AudioModel(deps: emptyDeps)
    emptyModel.start()
    emptyModel.pullBluetooth(address: "")
    checkEqual(emptyModel.snapshot.statusText, "No Bluetooth device to pull")
    checkEqual(emptyModel.snapshot.statusIsError, true, "no-device pull marks statusIsError")

    // Bug #9 & #10: Pull completes when peer is unreachable and restores columnDisconnectEnabled
    model.pullBluetooth(address: "aa-bb-cc-dd-ee-01")
    checkEqual(model.snapshot.pullInProgress, true)
    checkEqual(model.snapshot.columnDisconnectEnabled, false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    checkEqual(model.snapshot.pullInProgress, false, "pull finishes")
    checkEqual(model.snapshot.columnDisconnectEnabled, true, "columnDisconnectEnabled restored after pull")
    check(openedAddresses.contains("aa-bb-cc-dd-ee-01"), "local connect attempted despite unreachable peer")

    // Clues #15, #16 & Bug #11: PopoverViewController layout with picker + buttons + note + error status
    _ = NSApplication.shared
    let vc = PopoverViewController(model: model)
    _ = vc.view
    model.setStatus("No Bluetooth device to pull", isError: true)
    vc.render()
    vc.view.layoutSubtreeIfNeeded()
    checkEqual(vc.preferredContentSize.width, Layout.width, "popover width matches Layout.width")
    check(vc.preferredContentSize.height > 200, "popover height fits visible content")
    // Verify no overlapping arranged subviews in mainStack
    if let mainStack = vc.view.subviews.first as? NSStackView {
        let visible = mainStack.arrangedSubviews.filter { !$0.isHidden }
        check(visible.count >= 5, "all optional rows visible during layout test")
        for sub in visible {
            let aligned = sub.alignmentRect(forFrame: sub.frame)
            check(aligned.height > 0, "arranged subview \(type(of: sub)) has positive height (got \(aligned))")
            check(abs(aligned.width - Layout.contentWidth) < 1.0, "arranged subview \(type(of: sub)) keeps contentWidth \(Layout.contentWidth) (got \(aligned.width))")
        }
    } else {
        check(false, "expected mainStack as root subview")
    }

    // Opt 4: deferred BT launch skips btTargets() synchronously during start()
    var btCalls = 0
    var deferredDeps = deps
    deferredDeps.deferInitialBluetooth = true
    deferredDeps.btTargets = { btCalls += 1; return [] }
    let deferredModel = AudioModel(deps: deferredDeps)
    deferredModel.start()
    checkEqual(btCalls, 0, "deferInitialBluetooth avoids synchronous btTargets during start()")
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    checkEqual(btCalls, 1, "deferred btTargets runs asynchronously after launch")

    // Opt 4: control-only HAL change updates volume without touching btTargets()
    hal.setFloat(30, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.4, writable: true)
    deferredModel.reload()
    let btBefore = btCalls
    hal.setFloat(30, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioDevicePropertyScopeOutput, value: 0.75, writable: true)
    deferredModel.handleHALChange(selectors: [kAudioHardwareServiceDeviceProperty_VirtualMainVolume])
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    checkApprox(deferredModel.snapshot.outputVolume ?? -1, 0.75, "control-only HAL change refreshes volume")
    checkEqual(btCalls, btBefore, "control-only HAL change skips Bluetooth scan")
}

@main
struct AudioBarTestsMain {
    @MainActor
    static func main() {
        testAudioTypesAndStereoMix()
        testBluetoothAddress()
        testAppConfig()
        testBluetoothClient()
        testPeerServiceProtocolAndLoopback()
        testCoreAudioSystemWithMockHAL()
        testAudioModelAndPopoverLayout()
        print("AudioBarTests: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }
}
