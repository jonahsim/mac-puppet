import AVFoundation

/// The Mac's sound crosses the network as AAC-ELD (low delay), one packet per
/// message, 48 kHz stereo at about 96 kbps.
enum AudioCodec {
    static let sampleRate = 48_000.0
    static let framesPerPacket: AVAudioFrameCount = 512
    static let bitrate = 96_000

    static var pcm: AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    }

    static var aac: AVAudioFormat {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)!
    }

    /// PCM in, AAC packets out. Keeps leftover samples between calls.
    final class Encoder {
        private let converter: AVAudioConverter
        /// The decoder needs this before the first packet.
        var cookie: Data { converter.magicCookie ?? Data() }

        init?(input: AVAudioFormat) {
            guard let converter = AVAudioConverter(from: input, to: AudioCodec.aac) else { return nil }
            converter.bitRate = AudioCodec.bitrate
            self.converter = converter
        }

        func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
            var pending: AVAudioPCMBuffer? = buffer
            var packets: [Data] = []
            while true {
                let out = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 8,
                                                  maximumPacketSize: converter.maximumOutputPacketSize)
                var error: NSError?
                let status = converter.convert(to: out, error: &error) { _, inputStatus in
                    defer { pending = nil }
                    inputStatus.pointee = pending == nil ? .noDataNow : .haveData
                    return pending
                }
                if let descriptions = out.packetDescriptions {
                    for index in 0..<Int(out.packetCount) {
                        let description = descriptions[index]
                        packets.append(Data(bytes: out.data + Int(description.mStartOffset),
                                            count: Int(description.mDataByteSize)))
                    }
                }
                if status != .haveData { return packets }
            }
        }
    }

    final class Decoder {
        private let converter: AVAudioConverter

        init?(cookie: Data) {
            guard let converter = AVAudioConverter(from: AudioCodec.aac, to: AudioCodec.pcm) else { return nil }
            converter.magicCookie = cookie
            self.converter = converter
        }

        func decode(_ packet: Data) -> AVAudioPCMBuffer? {
            guard !packet.isEmpty, packet.count < 8192,
                  let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                             frameCapacity: AudioCodec.framesPerPacket * 2) else { return nil }
            let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1,
                                                maximumPacketSize: packet.count)
            packet.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
            input.byteLength = UInt32(packet.count)
            input.packetCount = 1
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))

            var pending: AVAudioCompressedBuffer? = input
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                defer { pending = nil }
                inputStatus.pointee = pending == nil ? .noDataNow : .haveData
                return pending
            }
            return status == .error || out.frameLength == 0 ? nil : out
        }
    }
}
