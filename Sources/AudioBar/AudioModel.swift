import CoreAudio
import Foundation
import ServiceManagement

struct AudioModelDeps {
    var audio = CoreAudioSystem.live
    var btTargets: @MainActor () -> [BluetoothTarget] = { BluetoothClient.targets() }
    var btClose: @MainActor (String) -> Bool = { BluetoothClient.close(address: $0) }
    var btOpen: @MainActor (String) -> Bool = { BluetoothClient.open(address: $0) }
    var btIsConnected: @MainActor (String) -> Bool = { BluetoothClient.isConnected(address: $0) }
    var loadConfig: () -> AppConfig = { AppConfig.load() }
    var askPeer: ((String, String, String, @escaping @Sendable (PeerAskResult) -> Void) -> Void)?
    var defaults: UserDefaults = .standard
    var loginStatus: () -> SMAppService.Status = { SMAppService.mainApp.status }
    var registerLogin: () throws -> Void = { try SMAppService.mainApp.register() }
    var unregisterLogin: () throws -> Void = { try SMAppService.mainApp.unregister() }
    var registerHALListeners: Bool = true
    var pullOpenDelay: TimeInterval = 0.9
    var pullPollDelay: TimeInterval = 0.4
    var peerReleaseSettleDelay: TimeInterval = 0.25
}

@MainActor
final class AudioModel {
    private(set) var snapshot = AudioSnapshot()
    var onChange: (() -> Void)?

    // HAL callbacks must stay off main queue: syncing back while main is in AudioObjectSetPropertyData deadlocks.
    private let listenerQueue = DispatchQueue(label: "com.pricefoulger.audiobar.listeners")
    nonisolated(unsafe) private var listenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var installed: Set<AudioPropertyToken> = []
    private var rejectedListeners: Set<AudioPropertyToken> = []
    private var pendingRefresh: DispatchWorkItem?
    private var started = false
    private var pullInProgress = false
    private var config = AppConfig(peerHost: "", secret: "")
    private let peer = PeerService()
    private let deps: AudioModelDeps
    private static let lastAddressKey = "lastBluetoothAddress"

