import AppKit
import CoreMedia
import Foundation
import Network
import ScreenCaptureKit
import VideoToolbox

/// One phone's session: capture → H.264 → socket.
///
/// Latency rule: never queue old pictures. Only the newest captured frame is
/// kept, and it is encoded only when fewer than `window.limit` frames are
/// waiting for the phone's acknowledgement. That limit starts at 3 and grows
/// toward what the round trip needs while latency stays at its floor, so a
/// slow route still gets the full frame rate, and shrinks when latency rises.
/// Frames are dropped before encoding, never after, because later frames
/// depend on every encoded one.
final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate {
    // Tunable without rebuilding: open --env MACPUPPET_WIDTH=1280 ...
    private static func setting(_ name: String, _ fallback: Int) -> Int {
        let environment = ProcessInfo.processInfo.environment
        let value = environment["MACPUPPET_\(name)"] ?? environment["MACPOCKET_\(name)"]
        return value.flatMap(Int.init) ?? fallback
    }
    private let targetWidth = setting("WIDTH", 1470)
    private let bitrate = setting("BITRATE", 3_000_000)
    /// MACPUPPET_WINDOW fixes the window; unset, it adapts.
    private static let fixedWindow: Int? = { let value = setting("WINDOW", 0); return value > 0 ? value : nil }()
    private var window = FrameWindow(fixed: fixedWindow)

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "video.stream")
    private var capture: SCStream?
    /// The stream whose start has not returned yet, which can take seconds.
    /// Stopping it before then leaves it running inside macOS, and later
    /// captures never start, so it is stopped once the start returns.
    private var starting: SCStream?
    private var configuration: SCStreamConfiguration?
    /// The phone is only watching (keyboard hidden): capture at 60 fps, not 30.
    private var watching = false
    /// Off while the phone has its display off: nothing is encoded or sent.
    private var pictureOn = true
    /// The newest frame of this capture, to resume with if the screen is still.
    private var last: (buffer: CVPixelBuffer, time: DispatchTime)?
    /// The display list asked for during the handshake, for the first capture.
    private var listing: Task<SCShareableContent?, Never>?
    private var encoder: VTCompressionSession?
    private var stopped = false
    /// Set while capture moves to another display.
    private var switching = false
    /// Counts encoders, to discard output from a replaced one.
    private var generation = 0
    private var displayCount = 0
    /// The volume and brightness the phone was last told.
    private var reported: [VideoProtocol.Kind: UInt8] = [:]

    private var latest: (buffer: CVPixelBuffer, time: DispatchTime)?
    private var encoding = false
    private var needsKeyframe = true
    private var sequence: UInt32 = 0
    /// Capture time, and whether it was sent with nothing of ours queued ahead.
    private var unacked: [UInt32: (captured: DispatchTime, alone: Bool)] = [:]

    private var captured = 0, sent = 0, dropped = 0, bytes = 0
    private var latencies: [Double] = []
    private var statsTimer: DispatchSourceTimer?
    private var heartbeat: DispatchSourceTimer?
    private var lastHeard = DispatchTime.now()
    private let input = InputInjector()
    private let wake = ScreenWake()
    private let audio: AudioSender
    private let mode: VideoProtocol.Mode

    init(connection: NWConnection, mode: VideoProtocol.Mode, listing: Task<SCShareableContent?, Never>?) {
        self.listing = listing
        self.connection = connection
        self.mode = mode
        self.audio = AudioSender(connection: connection)
        super.init()
    }

    /// The first encoder a process creates takes about 600 ms, later ones 1 ms,
    /// so make one before a phone is waiting. Captures nothing.
    static func warmUpEncoder() {
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        VTCompressionSessionCreate(
            allocator: nil, width: 1470, height: 956, codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard let session else { return }
        VTCompressionSessionPrepareToEncodeFrames(session)
        VTCompressionSessionInvalidate(session)
    }

    /// Applies `watching` to a running capture. On `queue`; one still starting
    /// is left alone until its start returns.
    private func applyFrameRate() {
        let rate: Int32 = watching ? 60 : 30
        guard let capture, capture !== starting, let configuration,
              configuration.minimumFrameInterval.timescale != rate else { return }
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: rate)
        if let encoder {
            VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate,
                                 value: rate as CFTypeRef)
        }
        log("Capture rate: \(rate) fps")
        capture.updateConfiguration(configuration) { error in
            if let error { log("Could not change the capture rate: \(error)") }
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.stop()
            default: break
            }
        }
        log(CGPreflightPostEventAccess() ? "Control allowed"
            : "No Accessibility permission: the phone can watch but not control")
        readNext()
        queue.async { [self] in
            guard !stopped else { return }
            // Start with whichever display the pointer is on.
            input.display = input.cursorDisplay ?? CGMainDisplayID()
            sendScreen()
            wake.start()
            startHeartbeat()
            reportLevels()
        }
        // No capture of any kind: macOS and streaming services blank protected
        // video (HBO and the like) while the screen is being captured.
        guard mode == .video else {
            log("Trackpad mode: capture disabled")
            return
        }
        queue.async { [self] in
            guard !stopped else { return }
            beginCapture(input.display)
        }
    }

    private func sendScreen() {
        displayCount = Displays.all().count
        connection.send(content: VideoProtocol.message(.screen, input.screenDescription()),
                        completion: .idempotent)
    }

    /// Tells the phone the Mac's volume and brightness where they differ from
    /// what it last heard.
    private func reportLevels() {
        for (kind, level) in [(VideoProtocol.Kind.macVolume, SystemVolume.get()),
                              (.macBrightness, DisplayBrightness.get())] {
            let value = level.map { UInt8(clamping: $0) } ?? VideoProtocol.noLevel
            guard value != reported[kind] else { continue }
            reported[kind] = value
            connection.send(content: VideoProtocol.message(kind, Data([value])), completion: .idempotent)
        }
    }

    /// Starts capturing `target`, replacing any current capture. On `queue`.
    private func beginCapture(_ target: CGDirectDisplayID) {
        switching = true
        endCapture()
        Task {
            do {
                try await startCapture(target)
            } catch {
                log("Capture failed: \(error)")
                stop()
            }
            queue.async { [self] in
                switching = false
                // The pointer may have moved on in the meantime.
                if input.cursorDisplay != target { followPointer() }
            }
        }
    }

    private func endCapture() {
        if capture !== starting { capture?.stopCapture { _ in } }
        capture = nil
        generation += 1
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        encoding = false
        latest = nil
        last = nil
        needsKeyframe = true
        window.restart()
    }

    /// The phone turned its display off or on. Capture keeps running, since
    /// restarting it can take many seconds or never finish.
    private func setPicture(_ on: Bool) {
        guard on != pictureOn else { return }
        pictureOn = on
        log(on ? "Phone display on" : "Phone display off: video paused")
        guard on else { return }
        needsKeyframe = true
        window.restart()
        if let last { latest = (last.buffer, .now()) }
    }

    /// In video mode, streams whichever display the pointer was moved to.
    private func followPointer() {
        guard mode == .video, !stopped, !switching, capture != nil,
              let target = input.cursorDisplay, target != input.display else { return }
        log("Pointer moved to another display")
        beginCapture(target)
    }

    var isRunning: Bool { queue.sync { !stopped } }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            input.releaseAll()
            wake.stop()
            audio.setEnabled(false)
            statsTimer?.cancel()
            heartbeat?.cancel()
            endCapture()
            connection.cancel()
            log("Phone disconnected")
        }
    }

    /// A screen that was off takes a moment to appear after being woken.
    private func waitForDisplay(_ target: CGDirectDisplayID) async -> SCDisplay? {
        var failure = "none listed"
        for attempt in 1...20 {
            if queue.sync(execute: { stopped }) { return nil }
            do {
                // The early list is used once, and only if it has the display:
                // it may predate the screen waking.
                let early = await listing?.value
                listing = nil
                let content: SCShareableContent
                if let early, early.displays.contains(where: { $0.displayID == target }) {
                    content = early
                } else {
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                }
                if let display = content.displays.first(where: { $0.displayID == target })
                    ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                    ?? content.displays.first {
                    if attempt > 1 { log("Display appeared after \(attempt) tries") }
                    // The size sent on connecting may have been read without it.
                    queue.sync {
                        input.display = display.displayID
                        sendScreen()
                    }
                    return display
                }
            } catch {
                failure = error.localizedDescription
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        log("No display to capture: \(failure)")
        return nil
    }

    private func startCapture(_ target: CGDirectDisplayID) async throws {
        guard let display = await waitForDisplay(target) else { return stop() }

        // H.264 4:2:0 needs even dimensions.
        let width = targetWidth & ~1
        let height = (width * display.height / display.width) & ~1

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.queueDepth = 5
        configuration.showsCursor = true
        configuration.capturesAudio = true
        configuration.sampleRate = Int(AudioCodec.sampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: configuration, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: audio.queue)
        let encoder = try makeEncoder(width: width, height: height)

        // The phone may have left while this was being set up.
        let proceed = queue.sync { () -> Bool in
            guard !stopped else { return false }
            self.encoder = encoder
            self.capture = capture
            self.starting = capture
            self.configuration = configuration
            if statsTimer == nil { startStats() }
            return true
        }
        guard proceed else {
            VTCompressionSessionInvalidate(encoder)
            return
        }
        try await capture.startCapture()
        // The phone may have left, or the display changed, in the meantime.
        let wanted = queue.sync { () -> Bool in
            starting = nil
            guard self.capture === capture else { return false }
            applyFrameRate()
            return true
        }
        guard wanted else {
            try? await capture.stopCapture()
            return
        }
        let range = Self.fixedWindow.map(String.init) ?? "\(FrameWindow.minimum)–\(FrameWindow.maximum)"
        log("Capturing \(width)x\(height), \(bitrate / 1000) kbps, window \(range)")
    }

    private func makeEncoder(width: Int, height: Int) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let specification = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: 30,
        ]
        for (name, value) in properties {
            let result = VTSessionSetProperty(session, key: name, value: value as CFTypeRef)
            if result != noErr { log("Encoder ignored \(name): \(result)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    // MARK: Capture → encode (all on `queue`)

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { return audio.process(sample) }  // on audio.queue
        guard type == .screen, !stopped, stream === capture,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        captured += 1
        if latest != nil { dropped += 1 }
        latest = (buffer, .now())
        last = latest
        pump()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            guard stream === capture else { return }  // already replaced
            log("Capture stopped: \(error)")
            self.stop()
        }
    }

    private func pump() {
        guard !stopped, pictureOn, let encoder, let frame = latest else { return }
        guard unacked.count < window.limit else { return window.waited() }
        guard !encoding else { return }
        latest = nil
        encoding = true
        let forced = needsKeyframe
        let options = forced ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        needsKeyframe = false
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        let current = generation
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: frame.buffer, presentationTimeStamp: time, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { [weak self] status, flags, sample in
            guard let self else { return }
            self.queue.async {
                guard current == self.generation else { return }
                self.encoding = false
                if status == noErr, !flags.contains(.frameDropped), let sample {
                    self.send(sample, capturedAt: frame.time)
                } else if forced {
                    self.needsKeyframe = true
                }
                self.pump()
            }
        }
        if status != noErr {
            log("Encode failed: \(status)")
            encoding = false
        }
    }

    // MARK: Network

    private func send(_ sample: CMSampleBuffer, capturedAt: DispatchTime) {
        guard !stopped, let block = CMSampleBufferGetDataBuffer(sample) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var out = Data()
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample),
           let sps = parameterSet(format, 0), let pps = parameterSet(format, 1) {
            var payload = Data()
            payload.appendBigEndian(UInt16(sps.count))
            payload.append(sps)
            payload.append(pps)
            out.append(VideoProtocol.message(.format, payload))
        }

        var video = Data(count: CMBlockBufferGetDataLength(block))
        let copied = video.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return }

        sequence &+= 1
        var payload = Data()
        payload.appendBigEndian(sequence)
        payload.append(video)
        out.append(VideoProtocol.message(.frame, payload))

        unacked[sequence] = (capturedAt, unacked.isEmpty && !isKeyframe)
        sent += 1
        bytes += out.count
        connection.send(content: out, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.stop() }
        })
    }

    private func parameterSet(_ format: CMFormatDescription, _ index: Int) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard status == noErr, let pointer else { return nil }
        return Data(bytes: pointer, count: size)
    }

    // Copy is asynchronous. Never return the previous clipboard when there
    // was no selection, and keep input and frame acknowledgements flowing.
    private var copying = false

    private func readCopy(after previous: Int, until deadline: DispatchTime) {
        guard !stopped else { return }
        let board = NSPasteboard.general
        if board.changeCount != previous, let text = board.string(forType: .string) {
            let data = VideoProtocol.clipboardData(text) ?? Data()
            connection.send(content: VideoProtocol.message(.copy, data), completion: .idempotent)
        } else if DispatchTime.now() < deadline {
            queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                self?.readCopy(after: previous, until: deadline)
            }
            return
        } else {
            connection.send(content: VideoProtocol.message(.copy), completion: .idempotent)
        }
        copying = false
    }

    private func paste(_ data: Data) {
        var success = false
        if let text = VideoProtocol.clipboardText(data) {
            let board = NSPasteboard.general
            board.prepareForNewContents(with: .currentHostOnly)
            success = board.setString(text, forType: .string)
            if success { input.clipboardShortcut(copy: false) }
        }
        connection.send(content: VideoProtocol.message(.paste, Data([success ? 1 : 0])), completion: .idempotent)
    }

    private func readNext() {
        VideoProtocol.receive(on: connection, maxLength: VideoProtocol.clipboardLimit + 1) { [weak self] message in
            guard let self else { return }
            guard let (kind, payload) = message else { return self.stop() }
            self.queue.async {
                self.lastHeard = .now()
                switch kind {
                case .ack where payload.count == 4:
                    if let frame = self.unacked.removeValue(forKey: payload.bigEndianUInt32()) {
                        let now = DispatchTime.now().uptimeNanoseconds
                        let latency = Double(now - frame.captured.uptimeNanoseconds) / 1_000_000
                        self.latencies.append(latency)
                        self.window.acked(latency: latency, alone: frame.alone, now: Double(now) / 1e9)
                    }
                case .sound where payload.count == 1 && self.mode == .video && !self.stopped:
                    self.audio.setEnabled(payload.first != 0)
                case .volume where payload.count == 1 && !self.stopped:
                    if !SystemVolume.set(percent: Int(payload.first ?? 0)) {
                        log("This output device has no volume control")
                    }
                case .brightness where payload.count == 1 && !self.stopped:
                    if !DisplayBrightness.set(percent: Int(payload.first ?? 0)) {
                        log("No display with a brightness control")
                    }
                case .picture where payload.count == 1 && self.mode == .video && !self.stopped:
                    self.setPicture(payload.first != 0)
                case .watching where payload.count == 1:
                    self.watching = payload.first != 0
                    self.window.rate = self.watching ? 60 : 30
                    self.applyFrameRate()
                case .keyframeRequest:
                    self.needsKeyframe = true
                case .pointer where payload.count == 5 && !self.stopped:
                    self.input.pointer(x: Int(payload.bigEndianUInt16(at: 0)),
                                       y: Int(payload.bigEndianUInt16(at: 2)),
                                       buttons: payload[payload.startIndex + 4])
                    self.followPointer()
                case .move where payload.count == 5 && !self.stopped:
                    self.input.move(dx: Int16(bitPattern: payload.bigEndianUInt16(at: 0)),
                                    dy: Int16(bitPattern: payload.bigEndianUInt16(at: 2)),
                                    buttons: payload[payload.startIndex + 4])
                    self.followPointer()
                case .nextDisplay where !self.stopped:
                    self.input.moveToNextDisplay()
                    self.followPointer()
                case .scroll where payload.count == 4 && !self.stopped:
                    self.input.scroll(dx: Int16(bitPattern: payload.bigEndianUInt16(at: 0)),
                                      dy: Int16(bitPattern: payload.bigEndianUInt16(at: 2)))
                case .magnify where payload.count == 3 && !self.stopped:
                    if let phase = VideoProtocol.MagnifyPhase(rawValue: payload[payload.startIndex + 2]) {
                        let thousandths = Int16(bitPattern: payload.bigEndianUInt16(at: 0))
                        self.input.magnify(by: Double(thousandths) / 1000, phase: phase)
                    }
                case .action where payload.count == 1 && !self.stopped:
                    if let action = payload.first.flatMap(VideoProtocol.Action.init) {
                        self.input.perform(action)
                    }
                case .key where payload.count == 5 && !self.stopped:
                    self.input.key(payload.bigEndianUInt32(), down: payload[payload.startIndex + 4] != 0)
                case .copy where payload.isEmpty && !self.stopped && !self.copying:
                    self.copying = true
                    let previous = NSPasteboard.general.changeCount
                    self.input.clipboardShortcut(copy: true)
                    self.readCopy(after: previous, until: .now() + 1)
                case .paste where !self.stopped && !self.copying:
                    self.paste(payload)
                default:
                    break
                }
                self.pump()
            }
            self.readNext()
        }
    }

    /// Stopping releases any held button or key and ends capture.
    private func startHeartbeat() {
        guard !stopped else { return }
        lastHeard = .now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + VideoProtocol.pingInterval, repeating: VideoProtocol.pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            if DispatchTime.now() > self.lastHeard + VideoProtocol.silenceLimit {
                log("Phone stopped responding")
                self.stop()
            } else {
                self.connection.send(content: VideoProtocol.message(.ping), completion: .idempotent)
                // Volume or brightness may have changed on the Mac.
                self.reportLevels()
                // A display was plugged in or removed.
                if Displays.all().count != self.displayCount { self.sendScreen() }
            }
        }
        timer.resume()
        heartbeat = timer
    }

    // MARK: Stats

    private func startStats() {
        let interval = 5.0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let sorted = self.latencies.sorted()
            func percentile(_ p: Double) -> String {
                sorted.isEmpty ? "-" : String(Int(sorted[Int(p * Double(sorted.count - 1))]))
            }
            let sound = self.audio.takeStats()
            let delay = sound.delay.map { String(format: ", capture delay %.0f–%.0f ms", $0.min, $0.max) } ?? ""
            log(String(format: "audio level %.4f, %.0f packets/s from %@", sound.rms,
                       Double(sound.packets) / interval, sound.source) + delay)
            log(String(format: "captured %.1f/s sent %.1f/s dropped %d  %.0f kbps  ",
                       Double(self.captured) / interval, Double(self.sent) / interval, self.dropped,
                       Double(self.bytes) * 8 / interval / 1000)
                + "capture-to-ack ms p50 \(percentile(0.5)) p90 \(percentile(0.9))  unacked \(self.unacked.count)"
                + " of \(self.window.limit)  floor \(self.window.floor.map { String(Int($0)) } ?? "-")")
            self.captured = 0
            self.sent = 0
            self.dropped = 0
            self.bytes = 0
            self.latencies = []
        }
        timer.resume()
        statsTimer = timer
    }
}
