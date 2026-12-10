import AudioToolbox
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
    var deferInitialBluetooth: Bool = true
    var pullOpenDelay: TimeInterval = 0.9
    var pullPollDelay: TimeInterval = 0.4
    var pullWaitTimeout: TimeInterval = 4.0
    var pullOutputOnlyGrace: TimeInterval = 2.8
    var peerReleaseSettleDelay: TimeInterval = 0.25
}

@MainActor
final class AudioModel {
    private static let controlSelectors: Set<AudioObjectPropertySelector> = [
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        kAudioDevicePropertyVolumeScalar,
        kAudioHardwareServiceDeviceProperty_VirtualMainBalance,
        kAudioDevicePropertyStereoPan,
        kAudioDevicePropertyMute,
    ]

    private(set) var snapshot = AudioSnapshot()
    var onChange: (() -> Void)?

    // HAL callbacks must stay off main queue: syncing back while main is in AudioObjectSetPropertyData deadlocks.
    private let listenerQueue = DispatchQueue(label: "com.pricefoulger.audiobar.listeners")
    nonisolated(unsafe) private var listenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var installed: Set<AudioPropertyToken> = []
    private var rejectedListeners: Set<AudioPropertyToken> = []
    private var pendingRefresh: DispatchWorkItem?
    private var pendingControlSelectors: Set<AudioObjectPropertySelector> = []
    private var controlRefreshScheduled = false
    private var pullWaitRetry: DispatchWorkItem?
    private var pullWakeHandler: (() -> Void)?
    private var cachedBT: [BluetoothTarget]?
    private var started = false
    private var pullInProgress = false
    private var config = AppConfig(peerHost: "", secret: "")
    private let peer = PeerService()
    private let deps: AudioModelDeps
    private static let lastAddressKey = "lastBluetoothAddress"

    init(deps: AudioModelDeps = AudioModelDeps()) {
        self.deps = deps
        self.listenerBlock = { [weak self] count, addresses in
            var sels: [AudioObjectPropertySelector] = []
            sels.reserveCapacity(Int(count))
            for i in 0..<Int(count) {
                sels.append(addresses[i].mSelector)
            }
            Task { @MainActor [weak self] in
                self?.handleHALChange(selectors: sels)
            }
        }
    }