    init(deps: AudioModelDeps = AudioModelDeps()) {
        self.deps = deps
        self.listenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.scheduleRefresh() }
        }
    }

    deinit {
        peer.stop()
        if let block = listenerBlock {
            for token in installed { Self.removeHALListener(token, queue: listenerQueue, block: block) }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        config = deps.loadConfig()
        if !config.peerHost.isEmpty { NSLog("%@", "AudioBar peer host \(config.peerHost)") }
        if deps.askPeer == nil {
            peer.start(secret: config.secret) { [weak self] address in
                Task { @MainActor [weak self] in self?.disconnectFromPeer(address: address) }
            }
        }
        refresh()
        if deps.registerHALListeners {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.refresh() }
        }
    }

    func reload() { refresh() }

    func disconnectCurrentBluetooth() {
        let out = snapshot.outputs.first { $0.id == snapshot.defaultOutputID }
        let inp = snapshot.inputs.first { $0.id == snapshot.defaultInputID }
        guard let device = (out?.isBluetooth == true ? out : nil) ?? (inp?.isBluetooth == true ? inp : nil) else {
            setStatus("Current device is not Bluetooth", isError: true)
            return
        }
        disconnectBluetooth(deviceID: device.id)
    }

    func disconnectBluetooth(deviceID: AudioDeviceID) {
        guard let device = (snapshot.outputs + snapshot.inputs).first(where: { $0.id == deviceID }) else { return }
        guard let target = BluetoothClient.resolve(device, targets: deps.btTargets(), uidLookup: deps.audio.deviceUID) else {
            setStatus("Couldn't find that Bluetooth device", isError: true)
            return
        }
        if deps.btClose(target.address) {
            setStatus("Disconnected")
            refresh()
        } else {
            setStatus("Couldn't disconnect \(target.name)", isError: true)
        }
    }

    func pullBluetooth(address: String) {
        guard !pullInProgress else { return }
        guard let chosen = snapshot.pullCandidates.first(where: { $0.address == address })
            ?? snapshot.pullCandidates.first(where: { $0.address == snapshot.preferredPullAddress }) else {
            setStatus("No Bluetooth device to pull", isError: true)
            return
        }
        pullInProgress = true
        remember(address: chosen.address)
        setStatus("Asking the other Mac to release \(chosen.name)…")
        let ask = deps.askPeer ?? { [peer] a, h, s, cb in peer.askToDisconnect(address: a, peerHost: h, secret: s, completion: cb) }
        ask(chosen.address, config.peerHost, config.secret) { [weak self] result in
            Task { @MainActor [weak self] in self?.continuePull(chosen, peerResult: result) }
        }
    }

    func selectOutput(_ id: AudioDeviceID) {
        guard id != kAudioObjectUnknown, id != snapshot.defaultOutputID else { return }
        deps.audio.setDefaultOutput(id)
        refresh()
    }

    func selectInput(_ id: AudioDeviceID) {
        guard id != kAudioObjectUnknown, id != snapshot.defaultInputID else { return }
        deps.audio.setDefaultInput(id)
        refresh()
    }

    func setOutputVolume(_ volume: Float) {
        guard snapshot.outputVolumeEnabled else { return }
        let v = clampUnit(volume)
        deps.audio.setOutputVolume(v, balance: snapshot.balance ?? 0.5, deviceID: snapshot.defaultOutputID)
        snapshot.outputVolume = v
        onChange?()
    }

    func setBalance(_ pan: Float) {
        guard snapshot.balanceEnabled else { return }
        let p = clampUnit(pan)
        deps.audio.setBalance(p, deviceID: snapshot.defaultOutputID)
        snapshot.balance = p
        onChange?()
    }

    func setOutputMuted(_ muted: Bool) {
        guard snapshot.outputMuteEnabled else { return }
        deps.audio.setOutputMuted(muted, deviceID: snapshot.defaultOutputID)
        refresh()
    }

    func setInputVolume(_ volume: Float) {
        guard snapshot.inputVolumeEnabled else { return }
        let v = clampUnit(volume)
        deps.audio.setInputVolume(v, deviceID: snapshot.defaultInputID)
        snapshot.inputVolume = v
        onChange?()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try enabled ? deps.registerLogin() : deps.unregisterLogin()
            snapshot.loginMessage = nil
        } catch {
            snapshot.loginMessage = error.localizedDescription
        }
        applyLoginState()
        onChange?()
    }

    func refreshLoginItemStatus() {
        let prev = (snapshot.launchAtLogin, snapshot.launchApprovalRequired)
        applyLoginState()
        if prev != (snapshot.launchAtLogin, snapshot.launchApprovalRequired) { onChange?() }
    }

    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    func disconnectFromPeer(address: String) {
        guard deps.btTargets().contains(where: { $0.address == address }) else {
            NSLog("%@", "AudioBar peer asked to disconnect \(address), which is not paired here")
            return
        }
        NSLog("%@", "AudioBar peer asked to disconnect \(address)")
        if deps.btClose(address) { setStatus("Disconnected"); refresh() }
        else { setStatus("Couldn't disconnect.", isError: true) }
    }

    func setStatus(_ text: String, isError: Bool = false) {
        snapshot.statusText = text
        snapshot.statusIsError = isError
        snapshot.pullInProgress = pullInProgress
        snapshot.pullEnabled = !snapshot.pullCandidates.isEmpty && !pullInProgress
        let outBT = snapshot.outputs.first { $0.id == snapshot.defaultOutputID }?.isBluetooth ?? false
        let inBT = snapshot.inputs.first { $0.id == snapshot.defaultInputID }?.isBluetooth ?? false
        snapshot.columnDisconnectEnabled = (outBT || inBT) && !pullInProgress
        onChange?()
    }

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func refresh() {
        let outputs = deps.audio.devices(direction: .output)
        let inputs = deps.audio.devices(direction: .input)
        let defOut = deps.audio.defaultOutputDevice()
        let defIn = deps.audio.defaultInputDevice()
        let outCtrl = deps.audio.outputControls(deviceID: defOut)
        let inCtrl = deps.audio.inputControls(deviceID: defIn)

        if outputs.map(\.id) != snapshot.outputs.map(\.id) || inputs.map(\.id) != snapshot.inputs.map(\.id) {
            NSLog("%@", "AudioBar outputs: \(outputs.map(\.name).joined(separator: ", "))")
            NSLog("%@", "AudioBar inputs: \(inputs.map(\.name).joined(separator: ", "))")
        }

        var next = snapshot
        next.outputs = outputs
        next.inputs = inputs
        next.defaultOutputID = defOut
        next.defaultInputID = defIn
        next.outputVolume = outCtrl.volume
        next.outputVolumeEnabled = outCtrl.volumeWritable
        next.balance = outCtrl.balance
        next.balanceEnabled = outCtrl.balanceWritable
        next.outputMuted = outCtrl.muted
        next.outputMuteEnabled = outCtrl.muteWritable
        next.inputVolume = inCtrl.volume
        next.inputVolumeEnabled = inCtrl.volumeWritable
        applyBluetoothFields(&next, outputs: outputs, inputs: inputs, defOut: defOut, defIn: defIn)
        let previous = snapshot
        snapshot = next
        applyLoginState()
        if deps.registerHALListeners { syncListeners(outputs, inputs, defOut, defIn) }
        if snapshot != previous { onChange?() }
    }

    private func applyBluetoothFields(_ snap: inout AudioSnapshot, outputs: [AudioDevice], inputs: [AudioDevice], defOut: AudioDeviceID, defIn: AudioDeviceID) {
        let targets = deps.btTargets()
        let uid = deps.audio.deviceUID
        if let cur = outputs.first(where: { $0.id == defOut && $0.isBluetooth }),
           let t = BluetoothClient.resolve(cur, targets: targets, uidLookup: uid) {
            remember(address: t.address)
        }
        let btListed = (outputs + inputs).filter(\.isBluetooth)
        let candidates = BluetoothClient.pullCandidates(targets: targets, coreAudioNames: btListed.map(\.name))
        snap.pullCandidates = candidates
        snap.preferredPullAddress = preferredAddress(among: candidates)
        let groups = Set(btListed.map { dev -> String in
            if let r = BluetoothClient.resolve(dev, targets: targets, uidLookup: uid) { return r.address }
            let f = BluetoothClient.foldedAudioName(dev.name)
            return f.isEmpty ? "id:\(dev.id)" : "name:\(f)"
        })
        snap.perRowDisconnectIDs = groups.count > 1 ? Set(btListed.map(\.id)) : []
        snap.showColumnDisconnect = snap.perRowDisconnectIDs.isEmpty
        let outBT = outputs.first { $0.id == defOut }?.isBluetooth ?? false
        let inBT = inputs.first { $0.id == defIn }?.isBluetooth ?? false
        snap.columnDisconnectEnabled = (outBT || inBT) && !pullInProgress
        snap.pullInProgress = pullInProgress
        snap.pullEnabled = !candidates.isEmpty && !pullInProgress
    }

    private func preferredAddress(among candidates: [PullCandidate]) -> String {
        let saved = deps.defaults.string(forKey: Self.lastAddressKey) ?? ""
        if candidates.contains(where: { $0.address == saved }) { return saved }
        if let bose = candidates.first(where: { $0.name.range(of: "bose nc 700", options: .caseInsensitive) != nil }) { return bose.address }
        return candidates.first?.address ?? ""
    }

    private func remember(address: String) {
        if deps.defaults.string(forKey: Self.lastAddressKey) != address {
            deps.defaults.set(address, forKey: Self.lastAddressKey)
        }
    }

    private func continuePull(_ candidate: PullCandidate, peerResult: PeerAskResult) {
        let (note, isErr): (String, Bool) = switch peerResult {
        case .released: ("Other Mac released it", false)
        case .unreachable: ("Other Mac didn't respond", false)
        case .refused: ("Other Mac refused the request", true)
        }
        setStatus(note, isError: isErr)
        let delay = peerResult == .released ? deps.peerReleaseSettleDelay : 0
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connectLocally(candidate, peerNote: note) }
        } else {
            connectLocally(candidate, peerNote: note)
        }
    }

    private func connectLocally(_ candidate: PullCandidate, peerNote: String) {
        setStatus("\(peerNote). Connecting…")
        scheduleOpen(candidate, peerNote: peerNote, opensLeft: 3)
    }

    private func scheduleOpen(_ candidate: PullCandidate, peerNote: String, opensLeft: Int) {
        if deps.btIsConnected(candidate.address) || coreAudioMatch(candidate) != nil {
            waitForAudioDevice(candidate, peerNote: peerNote, remaining: 10)
            return
        }
        _ = deps.btOpen(candidate.address)
        DispatchQueue.main.asyncAfter(deadline: .now() + deps.pullOpenDelay) { [weak self] in
            guard let self else { return }
            if self.deps.btIsConnected(candidate.address) || self.coreAudioMatch(candidate) != nil || opensLeft <= 1 {
                self.waitForAudioDevice(candidate, peerNote: peerNote, remaining: 10)
            } else {
                self.scheduleOpen(candidate, peerNote: peerNote, opensLeft: opensLeft - 1)
            }
        }
    }

    private func waitForAudioDevice(_ candidate: PullCandidate, peerNote: String, remaining: Int) {
        refresh()
        let match = coreAudioMatch(candidate)
        let outReady = match?.output != nil, inReady = match?.input != nil
        guard remaining <= 0 || (outReady && inReady) || (outReady && remaining <= 3) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + deps.pullPollDelay) { [weak self] in
                self?.waitForAudioDevice(candidate, peerNote: peerNote, remaining: remaining - 1)
            }
            return
        }
        if let out = match?.output { deps.audio.setDefaultOutput(out.id) }
        if let inp = match?.input { deps.audio.setDefaultInput(inp.id) }
        pullInProgress = false
        refresh()
        let ok = outReady || inReady || deps.btIsConnected(candidate.address)
        let msg = ok ? "Connected" : "Couldn't connect."
        setStatus(peerNote.isEmpty ? msg : "\(peerNote). \(msg)", isError: !ok)
    }

    private func coreAudioMatch(_ candidate: PullCandidate) -> (output: AudioDevice?, input: AudioDevice?)? {
        let out = BluetoothClient.match(candidate, devices: deps.audio.devices(direction: .output), uidLookup: deps.audio.deviceUID)
        let inp = BluetoothClient.match(candidate, devices: deps.audio.devices(direction: .input), uidLookup: deps.audio.deviceUID)
        return (out == nil && inp == nil) ? nil : (out, inp)
    }

    private func applyLoginState() {
        let st = deps.loginStatus()
        snapshot.launchAtLogin = st == .enabled || st == .requiresApproval
        snapshot.launchApprovalRequired = st == .requiresApproval
    }

    private func syncListeners(_ outputs: [AudioDevice], _ inputs: [AudioDevice], _ defOut: AudioDeviceID, _ defIn: AudioDeviceID) {
        guard let block = listenerBlock else { return }
        let needed = deps.audio.observationTokens(outputs: outputs, inputs: inputs, defaultOutput: defOut, defaultInput: defIn)
        rejectedListeners.formIntersection(needed)
        for t in installed.subtracting(needed) {
            Self.removeHALListener(t, queue: listenerQueue, block: block)
            installed.remove(t)
        }
        for t in needed.subtracting(installed) where !rejectedListeners.contains(t) {
            var addr = AudioObjectPropertyAddress(mSelector: t.selector, mScope: t.scope, mElement: t.element)
            guard AudioObjectHasProperty(t.objectID, &addr) else { continue }
            let st = AudioObjectAddPropertyListenerBlock(t.objectID, &addr, listenerQueue, block)
            if st == noErr { installed.insert(t) }
            else { rejectedListeners.insert(t); NSLog("%@", "AudioBar: add listener failed (\(st))") }
        }
    }

    private nonisolated static func removeHALListener(_ token: AudioPropertyToken, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        var addr = AudioObjectPropertyAddress(mSelector: token.selector, mScope: token.scope, mElement: token.element)
        AudioObjectRemovePropertyListenerBlock(token.objectID, &addr, queue, block)
    }
}
