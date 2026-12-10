import Foundation
import IOBluetooth

struct BluetoothTarget: Equatable, Sendable {
    var address: String
    var name: String
    var isAudio: Bool
}

enum BluetoothClient {
    private static let nameSuffixes = [" headphones", " headset", " hands-free", " hands free", " microphone"]
    private static let audioHints = [
        "bose", "headphone", "headset", "airpod", "speaker", "beats", "buds",
        "soundlink", "jabra", "sennheiser", "wh-", "qc", "audio",
    ]

    @MainActor
    static func targets() -> [BluetoothTarget] {
        var seen: Set<String> = []
        let paired = IOBluetoothDevice.pairedDevices()?.compactMap { $0 as? IOBluetoothDevice } ?? []
        return paired.compactMap { device in
            let address = BluetoothAddress.normalize(device.addressString ?? "")
            guard !address.isEmpty, seen.insert(address).inserted else { return nil }
            let name = (device.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return BluetoothTarget(
                address: address,
                name: name.isEmpty ? address : name,
                isAudio: looksLikeAudio(name: name, classOfDevice: device.classOfDevice)
            )
        }
    }

    static func pullCandidates(targets: [BluetoothTarget], coreAudioNames: [String]) -> [PullCandidate] {
        let foldedNames = Set(coreAudioNames.map(foldedAudioName).filter { !$0.isEmpty })
        let matched: [(candidate: PullCandidate, isBose: Bool, sortKey: String)] = targets.compactMap { target in
            let keep = target.isAudio || foldedNames.contains(foldedAudioName(target.name))
            guard keep else { return nil }
            let lower = target.name.lowercased()
            return (PullCandidate(address: target.address, name: target.name), lower.contains("bose nc 700"), lower)
        }
        return matched.sorted { lhs, rhs in
            lhs.isBose != rhs.isBose ? lhs.isBose : lhs.sortKey < rhs.sortKey
        }.map(\.candidate)
    }

    static func resolve(
        _ device: AudioDevice,
        targets: [BluetoothTarget],
        uidLookup: (AudioDeviceID) -> String = { CoreAudioSystem.live.deviceUID($0) }
    ) -> BluetoothTarget? {
        guard device.isBluetooth else { return nil }
        if let address = BluetoothAddress.first(in: uidLookup(device.id)) ?? BluetoothAddress.first(in: device.name) {
            return targets.first { $0.address == address }
                ?? BluetoothTarget(address: address, name: device.name, isAudio: true)
        }
        let wanted = foldedAudioName(device.name)
        guard !wanted.isEmpty else { return nil }
        let exact = targets.filter { foldedAudioName($0.name) == wanted }
        return exact.count == 1 ? exact[0] : nil
    }

    static func match(
        _ candidate: PullCandidate,
        devices: [AudioDevice],
        uidLookup: (AudioDeviceID) -> String = { CoreAudioSystem.live.deviceUID($0) }
    ) -> AudioDevice? {
        let bt = devices.filter(\.isBluetooth)
        var addressByID: [AudioDeviceID: String] = [:]
        for device in bt {
            let uid = uidLookup(device.id)
            if let addr = BluetoothAddress.first(in: uid) ?? BluetoothAddress.first(in: device.name) {
                addressByID[device.id] = addr
                if addr == candidate.address {
                    return device
                }
            }
        }
        let wanted = foldedAudioName(candidate.name)
        guard !wanted.isEmpty else { return nil }
        let eligible = bt.filter { addressByID[$0.id] == nil }
        let exact = eligible.filter { foldedAudioName($0.name) == wanted }
        return exact.count == 1 ? exact[0] : nil
    }

    @MainActor @discardableResult
    static func close(address: String) -> Bool {
        guard let device = device(forAddress: address) else {
            NSLog("%@", "AudioBar: no paired Bluetooth device \(address)")
            return false
        }
        if !device.isConnected() { return true }
        let status = device.closeConnection()
        if status != 0 {
            NSLog("%@", "AudioBar: closeConnection \(address) failed (\(status))")
        }
        return status == 0
    }

    @MainActor @discardableResult
    static func open(address: String) -> Bool {
        guard let device = device(forAddress: address) else {
            NSLog("%@", "AudioBar: cannot open unknown Bluetooth device \(address)")
            return false
        }
        if device.isConnected() { return true }
        let status = device.openConnection()
        if status != 0 {
            NSLog("%@", "AudioBar: openConnection \(address) failed (\(status))")
        }
        return status == 0
    }

    @MainActor
    static func isConnected(address: String) -> Bool {
        device(forAddress: address)?.isConnected() ?? false
    }

    private static func device(forAddress address: String) -> IOBluetoothDevice? {
        let dashed = BluetoothAddress.dashedUpper(address)
        return dashed.isEmpty ? nil : IOBluetoothDevice(addressString: dashed)
    }

    static func sameAudioName(_ lhs: String, _ rhs: String) -> Bool {
        let l = foldedAudioName(lhs)
        let r = foldedAudioName(rhs)
        return !l.isEmpty && l == r
    }

    static func foldedAudioName(_ name: String) -> String {
        var folded = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for marker in ["'s ", "\u{2019}s "] {
            if let range = folded.range(of: marker) {
                let prefix = folded[..<range.lowerBound]
                if !prefix.isEmpty && !prefix.contains(" ") {
                    folded = String(folded[range.upperBound...])
                    break
                }
            }
        }
        while let suffix = nameSuffixes.first(where: { folded.hasSuffix($0) }) {
            folded.removeLast(suffix.count)
        }
        return folded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func looksLikeAudio(name: String, classOfDevice cod: UInt32) -> Bool {
        if ((cod >> 8) & 0x1F) == 0x04 || (cod & ((1 << 21) | (1 << 18))) != 0 {
            return true
        }
        let folded = name.lowercased()
        return audioHints.contains { folded.contains($0) }
    }
}