    deinit {
        peer.stop()
        if let block = listenerBlock {
            for token in installed {
                Self.removeHALListener(token, queue: listenerQueue, block: block)
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        config = deps.loadConfig()
        if !config.peerHost.isEmpty {
            NSLog("%@", "AudioBar peer host \(config.peerHost)")
        }
        if deps.askPeer == nil {
            peer.start(secret: config.secret) { [weak self] address, reply in
                Task { @MainActor [weak self] in
                    guard let self else {
                        reply(false)
                        return
                    }
                    reply(self.disconnectFromPeer(address: address))
                }
            }
        }
        refresh(includeBluetooth: !deps.deferInitialBluetooth)
        if deps.deferInitialBluetooth {
            DispatchQueue.main.async { [weak self] in
                self?.refreshBluetoothOnly()
            }
        }
    }

    @discardableResult
    func reload() -> Bool {
        deps.audio.invalidateControlCache()
        return refresh(includeBluetooth: true)
    }

    func handleHALChange(selectors: [AudioObjectPropertySelector]) {
        if !selectors.isEmpty && selectors.allSatisfy({ Self.controlSelectors.contains($0) }) {
            pendingControlSelectors.formUnion(selectors)
            guard !controlRefreshScheduled else { return }
            controlRefreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let sels = self.pendingControlSelectors
                self.pendingControlSelectors.removeAll()
                self.controlRefreshScheduled = false
                self.refreshControlsOnly(selectors: sels)
            }
            return
        }
        deps.audio.invalidateControlCache()
        if let wake = pullWakeHandler, selectors.contains(kAudioHardwarePropertyDevices) {
            pullWaitRetry?.cancel()
            pullWaitRetry = nil
            pullWakeHandler = nil
            wake()
            return
        }
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.refresh(includeBluetooth: true)
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: work)
    }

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
        let targets = deps.btTargets()
        cachedBT = targets
        guard let target = BluetoothClient.resolve(device, targets: targets, uidLookup: deps.audio.deviceUID) else {
            setStatus("Couldn't find that Bluetooth device", isError: true)
            return
        }
        if deps.btClose(target.address) {
            setStatus("Disconnected")
            refresh(includeBluetooth: true)
        } else {
            setStatus("Couldn't disconnect \(target.name)", isError: true)
        }
    }

    func pullBluetooth(address: String) {
        guard !pullInProgress else { return }
        if cachedBT == nil {
            refreshBluetoothOnly()
        }
        guard let chosen = snapshot.pullCandidates.first(where: { $0.address == address })
            ?? snapshot.pullCandidates.first(where: { $0.address == snapshot.preferredPullAddress }) else {
            setStatus("No Bluetooth device to pull", isError: true)
            return
        }
        pullInProgress = true
        remember(address: chosen.address)
        setStatus("Asking the other Mac to release \(chosen.name)…")
        let ask = deps.askPeer ?? { [peer] a, h, s, cb in
            peer.askToDisconnect(address: a, peerHost: h, secret: s, completion: cb)
        }
        ask(chosen.address, config.peerHost, config.secret) { [weak self] result in
            Task { @MainActor [weak self] in
                self?.continuePull(chosen, peerResult: result)
            }
        }
    }

    func selectOutput(_ id: AudioDeviceID) {
        guard id != kAudioObjectUnknown, id != snapshot.defaultOutputID else { return }
        deps.audio.setDefaultOutput(id)
        refresh(includeBluetooth: false)
    }

    func selectInput(_ id: AudioDeviceID) {
        guard id != kAudioObjectUnknown, id != snapshot.defaultInputID else { return }
        deps.audio.setDefaultInput(id)
        refresh(includeBluetooth: false)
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
        snapshot.outputMuted = deps.audio.fastOutputMuted(deviceID: snapshot.defaultOutputID)
        onChange?()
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
        onChange?()
    }

    func refreshLoginItemStatus() {
        let prev = (snapshot.launchAtLogin, snapshot.launchApprovalRequired)
        applyLoginState()
        if prev != (snapshot.launchAtLogin, snapshot.launchApprovalRequired) {
            onChange?()
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @discardableResult
    func disconnectFromPeer(address: String) -> Bool {
        let targets = deps.btTargets()
        cachedBT = targets
        guard targets.contains(where: { $0.address == address }) else {
            NSLog("%@", "AudioBar peer asked to disconnect \(address), which is not paired here")
            return false
        }
        NSLog("%@", "AudioBar peer asked to disconnect \(address)")
        if deps.btClose(address) {
            setStatus("Disconnected")
            refresh(includeBluetooth: true)
            return true
        }
        setStatus("Couldn't disconnect.", isError: true)
        return false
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

    func refreshControlsOnly(selectors: Set<AudioObjectPropertySelector>) {
        var next = snapshot
        let volChanged = selectors.contains(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
            || selectors.contains(kAudioDevicePropertyVolumeScalar)
        let balChanged = selectors.contains(kAudioHardwareServiceDeviceProperty_VirtualMainBalance)
            || selectors.contains(kAudioDevicePropertyStereoPan)
        let muteChanged = selectors.contains(kAudioDevicePropertyMute)
        if volChanged {
            next.outputVolume = deps.audio.fastOutputVolume(deviceID: next.defaultOutputID)
            if next.inputVolumeEnabled || next.inputVolume != nil {
                next.inputVolume = deps.audio.inputControls(deviceID: next.defaultInputID).volume
            }
        }
        if balChanged || (volChanged && next.balanceEnabled) {
            next.balance = deps.audio.fastOutputBalance(deviceID: next.defaultOutputID)
        }
        if muteChanged {
            next.outputMuted = deps.audio.fastOutputMuted(deviceID: next.defaultOutputID)
        }
        if next != snapshot {
            snapshot = next
            onChange?()
        }
    }

    private func refreshBluetoothOnly() {
        let targets = deps.btTargets()
        cachedBT = targets
        var next = snapshot
        applyBluetoothFields(&next, targets: targets)
        if next != snapshot {
            snapshot = next
            onChange?()
        }
    }

    @discardableResult
    private func refresh(includeBluetooth: Bool) -> Bool {
        let defOut = deps.audio.defaultOutputDevice()
        let defIn = deps.audio.defaultInputDevice()
        let (outputs, inputs) = deps.audio.allDevices(defaultOutput: defOut, defaultInput: defIn)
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
        let targets = includeBluetooth ? deps.btTargets() : (cachedBT ?? [])
        if includeBluetooth {
            cachedBT = targets
        }
        applyBluetoothFields(&next, targets: targets)
        let previous = snapshot
        snapshot = next
        applyLoginState()
        if deps.registerHALListeners {
            syncListeners(outputs, inputs, defOut, defIn)
        }
        if snapshot != previous {
            onChange?()
            return true
        }
        return false
    }

    private func applyBluetoothFields(_ snap: inout AudioSnapshot, targets: [BluetoothTarget]) {
        let uid = deps.audio.deviceUID
        if let cur = snap.outputs.first(where: { $0.id == snap.defaultOutputID && $0.isBluetooth }),
           let t = BluetoothClient.resolve(cur, targets: targets, uidLookup: uid) {
            remember(address: t.address)
        }
        let btListed = (snap.outputs + snap.inputs).filter(\.isBluetooth)
        let candidates = BluetoothClient.pullCandidates(targets: targets, coreAudioNames: btListed.map(\.name))
        snap.pullCandidates = candidates
        snap.preferredPullAddress = preferredAddress(among: candidates)
        let groups = Set(btListed.map { dev -> String in
            if let r = BluetoothClient.resolve(dev, targets: targets, uidLookup: uid) {
                return r.address
            }
            let f = BluetoothClient.foldedAudioName(dev.name)
            return f.isEmpty ? "id:\(dev.id)" : "name:\(f)"
        })
        snap.perRowDisconnectIDs = groups.count > 1 ? Set(btListed.map(\.id)) : []
        snap.showColumnDisconnect = snap.perRowDisconnectIDs.isEmpty
        let outBT = snap.outputs.first { $0.id == snap.defaultOutputID }?.isBluetooth ?? false
        let inBT = snap.inputs.first { $0.id == snap.defaultInputID }?.isBluetooth ?? false
        snap.columnDisconnectEnabled = (outBT || inBT) && !pullInProgress
        snap.pullInProgress = pullInProgress
        snap.pullEnabled = !candidates.isEmpty && !pullInProgress
    }

    private func preferredAddress(among candidates: [PullCandidate]) -> String {
        let saved = deps.defaults.string(forKey: Self.lastAddressKey) ?? ""
        if candidates.contains(where: { $0.address == saved }) { return saved }
        if let bose = candidates.first(where: { $0.name.range(of: "bose nc 700", options: .caseInsensitive) != nil }) {
            return bose.address
        }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.connectLocally(candidate, peerNote: note)
            }
        } else {
            connectLocally(candidate, peerNote: note)
        }
    }

    private func connectLocally(_ candidate: PullCandidate, peerNote: String) {
        setStatus("\(peerNote). Connecting…")
        scheduleOpen(candidate, peerNote: peerNote, opensLeft: 3)
    }

    private func scheduleOpen(_ candidate: PullCandidate, peerNote: String, opensLeft: Int) {
        refresh(includeBluetooth: false)
        if deps.btIsConnected(candidate.address) || snapshotMatch(candidate) != nil {
            beginWaitForAudioDevice(candidate, peerNote: peerNote)
            return
        }
        _ = deps.btOpen(candidate.address)
        DispatchQueue.main.asyncAfter(deadline: .now() + deps.pullOpenDelay) { [weak self] in
            guard let self else { return }
            self.refresh(includeBluetooth: false)
            if self.deps.btIsConnected(candidate.address) || self.snapshotMatch(candidate) != nil || opensLeft <= 1 {
                self.beginWaitForAudioDevice(candidate, peerNote: peerNote)
            } else {
                self.scheduleOpen(candidate, peerNote: peerNote, opensLeft: opensLeft - 1)
            }
        }
    }

    private func beginWaitForAudioDevice(_ candidate: PullCandidate, peerNote: String) {
        let now = CFAbsoluteTimeGetCurrent()
        waitForAudioDevice(
            candidate,
            peerNote: peerNote,
            deadline: now + deps.pullWaitTimeout,
            outputOnlyAfter: now + deps.pullOutputOnlyGrace
        )
    }

    private func waitForAudioDevice(
        _ candidate: PullCandidate,
        peerNote: String,
        deadline: CFAbsoluteTime,
        outputOnlyAfter: CFAbsoluteTime
    ) {
        pullWaitRetry?.cancel()
        pullWaitRetry = nil
        pullWakeHandler = nil
        refresh(includeBluetooth: false)
        let match = snapshotMatch(candidate)
        let outReady = match?.output != nil
        let inReady = match?.input != nil
        let now = CFAbsoluteTimeGetCurrent()
        let done = now >= deadline || (outReady && inReady) || (outReady && now >= outputOnlyAfter)
        guard done else {
            let nextStep: () -> Void = { [weak self] in
                self?.waitForAudioDevice(candidate, peerNote: peerNote, deadline: deadline, outputOnlyAfter: outputOnlyAfter)
            }
            pullWakeHandler = nextStep
            let work = DispatchWorkItem(block: nextStep)
            pullWaitRetry = work
            let waitSlice = min(deps.pullPollDelay, max(0.01, deadline - now))
            DispatchQueue.main.asyncAfter(deadline: .now() + waitSlice, execute: work)
            return
        }
        if let out = match?.output {
            deps.audio.setDefaultOutput(out.id)
        }
        if let inp = match?.input {
            deps.audio.setDefaultInput(inp.id)
        }
        pullInProgress = false
        refresh(includeBluetooth: true)
        let ok = outReady || inReady || deps.btIsConnected(candidate.address)
        let msg = ok ? "Connected" : "Couldn't connect."
        setStatus(peerNote.isEmpty ? msg : "\(peerNote). \(msg)", isError: !ok)
    }

    private func snapshotMatch(_ candidate: PullCandidate) -> (output: AudioDevice?, input: AudioDevice?)? {
        let out = BluetoothClient.match(candidate, devices: snapshot.outputs, uidLookup: deps.audio.deviceUID)
        let inp = BluetoothClient.match(candidate, devices: snapshot.inputs, uidLookup: deps.audio.deviceUID)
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
            if st == noErr {
                installed.insert(t)
            } else {
                rejectedListeners.insert(t)
                NSLog("%@", "AudioBar: add listener failed (\(st))")
            }
        }
    }

    private nonisolated static func removeHALListener(_ token: AudioPropertyToken, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
        var addr = AudioObjectPropertyAddress(mSelector: token.selector, mScope: token.scope, mElement: token.element)
        AudioObjectRemovePropertyListenerBlock(token.objectID, &addr, queue, block)
    }
}
