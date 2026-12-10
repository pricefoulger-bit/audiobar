import CoreAudio
import Foundation

enum AudioDirection: Sendable {
    case output, input
    var scope: AudioObjectPropertyScope {
        self == .output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput
    }
}

struct AudioDevice: Equatable, Sendable {
    var id: AudioDeviceID
    var name: String
    var transport: UInt32
    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}

struct PullCandidate: Equatable, Sendable {
    var address: String
    var name: String
}

struct AudioPropertyToken: Hashable, Sendable {
    var objectID: AudioObjectID
    var selector: AudioObjectPropertySelector
    var scope: AudioObjectPropertyScope
    var element: AudioObjectPropertyElement
}

struct AudioSnapshot: Equatable, Sendable {
    var outputs: [AudioDevice] = []
    var inputs: [AudioDevice] = []
    var defaultOutputID = AudioDeviceID(kAudioObjectUnknown)
    var defaultInputID = AudioDeviceID(kAudioObjectUnknown)
    var outputVolume: Float?
    var outputVolumeEnabled = false
    var balance: Float?
    var balanceEnabled = false
    var outputMuted = false
    var outputMuteEnabled = false
    var inputVolume: Float?
    var inputVolumeEnabled = false
    var launchAtLogin = false
    var launchApprovalRequired = false
    var loginMessage: String?
    var statusText = ""
    var statusIsError = false
    var pullCandidates: [PullCandidate] = []
    var preferredPullAddress = ""
    var perRowDisconnectIDs: Set<AudioDeviceID> = []
    var showColumnDisconnect = true
    var columnDisconnectEnabled = false
    var pullEnabled = false
    var pullInProgress = false

    var statusSymbol: String {
        if outputMuted { return "speaker.slash.fill" }
        guard let v = outputVolume else { return "speaker.wave.2.fill" }
        let clamped = clampUnit(v)
        if clamped <= 0.001 { return "speaker.slash.fill" }
        if clamped < 0.33 { return "speaker.wave.1.fill" }
        if clamped < 0.66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var statusToolTip: String {
        if outputMuted { return "AudioBar — Muted" }
        guard let v = outputVolume else { return "AudioBar" }
        return "AudioBar — \(Int((clampUnit(v) * 100).rounded()))%"
    }
}

enum TransportInfo {
    private static let labels: [UInt32: String] = [
        kAudioDeviceTransportTypeBuiltIn: "Built-in",
        kAudioDeviceTransportTypeBluetooth: "Bluetooth",
        kAudioDeviceTransportTypeBluetoothLE: "Bluetooth",
        kAudioDeviceTransportTypeUSB: "USB",
        kAudioDeviceTransportTypeHDMI: "HDMI",
        kAudioDeviceTransportTypeDisplayPort: "DisplayPort",
        kAudioDeviceTransportTypeAirPlay: "AirPlay",
        kAudioDeviceTransportTypeThunderbolt: "Thunderbolt",
        kAudioDeviceTransportTypePCI: "PCI",
        kAudioDeviceTransportTypeFireWire: "FireWire",
        kAudioDeviceTransportTypeAVB: "AVB",
        kAudioDeviceTransportTypeAggregate: "Aggregate",
        kAudioDeviceTransportTypeAutoAggregate: "Aggregate",
        kAudioDeviceTransportTypeVirtual: "Virtual",
        kAudioDeviceTransportTypeContinuityCaptureWired: "Continuity",
        kAudioDeviceTransportTypeContinuityCaptureWireless: "Continuity",
    ]

    static func label(_ transport: UInt32) -> String { labels[transport] ?? "Audio" }

    static func symbol(transport: UInt32, direction: AudioDirection) -> String {
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
        case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "tv"
        case kAudioDeviceTransportTypeThunderbolt: return "bolt.horizontal"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: return "iphone"
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: return "square.stack.3d.up"
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeAVB:
            return direction == .input ? "mic" : "hifispeaker"
        default:
            return direction == .input ? "mic" : "speaker.wave.2"
        }
    }
}

enum StereoMix {
    static func channelGains(volume: Float, pan: Float) -> (left: Float, right: Float) {
        let v = clampUnit(volume), p = clampUnit(pan)
        return p <= 0.5 ? (v, p == 0 ? 0 : v * (p / 0.5)) : (v * ((1 - p) / 0.5), v)
    }

    static func volumeAndPan(left: Float, right: Float) -> (volume: Float, pan: Float) {
        let l = clampUnit(left), r = clampUnit(right), v = max(l, r)
        if v <= 0.000_1 { return (0, 0.5) }
        if abs(l - r) <= 0.001 { return (v, 0.5) }
        return l >= r ? (l, 0.5 * (r / l)) : (r, 1 - 0.5 * (l / r))
    }
}

func clampUnit(_ value: Float) -> Float {
    guard !value.isNaN else { return 0 }
    return min(max(value, 0), 1)
}
