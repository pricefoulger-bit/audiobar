import CoreAudio
import Foundation
import ServiceManagement

struct AudioModelDeps {
    var hal: any HALBackend = CoreAudioSystem.liveBackend
    var btTargets: () -> [BluetoothTarget] = { BluetoothClient.targets() }
    var btClose: (String) -> Bool = { BluetoothClient.close(address: $0) }
    var btOpen: (String) -> Bool = { BluetoothClient.open(address: $0) }
    var btIsConnected: (String) -> Bool = { BluetoothClient.isConnected(address: $0) }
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

/// Owns the snapshot the panel renders and the HAL listeners that keep it current.
/// Listener callbacks hop to the main queue; they do not call CoreAudio themselves.
@MainActor
final class AudioModel {
    private(set) var snapshot = AudioSnapshot()
    var onChange: (() -> Void)?

    /// HAL callbacks must not run on the main queue: a synchronous bounce back to main while
    /// main is inside `AudioObjectSetPropertyData` can deadlock.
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
    private static let lastNameKey = "lastBluetoothName"

    init(deps: AudioModelDeps = AudioModelDeps()) {
        self.deps = deps
        self.listenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !started else { return }
        started = true
        config = deps.loadConfig()
        if !config.peerHost.isEmpty {
            NSLog("%@", "AudioBar peer host \(config.peerHost)")
        }
        if deps.askPeer == nil {
            peer.start(secret: config.secret) { [weak self] address in
                Task { @MainActor [weak self] in
                    self?.disconnectFromPeer(address: address)
                }
            }
        }
        refresh()
        if deps.registerHALListeners {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.refresh()
            }
        }
    }

    func reload() {
        dispatchPrecondition(condition: .onQueue(.main))
        refresh()
    }

    func disconnectCurrentBluetooth() {
        dispatchPrecondition(condition: .onQueue(.main))
        let output = snapshot.outputs.first { $0.id == snapshot.defaultOutputID }
        let input = snapshot.inputs.first { $0.id == snapshot.defaultInputID }
        let device = (output?.isBluetooth == true ? output : nil) ?? (input?.isBluetooth == true ? input : nil)
        guard let device else {
            setStatus("Current device is not Bluetooth", isError: true)
            return
        }
        disconnectBluetooth(deviceID: device.id)
    }

    func disconnectBluetooth(deviceID: AudioDeviceID) {
        dispatchPrecondition(condition: .onQueue(.main))
        let device = (snapshot.outputs + snapshot.inputs).first { $0.id == deviceID }
        guard let device else { return }
        let targets = deps.btTargets()
        let hal = deps.hal
        guard let target = BluetoothClient.resolve(device, targets: targets, uidLookup: { CoreAudioSystem.deviceUID($0, backend: hal) }) else {
            setStatus("Couldn't find that Bluetooth device", isError: true)
            return
        }
        closeLocally(target.address, name: target.name)
    }

