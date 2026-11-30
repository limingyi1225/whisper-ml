@preconcurrency import AVFoundation
import CoreAudio
import IOKit

/// What the routing decision needs to know about one audio device.
nonisolated struct AudioInputDeviceInfo: Equatable, Sendable {
    enum Transport: Equatable, Sendable {
        case builtIn
        case bluetooth
        case other
    }

    let id: UInt32
    let transport: Transport
    let hasInput: Bool
}

/// Decides which microphone a gesture records from.
///
/// A Bluetooth headset is a bad dictation microphone for a reason no code can fix:
/// it sits in music mode until something opens its microphone, and switching to call
/// mode takes over a second. Measured on AirPods Pro (2026-11-29, two runs): buffers
/// start arriving 0.4–0.5 s after `engine.start()`, but they are exact digital silence
/// until 1.86 s and 2.00 s. The Mac's own microphone delivers real audio at 0.3 s.
/// Capture only starts on key-down, so every sentence lost its first second and a half
/// while the HUD showed a healthy recording. The switch also drops the headset's
/// playback to call quality for as long as the key is held.
///
/// So when the system's input is a Bluetooth device and the Mac has a microphone of its
/// own, record from that instead. Anything the user chose that is not Bluetooth (USB,
/// wired, iPhone) is left alone, and so is a Bluetooth headset when it is the only
/// microphone there is — a Mac with none of its own, or a MacBook with the lid shut,
/// whose microphone is disconnected in hardware (whether it stays in the device list
/// then was not checked, so the lid is asked directly).
nonisolated enum AudioInputRoutePolicy {
    /// The device to record from instead of the system default, or nil to follow the
    /// default.
    static func deviceToPin(
        lidClosed: Bool,
        defaultInput: UInt32?,
        devices: [AudioInputDeviceInfo]
    ) -> UInt32? {
        guard !lidClosed,
              let defaultInput,
              let current = devices.first(where: { $0.id == defaultInput }),
              current.transport == .bluetooth
        else {
            return nil
        }
        return devices.first(where: { $0.transport == .builtIn && $0.hasInput })?.id
    }
}

/// The Core Audio side of `AudioInputRoutePolicy`: reads the device list and points an
/// engine's input at one device.
nonisolated enum AudioInputRoute {
    static func deviceToPin() -> AudioDeviceID? {
        AudioInputRoutePolicy.deviceToPin(
            lidClosed: lidIsClosed(),
            defaultInput: defaultInputDevice(),
            devices: allDevices()
        )
    }

    /// Must be called on an engine that has not been started yet. Re-pointing an engine
    /// that has already run leaves its input node reporting the previous device's
    /// format, and installing a tap with that format raises an Objective-C exception
    /// (measured: built-in 48 kHz → AirPods, "Failed to create tap due to format
    /// mismatch"). Callers build a fresh engine for every routing change instead.
    static func pin(_ engine: AVAudioEngine, to device: AudioDeviceID) -> Bool {
        do {
            try engine.inputNode.auAudioUnit.setDeviceID(device)
            return true
        } catch {
            return false
        }
    }

    /// False on a Mac without a lid, where the power domain has no such property.
    static func lidIsClosed() -> Bool {
        let root = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPMrootDomain")
        )
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(
            root,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue()
        return (state as? Bool) ?? false
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func defaultInputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func allDevices() -> [AudioInputDeviceInfo] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0
        else {
            return []
        }
        var ids = [AudioDeviceID](
            repeating: AudioDeviceID(kAudioObjectUnknown),
            count: Int(size) / MemoryLayout<AudioDeviceID>.size
        )
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.map { id in
            AudioInputDeviceInfo(id: id, transport: transport(of: id), hasInput: hasInput(id))
        }
    }

    private static func transport(of device: AudioDeviceID) -> AudioInputDeviceInfo.Transport {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = address(kAudioDevicePropertyTransportType)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else {
            return .other
        }
        switch value {
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        default:
            return .other
        }
    }

    private static func hasInput(_ device: AudioDeviceID) -> Bool {
        var address = address(
            kAudioDevicePropertyStreamConfiguration,
            scope: kAudioDevicePropertyScopeInput
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size > 0
        else {
            return false
        }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage) == noErr else {
            return false
        }
        let buffers = UnsafeMutableAudioBufferListPointer(
            storage.assumingMemoryBound(to: AudioBufferList.self)
        )
        return buffers.contains { $0.mNumberChannels > 0 }
    }
}
