import AVFoundation
import CoreMedia
import Network

/// Encodes captured system audio and sends it while the phone asks for sound.
/// Separate from the video's flow control: audio never waits for frame acks.
///
/// While sound is on, the audio comes from a Core Audio tap, which delivers it
/// about as it plays. If the tap can't run, ScreenCaptureKit's audio, which
/// always arrives, is used instead; it comes 40–70 ms late.
final class AudioSender {
    let queue = DispatchQueue(label: "video.audio")
    private let connection: NWConnection
    private var enabled = false
    private var encoder: AudioCodec.Encoder?
    private var sentFormat = false
    /// Packets handed to the network and not yet taken by it.
    private var pending = 0
    private var sumSquares = 0.0
    private var sampleCount = 0
    private var packets = 0
    /// A `SystemAudioTap` while it supplies the audio.
    private var tap: AnyObject?
    /// From playing to reaching us, ms, over the stats interval.
    private var delays: [Double] = []

    init(connection: NWConnection) {
        self.connection = connection
    }

    func setEnabled(_ on: Bool) {
        queue.async { [self] in
            enabled = on
            resetEncoder()
            if on { startTap() } else { stopTap() }
        }
    }

    /// Loudness of what was captured, packets sent, where the audio comes
    /// from, and its fastest and slowest capture delay (ms), since the last call.
    func takeStats() -> (rms: Double, packets: Int, source: String, delay: (min: Double, max: Double)?) {
        queue.sync {
            let delay = delays.min().map { ($0, delays.max() ?? $0) }
            let result = (sampleCount > 0 ? (sumSquares / Double(sampleCount)).squareRoot() : 0, packets,
                          tap == nil ? "ScreenCaptureKit" : "tap", delay)
            sumSquares = 0
            sampleCount = 0
            packets = 0
            delays = []
            return result
        }
    }

    /// ScreenCaptureKit's audio. Called on `queue`; ignored while the tap runs.
    func process(_ sample: CMSampleBuffer) {
        guard tap == nil, let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr else { return }
        let played = CMSampleBufferGetPresentationTimeStamp(sample)
        send(buffer, played: played.isNumeric ? UInt64(max(played.seconds, 0) * 1_000_000_000) : nil)
    }

    // MARK: Tap (all on `queue`)

    private func startTap() {
        guard tap == nil else { return }
        guard #available(macOS 14.2, *) else { return }
        let tap = SystemAudioTap(queue: queue, onAudio: { [weak self] buffer, played in
            self?.send(buffer, played: played)
        }, onOutputChange: { [weak self] in
            guard let self, self.tap != nil else { return }
            log("Sound output changed; restarting the audio tap")
            self.stopTap()
            self.resetEncoder()
            if self.enabled { self.startTap() }
        })
        do {
            try tap.start()
            self.tap = tap
            resetEncoder()  // the tap's format may differ from ScreenCaptureKit's
        } catch {
            log("Audio tap unavailable, using ScreenCaptureKit's audio: \(error)")
        }
    }

    private func stopTap() {
        guard #available(macOS 14.2, *), let tap = tap as? SystemAudioTap else { return }
        tap.stop()
        self.tap = nil
    }

    // MARK: Sending (on `queue`)

    private func resetEncoder() {
        sentFormat = false
        encoder = nil
    }

    /// `played` is when the audio played, in host-clock nanoseconds, if known.
    private func send(_ buffer: AVAudioPCMBuffer, played: UInt64?) {
        let frames = Int(buffer.frameLength)
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<frames {
                let value = Double(samples[index * buffer.stride])
                sumSquares += value * value
            }
            sampleCount += frames
        }

        guard enabled else { return }
        if let played {
            let now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())
            delays.append((Double(now) - Double(played)) / 1_000_000)
        }
        if encoder == nil { encoder = AudioCodec.Encoder(input: buffer.format) }
        guard let encoder else { return }

        for packet in encoder.encode(buffer) {
            // About a quarter second backed up: drop rather than fall behind.
            guard pending < 25 else { continue }
            var out = Data()
            if !sentFormat {
                out.append(VideoProtocol.message(.audioFormat, encoder.cookie))
                sentFormat = true
            }
            out.append(VideoProtocol.message(.audio, packet))
            pending += 1
            packets += 1
            connection.send(content: out, completion: .contentProcessed { [weak self] _ in
                self?.queue.async { self?.pending -= 1 }
            })
        }
    }
}