    func pullBluetooth(address: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !pullInProgress else { return }
        let chosen = snapshot.pullCandidates.first { $0.address == address }
            ?? snapshot.pullCandidates.first { $0.address == snapshot.preferredPullAddress }
        guard let chosen else {
            setStatus("No Bluetooth device to pull", isError: true)
            return
        }
        pullInProgress = true
        remember(address: chosen.address, name: chosen.name)
        setStatus("Asking the other Mac to release \(chosen.name)…", isError: false)
        let peerHost = config.peerHost
        let secret = config.secret
        let ask = deps.askPeer ?? { [peer] addr, host, sec, cb in
            peer.askToDisconnect(address: addr, peerHost: host, secret: sec, completion: cb)
        }
        ask(chosen.address, peerHost, secret) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.continuePull(chosen, peerResult: result)
            }
        }
    }

    func selectOutput(_ id: AudioDeviceID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard id != kAudioObjectUnknown, id != snapshot.defaultOutputID else { return }
        CoreAudioSystem.setDefaultOutput(id, backend: deps.hal)
        refresh()
    }

    func selectInput(_ id: AudioDeviceID) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard id != kAudioObjectUnknown, id != snapshot.defaultInputID else { return }
        CoreAudioSystem.setDefaultInput(id, backend: deps.hal)
        refresh()
    }

    func setOutputVolume(_ volume: Float) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard snapshot.outputVolumeEnabled else { return }
        let volume = clampUnit(volume)
        CoreAudioSystem.setOutputVolume(volume, balance: snapshot.balance ?? 0.5, deviceID: snapshot.defaultOutputID, backend: deps.hal)
        snapshot.outputVolume = volume
        publish()
    }

    func setBalance(_ pan: Float) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard snapshot.balanceEnabled else { return }
        let pan = clampUnit(pan)
        CoreAudioSystem.setBalance(pan, deviceID: snapshot.defaultOutputID, backend: deps.hal)
        snapshot.balance = pan
        publish()
    }

    func setOutputMuted(_ muted: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard snapshot.outputMuteEnabled else { return }
        CoreAudioSystem.setOutputMuted(muted, deviceID: snapshot.defaultOutputID, backend: deps.hal)
        refresh()
    }

    func setInputVolume(_ volume: Float) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard snapshot.inputVolumeEnabled else { return }
        let volume = clampUnit(volume)
        CoreAudioSystem.setInputVolume(volume, deviceID: snapshot.defaultInputID, backend: deps.hal)
        snapshot.inputVolume = volume
        publish()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        do {
            if enabled {
                try deps.registerLogin()
            } else {
                try deps.unregisterLogin()
            }
            snapshot.loginMessage = nil
        } catch {
            snapshot.loginMessage = error.localizedDescription
        }
        applyLoginState()
        publish()
    }

    func refreshLoginItemStatus() {
        dispatchPrecondition(condition: .onQueue(.main))
        let previous = (snapshot.launchAtLogin, snapshot.launchApprovalRequired)
        applyLoginState()
        if previous != (snapshot.launchAtLogin, snapshot.launchApprovalRequired) {
            publish()
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    deinit {
        peer.stop()
        if let block = listenerBlock {
            let queue = listenerQueue
            for token in installed {
                var address = AudioObjectPropertyAddress(
                    mSelector: token.selector,
                    mScope: token.scope,
                    mElement: token.element
                )
                AudioObjectRemovePropertyListenerBlock(token.objectID, &address, queue, block)
            }
        }
    }

    // MARK: - Refresh

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refresh()
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func refresh() {
        dispatchPrecondition(condition: .onQueue(.main))
        let hal = deps.hal
        let outputs = CoreAudioSystem.devices(direction: .output, backend: hal)
        let inputs = CoreAudioSystem.devices(direction: .input, backend: hal)
        let defaultOutput = CoreAudioSystem.defaultOutputDevice(backend: hal)
        let defaultInput = CoreAudioSystem.defaultInputDevice(backend: hal)
        let output = CoreAudioSystem.outputControls(deviceID: defaultOutput, backend: hal)
        let input = CoreAudioSystem.inputControls(deviceID: defaultInput, backend: hal)

        if outputs.map(\.id) != snapshot.outputs.map(\.id) || inputs.map(\.id) != snapshot.inputs.map(\.id) {
            NSLog("%@", "AudioBar outputs: \(outputs.map(\.name).joined(separator: ", "))")
            NSLog("%@", "AudioBar inputs: \(inputs.map(\.name).joined(separator: ", "))")
        }

        var next = snapshot
        next.outputs = outputs
        next.inputs = inputs
        next.defaultOutputID = defaultOutput
        next.defaultInputID = defaultInput
        next.outputVolume = output.volume
        next.outputVolumeEnabled = output.volumeWritable
        next.balance = output.balance
        next.balanceEnabled = output.balanceWritable
        next.outputMuted = output.muted
        next.outputMuteEnabled = output.muteWritable
        next.inputVolume = input.volume
        next.inputVolumeEnabled = input.volumeWritable
        applyBluetoothFields(&next, outputs: outputs, inputs: inputs, defaultOutput: defaultOutput, defaultInput: defaultInput)
        let previous = snapshot
        snapshot = next
        applyLoginState()
        if deps.registerHALListeners {
            syncListeners(outputs: outputs, inputs: inputs, defaultOutput: defaultOutput, defaultInput: defaultInput)
        }
        if snapshot != previous {
            publish()
        }
    }

    private func applyBluetoothFields(
        _ snapshot: inout AudioSnapshot,
        outputs: [AudioDevice],
        inputs: [AudioDevice],
        defaultOutput: AudioDeviceID,
        defaultInput: AudioDeviceID
    ) {
        let targets = deps.btTargets()
        let hal = deps.hal
        if let current = outputs.first(where: { $0.id == defaultOutput && $0.isBluetooth }),
           let target = BluetoothClient.resolve(current, targets: targets, uidLookup: { CoreAudioSystem.deviceUID($0, backend: hal) }) {
            remember(address: target.address, name: target.name)
        }
        let names = (outputs + inputs).filter(\.isBluetooth).map(\.name)
        let candidates = BluetoothClient.pullCandidates(targets: targets, coreAudioNames: names)
        snapshot.pullCandidates = candidates
        snapshot.preferredPullAddress = preferredAddress(among: candidates)
        let perRow = perRowDisconnectIDs(outputs: outputs, inputs: inputs, targets: targets)
        snapshot.perRowDisconnectIDs = perRow
        snapshot.showColumnDisconnect = perRow.isEmpty
        let outputIsBluetooth = outputs.first { $0.id == defaultOutput }?.isBluetooth ?? false
        let inputIsBluetooth = inputs.first { $0.id == defaultInput }?.isBluetooth ?? false
        snapshot.columnDisconnectEnabled = (outputIsBluetooth || inputIsBluetooth) && !pullInProgress
        snapshot.pullInProgress = pullInProgress
        snapshot.pullEnabled = !candidates.isEmpty && !pullInProgress
    }

    private func perRowDisconnectIDs(outputs: [AudioDevice], inputs: [AudioDevice], targets: [BluetoothTarget]) -> Set<AudioDeviceID> {
        let listed = (outputs + inputs).filter(\.isBluetooth)
        let hal = deps.hal
        var groups: [String: [AudioDeviceID]] = [:]
        for device in listed {
            let key: String
            if let resolved = BluetoothClient.resolve(device, targets: targets, uidLookup: { CoreAudioSystem.deviceUID($0, backend: hal) }) {
                key = resolved.address
            } else {
                let folded = BluetoothClient.foldedAudioName(device.name)
                key = folded.isEmpty ? "id:\(device.id)" : "name:\(folded)"
            }
            groups[key, default: []].append(device.id)
        }
        guard groups.count > 1 else { return [] }
        return Set(listed.map(\.id))
    }

    private func preferredAddress(among candidates: [PullCandidate]) -> String {
        let saved = deps.defaults.string(forKey: Self.lastAddressKey) ?? ""
        if candidates.contains(where: { $0.address == saved }) {
            return saved
        }
        if let bose = candidates.first(where: { $0.name.range(of: "bose nc 700", options: .caseInsensitive) != nil }) {
            return bose.address
        }
        return candidates.first?.address ?? ""
    }

    private func remember(address: String, name: String) {
        let defaults = deps.defaults
        guard defaults.string(forKey: Self.lastAddressKey) != address else { return }
        defaults.set(address, forKey: Self.lastAddressKey)
        defaults.set(name, forKey: Self.lastNameKey)
    }

    private func closeLocally(_ address: String, name: String) {
        if deps.btClose(address) {
            setStatus("Disconnected", isError: false)
            refresh()
        } else {
            setStatus("Couldn't disconnect \(name)", isError: true)
        }
    }

    func disconnectFromPeer(address: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        let known = deps.btTargets().contains { $0.address == address }
        guard known else {
            NSLog("%@", "AudioBar peer asked to disconnect \(address), which is not paired here")
            return
        }
        NSLog("%@", "AudioBar peer asked to disconnect \(address)")
        if deps.btClose(address) {
            setStatus("Disconnected", isError: false)
            refresh()
        } else {
            setStatus("Couldn't disconnect.", isError: true)
        }
    }

    private func continuePull(_ candidate: PullCandidate, peerResult: PeerAskResult) {
        switch peerResult {
        case .released:
            let note = "Other Mac released it"
            setStatus(note, isError: false)
            let delay = deps.peerReleaseSettleDelay
            if delay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.connectLocally(candidate, peerNote: note)
                }
            } else {
                connectLocally(candidate, peerNote: note)
            }
        case .unreachable:
            let note = "Other Mac didn't respond"
            setStatus(note, isError: false)
            connectLocally(candidate, peerNote: note)
        case .refused:
            let note = "Other Mac refused the request"
            setStatus(note, isError: true)
            connectLocally(candidate, peerNote: note)
        }
    }

    private func connectLocally(_ candidate: PullCandidate, peerNote: String) {
        setStatus("\(peerNote). Connecting…", isError: false)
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
            let connected = self.deps.btIsConnected(candidate.address) || self.coreAudioMatch(candidate) != nil
            if connected || opensLeft <= 1 {
                self.waitForAudioDevice(candidate, peerNote: peerNote, remaining: 10)
            } else {
                self.scheduleOpen(candidate, peerNote: peerNote, opensLeft: opensLeft - 1)
            }
        }
    }

    private func waitForAudioDevice(_ candidate: PullCandidate, peerNote: String, remaining: Int) {
        refresh()
        let match = coreAudioMatch(candidate)
        let outputReady = match?.output != nil
        let inputReady = match?.input != nil
        let done = remaining <= 0 || (outputReady && inputReady) || (outputReady && remaining <= 3)
        guard done else {
            DispatchQueue.main.asyncAfter(deadline: .now() + deps.pullPollDelay) { [weak self] in
                self?.waitForAudioDevice(candidate, peerNote: peerNote, remaining: remaining - 1)
            }
            return
        }
        if let output = match?.output {
            CoreAudioSystem.setDefaultOutput(output.id, backend: deps.hal)
        }
        if let input = match?.input {
            CoreAudioSystem.setDefaultInput(input.id, backend: deps.hal)
        }
        pullInProgress = false
        refresh()
        let connected = outputReady || inputReady || deps.btIsConnected(candidate.address)
        if connected {
            setStatus(peerNote.isEmpty ? "Connected" : "\(peerNote). Connected", isError: false)
        } else {
            setStatus(peerNote.isEmpty ? "Couldn't connect." : "\(peerNote). Couldn't connect.", isError: true)
        }
    }

    private func coreAudioMatch(_ candidate: PullCandidate) -> (output: AudioDevice?, input: AudioDevice?)? {
        let hal = deps.hal
        let outputs = CoreAudioSystem.devices(direction: .output, backend: hal)
        let inputs = CoreAudioSystem.devices(direction: .input, backend: hal)
        let output = BluetoothClient.match(candidate, devices: outputs, uidLookup: { CoreAudioSystem.deviceUID($0, backend: hal) })
        let input = BluetoothClient.match(candidate, devices: inputs, uidLookup: { CoreAudioSystem.deviceUID($0, backend: hal) })
        if output == nil && input == nil { return nil }
        return (output, input)
    }

    func setStatus(_ text: String, isError: Bool = false) {
        snapshot.statusText = text
        snapshot.statusIsError = isError
        snapshot.pullInProgress = pullInProgress
        snapshot.pullEnabled = !snapshot.pullCandidates.isEmpty && !pullInProgress
        let outputIsBluetooth = snapshot.outputs.first { $0.id == snapshot.defaultOutputID }?.isBluetooth ?? false
        let inputIsBluetooth = snapshot.inputs.first { $0.id == snapshot.defaultInputID }?.isBluetooth ?? false
        snapshot.columnDisconnectEnabled = (outputIsBluetooth || inputIsBluetooth) && !pullInProgress
        publish()
    }

    private func publish() {
        onChange?()
    }

    private func applyLoginState() {
        switch deps.loginStatus() {
        case .enabled:
            snapshot.launchAtLogin = true
            snapshot.launchApprovalRequired = false
        case .requiresApproval:
            snapshot.launchAtLogin = true
            snapshot.launchApprovalRequired = true
        case .notRegistered, .notFound:
            snapshot.launchAtLogin = false
            snapshot.launchApprovalRequired = false
        @unknown default:
            snapshot.launchAtLogin = false
            snapshot.launchApprovalRequired = false
        }
    }

    // MARK: - Listeners

    private func syncListeners(
        outputs: [AudioDevice],
        inputs: [AudioDevice],
        defaultOutput: AudioDeviceID,
        defaultInput: AudioDeviceID
    ) {
        let needed = CoreAudioSystem.observationTokens(
            outputs: outputs,
            inputs: inputs,
            defaultOutput: defaultOutput,
            defaultInput: defaultInput
        )
        rejectedListeners.formIntersection(needed)
        for token in installed.subtracting(needed) {
            removeListener(token)
        }
        for token in needed.subtracting(installed) {
            addListener(token)
        }
    }

    private func addListener(_ token: AudioPropertyToken) {
        if rejectedListeners.contains(token) {
            return
        }
        var address = AudioObjectPropertyAddress(
            mSelector: token.selector,
            mScope: token.scope,
            mElement: token.element
        )
        guard let block = listenerBlock, AudioObjectHasProperty(token.objectID, &address) else { return }
        let status = AudioObjectAddPropertyListenerBlock(token.objectID, &address, listenerQueue, block)
        if status == noErr {
            installed.insert(token)
        } else {
            rejectedListeners.insert(token)
            NSLog("%@", "AudioBar: add listener failed (\(status))")
        }
    }

    private func removeListener(_ token: AudioPropertyToken) {
        var address = AudioObjectPropertyAddress(
            mSelector: token.selector,
            mScope: token.scope,
            mElement: token.element
        )
        if let block = listenerBlock {
            AudioObjectRemovePropertyListenerBlock(token.objectID, &address, listenerQueue, block)
        }
        installed.remove(token)
    }
}
