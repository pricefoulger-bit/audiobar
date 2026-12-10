import Foundation
import IOBluetooth

struct BluetoothTarget: Equatable, Sendable {
    var address: String
    var name: String
    var isAudio: Bool
}

enum BluetoothClient {
    private static let nameSuffixes = [" headphones", " headset", " hands-free", " hands free", " microphone"]
    private static let audioHints = ["bose", "headphone", "headset", "airpod", "speaker", "beats", "buds", "soundlink", "jabra", "sennheiser", "wh-", "qc", "audio"]

    @MainActor
    static func targets() -> [BluetoothTarget] {
        var seen: Set<String> = []
        return (IOBluetoothDevice.pairedDevices()?.compactMap { $0 as? IOBluetoothDevice } ?? []).compactMap { device in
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
        let foldedNames = coreAudioNames.map(foldedAudioName).filter { !$0.isEmpty }
        return targets.filter { target in
            if target.isAudio { return true }
            let name = foldedAudioName(target.name)
            guard !name.isEmpty else { return false }
            if foldedNames.contains(name) { return true }
            guard name.count > 3 else { return false }
            return foldedNames.contains { $0.count > 3 && ($0.contains(name) || name.contains($0)) }
        }
        .map { PullCandidate(address: $0.address, name: $0.name) }
        .sorted { lhs, rhs in
            let lBose = lhs.name.range(of: "bose nc 700", options: .caseInsensitive) != nil
            let rBose = rhs.name.range(of: "bose nc 700", options: .caseInsensitive) != nil
            return lBose != rBose ? lBose : lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func resolve(_ device: AudioDevice, targets: [BluetoothTarget], uidLookup: (AudioDeviceID) -> String = { CoreAudioSystem.live.deviceUID($0) }) -> BluetoothTarget? {
        guard device.isBluetooth else { return nil }
        if let address = BluetoothAddress.first(in: uidLookup(device.id)) ?? BluetoothAddress.first(in: device.name) {
            return targets.first { $0.address == address } ?? BluetoothTarget(address: address, name: device.name, isAudio: true)
        }
        let wanted = foldedAudioName(device.name)
        if !wanted.isEmpty, let exact = targets.first(where: { foldedAudioName($0.name) == wanted }) { return exact }
        let fuzzy = targets.filter { fuzzyAudioNameMatch($0.name, device.name) }
        return fuzzy.count == 1 ? fuzzy[0] : nil
    }

    static func match(_ candidate: PullCandidate, devices: [AudioDevice], uidLookup: (AudioDeviceID) -> String = { CoreAudioSystem.live.deviceUID($0) }) -> AudioDevice? {
        let bt = devices.filter(\.isBluetooth)
        let colon = candidate.address.replacingOccurrences(of: "-", with: ":")
        if let byUID = bt.first(where: { let u = uidLookup($0.id).lowercased(); return u.contains(candidate.address) || u.contains(colon) }) {
            return byUID
        }
        let wanted = foldedAudioName(candidate.name)
        if !wanted.isEmpty, let exact = bt.first(where: { foldedAudioName($0.name) == wanted }) { return exact }
        let fuzzy = bt.filter { fuzzyAudioNameMatch($0.name, candidate.name) }
        return fuzzy.count == 1 ? fuzzy[0] : nil
    }

    @MainActor @discardableResult
    static func close(address: String) -> Bool {
        guard let device = device(forAddress: address) else {
            NSLog("%@", "AudioBar: no paired Bluetooth device \(address)")
            return false
        }
        if !device.isConnected() { return true }
        let status = device.closeConnection()
        if status != 0 { NSLog("%@", "AudioBar: closeConnection \(address) failed (\(status))") }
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
        if status != 0 { NSLog("%@", "AudioBar: openConnection \(address) failed (\(status))") }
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
        let l = foldedAudioName(lhs), r = foldedAudioName(rhs)
        return !l.isEmpty && l == r
    }

    private static func fuzzyAudioNameMatch(_ lhs: String, _ rhs: String) -> Bool {
        let l = foldedAudioName(lhs), r = foldedAudioName(rhs)
        return l.count > 3 && r.count > 3 && (l.contains(r) || r.contains(l))
    }

    static func foldedAudioName(_ name: String) -> String {
        var folded = name.lowercased()
        while let suffix = nameSuffixes.first(where: { folded.hasSuffix($0) }) {
            folded.removeLast(suffix.count)
        }
        return folded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func looksLikeAudio(name: String, classOfDevice cod: UInt32) -> Bool {
        if ((cod >> 8) & 0x1F) == 0x04 || (cod & ((1 << 21) | (1 << 18))) != 0 { return true }
        let folded = name.lowercased()
        return audioHints.contains { folded.contains($0) }
    }
}
