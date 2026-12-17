//
//  Microphones.swift
//  leanring-buddy
//
//  The Mac's input devices and the one Clicky listens with.
//
//  Recording from a Bluetooth headset's microphone switches the headset to its call profile, and
//  everything playing in it turns to low-quality audio. So "Automatic" uses the system's input unless
//  that's Bluetooth, and then the Mac's own microphone (or any other wired one), keeping the
//  headphones in full quality. The user can still pick any input, Bluetooth included.
//

import Combine
import CoreAudio
import Foundation

@MainActor
final class Microphones: ObservableObject {
    static let shared = Microphones()

    struct Device: Identifiable, Hashable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let bluetooth: Bool
        let builtIn: Bool
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var systemDefault: Device?
    /// The chosen device's UID, or "" for Automatic.
    @Published var choice: String = UserDefaults.standard.string(forKey: "microphoneUID") ?? "" {
        didSet { UserDefaults.standard.set(choice, forKey: "microphoneUID") }
    }

    private init() {
        reload()
        // Devices come and go (headphones connect), and the system default changes.
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
                Task { @MainActor in Microphones.shared.reload() }
            }
        }
    }

    func reload() {
        devices = Self.inputDevices()
        systemDefault = Self.defaultInputID().flatMap { id in devices.first { $0.id == id } }
    }

    /// The device to record from right now.
    var resolved: Device? {
        if !choice.isEmpty, let chosen = devices.first(where: { $0.uid == choice }) { return chosen }
        if let systemDefault, !systemDefault.bluetooth { return systemDefault }
        return devices.first(where: \.builtIn) ?? devices.first(where: { !$0.bluetooth }) ?? systemDefault
    }

    /// One line on what Automatic does, when it matters ("WH-1000XM6 is Bluetooth, so ultraclicky listens to ...").
    var automaticNote: String? {
        guard choice.isEmpty, let systemDefault, systemDefault.bluetooth,
              let used = resolved, used.id != systemDefault.id else { return nil }
        return "\(systemDefault.name) is Bluetooth, so ultraclicky listens to \(used.name) and your headphones keep full-quality audio."
    }

    static func label(_ device: Device) -> String {
        device.bluetooth ? "\(device.name) (lowers headphone quality)" : device.name
    }

    // MARK: CoreAudio

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultInputID() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = address(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    private static func inputDevices() -> [Device] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard inputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            let transport = transportType(id)
            // Hidden aggregate devices (voice processing, default-device routing) aren't microphones to pick.
            if transport == kAudioDeviceTransportTypeAggregate { return nil }
            return Device(id: id, uid: uid, name: name,
                          bluetooth: transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                          builtIn: transport == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = address(kAudioDevicePropertyTransportType)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
