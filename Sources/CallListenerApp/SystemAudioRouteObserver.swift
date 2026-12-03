import CoreAudio
import Foundation

/// Watch output devices besides the default: a call can choose its own USB
/// output while the system default remains on Bluetooth.
final class SystemAudioRouteObserver {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let systemSelectors = [
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioHardwarePropertyDevices,
    ]
    private static let deviceSelectors = [
        kAudioDevicePropertyDeviceHasChanged,
        kAudioDevicePropertyDeviceIsAlive,
        kAudioDevicePropertyNominalSampleRate,
        kAudioDevicePropertyBufferFrameSize,
    ]

    private var devices = Set<AudioDeviceID>()
    private var listener: AudioObjectPropertyListenerBlock?

    init(onChange: @escaping () -> Void) {
        listener = { [weak self] _, _ in
            guard let self else { return }
            self.updateDevices()
            onChange()
        }
        for selector in Self.systemSelectors {
            changeListener(on: Self.system, selector: selector, add: true)
        }
        updateDevices()
    }

    deinit {
        for id in devices {
            updateListeners(on: id, add: false)
        }
        for selector in Self.systemSelectors {
            changeListener(on: Self.system, selector: selector, add: false)
        }
    }

    private func updateDevices() {
        var address = Self.address(kAudioHardwarePropertyDevices)
        let stride = MemoryLayout<AudioDeviceID>.stride
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(Self.system, &address, 0, nil, &size) == noErr,
              size >= stride else { return }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        let status = ids.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(Self.system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return }
        let outputs = Set(ids.prefix(Int(size) / stride).filter { id in
            var output = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var size: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &output, 0, nil, &size) == noErr && size > 0
        })
        for id in devices.subtracting(outputs) { updateListeners(on: id, add: false) }
        for id in outputs.subtracting(devices) { updateListeners(on: id, add: true) }
        devices = outputs
    }

    private func updateListeners(on id: AudioDeviceID, add: Bool) {
        for selector in Self.deviceSelectors {
            changeListener(on: id, selector: selector, add: add)
        }
        changeListener(on: id, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput, add: add)
    }

    private func changeListener(
        on id: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        add: Bool
    ) {
        guard let listener else { return }
        var address = Self.address(selector, scope: scope)
        if add {
            guard AudioObjectHasProperty(id, &address) else { return }
            AudioObjectAddPropertyListenerBlock(id, &address, .main, listener)
        } else {
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, listener)
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
}
