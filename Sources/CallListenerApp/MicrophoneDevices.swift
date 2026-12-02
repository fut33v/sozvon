import CoreAudio
import Foundation

struct MicrophoneDevice: Identifiable, Equatable {
    let id: String
    let audioDeviceID: AudioDeviceID
    let name: String
}

final class MicrophoneDevices {
    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private let listener: AudioObjectPropertyListenerBlock
    private let selectors = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice]

    init(onChange: @escaping () -> Void) {
        listener = { _, _ in onChange() }
        for selector in selectors {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(Self.systemObject, &address, .main, listener)
        }
    }

    deinit {
        for selector in selectors {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(Self.systemObject, &address, .main, listener)
        }
    }

    static func available() -> [MicrophoneDevice] {
        var property = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let deviceSize = MemoryLayout<AudioDeviceID>.stride
        guard AudioObjectGetPropertyDataSize(systemObject, &property, 0, nil, &size) == noErr, size >= deviceSize else {
            return []
        }

        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / deviceSize)
        let status = ids.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(systemObject, &property, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }

        return ids.prefix(Int(size) / deviceSize).compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr,
                  streamSize > 0,
                  let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: id),
                  let name = stringProperty(kAudioObjectPropertyName, for: id) else { return nil }
            return MicrophoneDevice(id: uid, audioDeviceID: id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultInputID() -> AudioDeviceID? {
        var property = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioObjectGetPropertyData(systemObject, &property, 0, nil, &size, &id) == noErr,
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, for id: AudioDeviceID) -> String? {
        var property = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
