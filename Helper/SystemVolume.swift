import AudioToolbox
import CoreAudio

/// Volume of the Mac's current output device. Needs no permission.
enum SystemVolume {
    /// 0–100, 0 when muted, or nil if the device has no volume control.
    static func get() -> Int? {
        guard let device = outputDevice() else { return nil }
        var address = volumeAddress
        var settable: DarwinBoolean = false
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue,
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return nil }

        var mute = UInt32(0)
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyMute
        if AudioObjectHasProperty(device, &address),
           AudioObjectGetPropertyData(device, &address, 0, nil, &muteSize, &mute) == noErr, mute != 0 {
            return 0
        }
        return Int((volume * 100).rounded())
    }

    private static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func outputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &device) == noErr else { return nil }
        return device
    }

    /// `percent` is 0–100. Returns false if the device has no volume control
    /// (common for HDMI and some USB outputs).
    @discardableResult
    static func set(percent: Int) -> Bool {
        guard let device = outputDevice() else { return false }
        var address = volumeAddress
        var volume = Float32(min(max(percent, 0), 100)) / 100
        guard AudioObjectHasProperty(device, &address),
              AudioObjectSetPropertyData(device, &address, 0, nil,
                                         UInt32(MemoryLayout<Float32>.size), &volume) == noErr else { return false }

        // Turning the volume up on a muted Mac should be audible.
        if percent > 0 {
            var mute = UInt32(0)
            address.mSelector = kAudioDevicePropertyMute
            if AudioObjectHasProperty(device, &address) {
                AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)
            }
        }
        return true
    }
}
