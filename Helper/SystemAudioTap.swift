import AVFoundation
import CoreAudio

/// The Mac's system audio through a Core Audio process tap, which hands each
/// buffer over as it plays. ScreenCaptureKit's audio, the fallback, arrives
/// 40–70 ms after it plays, which leaves the phone's sound behind its picture.
///
/// The tap feeds a private aggregate device clocked by the current output, so
/// a change of output (headphones, HDMI) rebuilds it.
@available(macOS 14.2, *)
final class SystemAudioTap {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Called on `queue` with each buffer and when it played, in host-clock nanoseconds.
    private let onAudio: (AVAudioPCMBuffer, UInt64) -> Void
    /// Called on `queue` after the output device changes, to start again.
    private let onOutputChange: () -> Void
    private let queue: DispatchQueue
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?

    /// Samples per block from the tap's device: about 5 ms.
    static var bufferFrames: UInt32 = {
        let value = ProcessInfo.processInfo.environment["MACPUPPET_TAP_FRAMES"].flatMap(UInt32.init)
        return value ?? 256
    }()

    private static var defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    init(queue: DispatchQueue, onAudio: @escaping (AVAudioPCMBuffer, UInt64) -> Void,
         onOutputChange: @escaping () -> Void) {
        self.queue = queue
        self.onAudio = onAudio
        self.onOutputChange = onOutputChange
    }

    deinit { stop() }

    /// Call on `queue`. Throws, having cleaned up, if the tap can't run.
    func start() throws {
        do {
            try begin()
        } catch {
            stop()
            throw error
        }
    }

    /// Call on `queue`.
    func stop() {
        if let listener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                   &Self.defaultOutputAddress, queue, listener)
            self.listener = nil
        }
        if device != kAudioObjectUnknown {
            if let proc {
                AudioDeviceStop(device, proc)
                AudioDeviceDestroyIOProcID(device, proc)
            }
            AudioHardwareDestroyAggregateDevice(device)
        }
        proc = nil
        device = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private func begin() throws {
        // Everything playing, in stereo; the helper itself plays nothing.
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Mac Puppet Helper"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the tap")

        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &size, &stream), "read its format")
        guard let format = AVAudioFormat(streamDescription: &stream) else {
            throw Failure(description: "Unusable tap format")
        }
        // The encoder doesn't resample; ScreenCaptureKit does.
        guard format.sampleRate == AudioCodec.sampleRate, format.commonFormat == .pcmFormatFloat32 else {
            throw Failure(description: "Tap gives \(format), not \(Int(AudioCodec.sampleRate)) Hz float")
        }

        let output = try Self.defaultOutputUID()
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Mac Puppet Helper tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: output,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "create its device")
        // Small blocks hand the audio over sooner. Not fatal if refused.
        var frames = Self.bufferFrames
        var framesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(device, &framesAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)

        let onAudio = self.onAudio
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, input, inputTime, _, _ in
            // The buffers are only lent for this call, so copy them.
            guard let lent = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                  lent.frameLength > 0,
                  let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: lent.frameLength) else { return }
            copy.frameLength = lent.frameLength
            let source = UnsafeMutableAudioBufferListPointer(lent.mutableAudioBufferList)
            let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for (from, to) in zip(source, target) {
                guard let data = from.mData, let destination = to.mData else { continue }
                destination.copyMemory(from: data, byteCount: Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
            let time = inputTime.pointee
            let played = time.mFlags.contains(.hostTimeValid) ? time.mHostTime : AudioGetCurrentHostTime()
            onAudio(copy, AudioConvertHostTimeToNanos(played))
        }, "add a callback")
        try check(AudioDeviceStart(device, proc), "start")

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onOutputChange() }
        try check(AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                      &Self.defaultOutputAddress, queue, listener),
                  "watch the output")
        self.listener = listener
    }

    private static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress,
                                             0, nil, &size, &device), "find the output")
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid), "name the output")
        guard let uid else { throw Failure(description: "Output has no UID") }
        return uid.takeRetainedValue() as String
    }
}

@available(macOS 14.2, *)
private func check(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else {
        throw SystemAudioTap.Failure(description: "Couldn't \(step): OSStatus \(status)")
    }
}

/// `--test-audio-tap`: runs the tap for six seconds and logs what arrived and
/// how late. The first run is also when macOS asks for permission to record
/// the Mac's sound, so it can be granted at the Mac rather than mid-session.
@available(macOS 14.2, *)
enum AudioTapTest {
    private final class Tally {
        var frames = 0
        var peak: Float = 0
        var delays: [Double] = []
        var tap: SystemAudioTap?
    }

    static func run() {
        let queue = DispatchQueue(label: "audio.tap.test")
        let tally = Tally()
        queue.async {
            let tap = SystemAudioTap(queue: queue, onAudio: { buffer, played in
                tally.frames += Int(buffer.frameLength)
                if let samples = buffer.floatChannelData?[0] {
                    for index in 0..<Int(buffer.frameLength) {
                        tally.peak = max(tally.peak, abs(samples[index * buffer.stride]))
                    }
                }
                let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
                tally.delays.append((Double(now) - Double(played)) / 1_000_000)
            }, onOutputChange: {})
            do {
                try tap.start()
                tally.tap = tap
                log("Audio tap test: running for 6 seconds")
            } catch {
                log("Audio tap test: \(error)")
            }
        }
        queue.asyncAfter(deadline: .now() + 6) {
            guard let tap = tally.tap else { return }
            tap.stop()
            let delays = tally.delays.sorted()
            let pick = { (p: Double) in delays.isEmpty ? 0 : delays[Int(p * Double(delays.count - 1))] }
            log(String(format: "Audio tap test: %d frames (%.1f s), peak %.3f, delay min %.1f median %.1f max %.1f ms",
                       tally.frames, Double(tally.frames) / AudioCodec.sampleRate, tally.peak,
                       pick(0), pick(0.5), pick(1)))
        }
    }
}
