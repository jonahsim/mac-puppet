import AVFoundation
import Network
import RoyalVNCKit
import UIKit

/// The connection to Mac Puppet Helper, for both Video and Trackpad. Video
/// shows its H.264 stream, acknowledging each frame so the Mac never runs ahead
/// of the network. Input goes back on the same connection.
@MainActor
final class VideoSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    /// Play the Mac's sound on the phone. Remembered between connections.
    var soundOn = UserDefaults.standard.bool(forKey: "videoSound") {
        didSet {
            UserDefaults.standard.set(soundOn, forKey: "videoSound")
            applySound()
        }
    }

    /// Video with no picture or sound, leaving the link to file sharing as
    /// Trackpad does. Lasts until turned back on or a new connection.
    var displayOff = false {
        didSet {
            guard displayOff != oldValue else { return }
            send(.picture, Data([displayOff ? 0 : 1]))
            applySound()
            guard displayOff else { return }
            clearPicture()
            // No frame is coming to mark the session as up.
            if authenticated { markConnected() }
        }
    }
    private var playsSound: Bool { soundOn && !trackpadOnly && !displayOff }

    private func applySound() {
        audio.setSound(playsSound)
        send(.sound, Data([playsSound ? 1 : 0]))
    }

    private func markConnected() {
        reconnectUntil = nil
        if phase != .connected { phase = .connected }
    }

    private func clearPicture() {
        held = []
        format = nil
        askedForFormat = false
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }
    @Published var inputLocked = false
    private lazy var audio = PhoneAudio()

    /// Set while watching (Video, keyboard hidden). With the sound playing
    /// here, each frame is then shown `pictureHold` after it arrives, closer
    /// to the sound, which is buffered at least that long. Otherwise frames
    /// show at once so the pointer responds. The Mac also captures at 60 fps
    /// while this is set.
    var holdsPicture = false {
        didSet {
            send(.watching, Data([holdsPicture ? 1 : 0]))
            if !holdsPicture { releaseHeld(all: true) }
        }
    }
    private static let pictureHold = DispatchTimeInterval.milliseconds(100)
    /// Frames waiting their turn, in arrival order, each with the format it came under.
    private var held: [(video: Data, format: CMVideoFormatDescription?, due: DispatchTime)] = []
    private var releaseScheduled = false

    /// The view's layer; lives here so frames can arrive before the view does.
    let displayLayer = AVSampleBufferDisplayLayer()

    /// The shown display's size and cursor position, and how many displays the
    /// Mac has, once the helper sends them.
    private(set) var screen: (size: CGSize, cursor: CGPoint, displays: Int)?
    var onScreen: ((CGSize, CGPoint, Int) -> Void)?

    /// The Mac's volume and screen brightness, 0–100. Nil until reported, and
    /// when there is nothing to set.
    private(set) var macVolume: Int? {
        didSet { onLevelsChange?() }
    }
    private(set) var macBrightness: Int? {
        didSet { onLevelsChange?() }
    }
    var onLevelsChange: (() -> Void)?
    var onClipboardStatus: ((String) -> Void)?
    /// File sharing, on a second connection beside this one.
    private(set) var files: FileLink?
    private var fileSide: NWConnection?
    private var fileRetryDelay = 3.0
    private var pendingClipboard: VideoProtocol.Kind?

    /// In trackpad use the Mac moves its own pointer by what `move(by:)` sends,
    /// so it can cross displays, and positions passed in are ignored.
    var isTrackpad = true
    private var moveRemainder: CGPoint = .zero
    private var magnifyRemainder: CGFloat = 0

    private var connection: NWConnection?
    private var browser: NWBrowser?
    /// Attempts at each address on this phone's hotspot, while looking for the Mac there.
    private var probes: [NWConnection] = []
    private var host = ""
    /// How to reach the Mac: Tailscale, peer-to-peer Wi-Fi, or straight across
    /// the phone's hotspot to the address the helper gave.
    /// `automatic` picks each time: the phone's hotspot if the Mac is on it,
    /// Tailscale if the phone has Wi-Fi or cellular data, direct otherwise.
    enum Route: Equatable {
        case automatic
        case direct
        case hotspot(String)
    }
    private var route = Route.automatic
    @Published private(set) var usingDirect = false

    func switchToDirect() {
        guard phase == .connecting, !usingDirect else { return }
        route = .direct
        open()
    }

    /// Set when the latest attempt went through Tailscale.
    private var triedTailscale = false
    /// Tailscale couldn't reach the Mac; the connect screen offers direct instead.
    @Published private(set) var offerDirect = false
    /// Input and volume only; the Mac captures nothing and no picture arrives.
    private(set) var trackpadOnly = false
    /// Set when we drop the connection because the app went to the background.
    private var resumeWhenActive = false
    /// While set and in the future, failures are retried instead of reported.
    private var reconnectUntil: Date?
    private var heartbeat: Task<Void, Never>?
    private var lastHeard = Date()
    // A wake check uses Trackpad authentication without audio, input or UI.
    // Keep the key in memory only for this attempt while the phone may lock.
    private let wakeKey: String?
    private(set) var wakePings = 0

    init(wakeKey: String? = nil) { self.wakeKey = wakeKey }

    private var authenticated = false
    private var buttons: UInt8 = 0
    private var scrollRemainder: CGPoint = .zero
    private var serverNonce = Data()
    private var clientNonce = Data()
    private var format: CMVideoFormatDescription?
    private var askedForFormat = false

    var isActive: Bool { phase == .connecting || phase == .connected }
    var isReconnecting: Bool { phase == .connecting && reconnectUntil != nil }

    /// The helper's access key, handed over once from the Mac by launching the
    /// app with MACPUPPET_VIDEO_KEY set, then kept in the Keychain.
    static func importKeyFromEnvironment() {
        let environment = ProcessInfo.processInfo.environment
        if let key = environment["MACPUPPET_VIDEO_KEY"] ?? environment["MACPOCKET_VIDEO_KEY"] {
            PasswordStore.save(key, account: "video-key")
        }
    }

    /// `retryFor` keeps trying that long, say while a Mac that just joined the
    /// hotspot brings Tailscale up.
    func connect(host: String, trackpadOnly: Bool, route: Route = .automatic, retryFor: TimeInterval = 0) {
        inputLocked = false
        displayOff = false
        self.host = host
        self.trackpadOnly = wakeKey != nil || trackpadOnly
        self.route = route
        offerDirect = false
        resumeWhenActive = false
        reconnectUntil = retryFor > 0 ? Date() + retryFor : nil
        open()
    }

    private func open() {
        teardown()
        guard let key = wakeKey ?? PasswordStore.load(account: "video-key") else {
            phase = .failed("No access key yet. In Mac Puppet Helper on your Mac, choose Set Up & Pair iPhone and scan the code with the Camera app.")
            return
        }
        clientNonce = VideoProtocol.nonce()
        serverNonce = Data()
        usingDirect = route == .direct
        phase = .connecting
        triedTailscale = false
        switch route {
        case .automatic where HotspotSender.hotspotHasClients():
            // The Mac may be on this phone's hotspot, where Tailscale would
            // detour through its relay over cellular.
            findMacOnHotspot(key: key)
        case .automatic:
            startTailscaleOrDirect(key: key)
        case .direct:
            findNearbyMac(key: key)
        case .hotspot(let address):
            start(NWConnection(host: NWEndpoint.Host(address),
                               port: NWEndpoint.Port(rawValue: VideoProtocol.nearbyPort)!,
                               using: VideoProtocol.secureParameters(key: key, peerToPeer: false)), key: key)
        }
        if wakeKey == nil { UIApplication.shared.isIdleTimerDisabled = true }
        startHeartbeat()
    }

    /// With no Wi-Fi or data on the phone, Tailscale can't work, so go direct.
    private func startTailscaleOrDirect(key: String) {
        guard PhoneNetwork.hasNetwork else { return findNearbyMac(key: key) }
        guard !host.trimmingCharacters(in: .whitespaces).isEmpty else {
            offerDirect = true
            return fail("Enter the Mac's Tailscale name or IP, or connect directly. \(Self.directRange)", retry: false)
        }
        triedTailscale = true
        start(NWConnection(host: NWEndpoint.Host(host.trimmingCharacters(in: .whitespaces)),
                           port: NWEndpoint.Port(rawValue: VideoProtocol.port)!,
                           using: VideoProtocol.secureParameters(key: key, peerToPeer: false)), key: key)
    }

    /// Tries every address the hotspot hands out at once. Only the helper
    /// holding the access key completes the encrypted handshake; if none does
    /// within 2 seconds, falls back to Tailscale.
    private func findMacOnHotspot(key: String) {
        let parameters = { VideoProtocol.secureParameters(key: key, peerToPeer: false) }
        probes = (2...14).map { last in
            NWConnection(host: NWEndpoint.Host("172.20.10.\(last)"),
                         port: NWEndpoint.Port(rawValue: VideoProtocol.nearbyPort)!, using: parameters())
        }
        let attempt = probes
        func settle(_ winner: NWConnection?) {
            guard probes.first === attempt.first else { return }  // already settled, or torn down
            probes = []
            for probe in attempt where probe !== winner {
                probe.stateUpdateHandler = nil
                probe.cancel()
            }
            if let winner { start(winner, key: key) } else { startTailscaleOrDirect(key: key) }
        }
        for probe in attempt {
            probe.stateUpdateHandler = { state in
                MainActor.assumeIsolated { if case .ready = state { settle(probe) } }
            }
            probe.start(queue: .main)
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            settle(nil)
        }
    }

    /// Added wherever the app suggests connecting directly.
    static let directRange = "(Short range, with the Mac in the same room.)"

    /// Looks for the helper over peer-to-peer Wi-Fi only, so a Mac on the same
    /// network isn't reached through it instead.
    private func findNearbyMac(key: String) {
        usingDirect = true
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: VideoProtocol.directService, domain: nil), using: parameters)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, browser === self.browser else { return }
                for result in results {
                    guard let interface = result.interfaces.first(where: { VideoProtocol.isPeerToPeer($0.name) })
                    else { continue }
                    browser.cancel()
                    self.browser = nil
                    let parameters = VideoProtocol.secureParameters(key: key)
                    parameters.requiredInterface = interface
                    self.start(NWConnection(to: result.endpoint, using: parameters), key: key)
                    return
                }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, browser === self.browser, case .failed(let error) = state else { return }
                self.fail("Can't look for the Mac nearby: \(error.localizedDescription). Is Local Network allowed for Mac Puppet?")
            }
        }
        browser.start(queue: .main)
        if wakeKey != nil { return }  // discovery stays open for the wake search
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, browser === self.browser else { return }
            self.fail("Couldn't find the Mac nearby. Direct Wi-Fi connection needs iPhone and Mac Wi-Fi on, and the Mac awake in the same room.")
        }
    }

    /// Also takes a connection that is already open.
    private func start(_ connection: NWConnection, key: String) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, connection === self.connection else { return }
                switch state {
                case .ready:
                    self.begin(connection, key: key)
                case .waiting(let error), .failed(let error):
                    if case .tls = error {
                        // Something answered, so offering to connect directly won't help.
                        self.triedTailscale = false
                        self.fail("Couldn't set up encryption with the Mac. Check that its helper is up to date and has this phone's access key.")
                    } else {
                        self.fail("Can't reach Mac Puppet Helper: \(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
        }
        if connection.state == .setup {
            connection.start(queue: .main)
        } else if connection.state == .ready {
            begin(connection, key: key)
        }
    }

    /// Reads from a connection that is up, once it shows the encryption it
    /// agreed on.
    private func begin(_ connection: NWConnection, key: String) {
        guard VideoProtocol.isSecure(connection) else {
            return fail("The Mac didn't offer the expected encryption. Update Mac Puppet and its helper.",
                        retry: false)
        }
        readNext(from: connection, key: key)
    }

    /// Runs from the start of a connection, so a stalled handshake counts too.
    private func startHeartbeat() {
        lastHeard = Date()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(VideoProtocol.pingInterval))
                guard let self, !Task.isCancelled else { return }
                if self.wakeKey != nil, self.browser != nil {
                    self.lastHeard = Date()
                    continue
                }
                if Date().timeIntervalSince(self.lastHeard) > VideoProtocol.silenceLimit {
                    return self.fail("Lost contact with the Mac.")
                }
                self.send(.ping)
            }
        }
    }

    func disconnect() {
        resumeWhenActive = false
        reconnectUntil = nil
        teardown()
        phase = .idle
    }

    /// iOS kills sockets of suspended apps, so close cleanly and reconnect on
    /// return. The phase stays active so the video screen stays up.
    func suspend() {
        guard isActive else { return }
        resumeWhenActive = true
        teardown()
        phase = .connecting
    }

    func resumeIfNeeded() {
        guard resumeWhenActive else { return }
        resumeWhenActive = false
        reconnectUntil = Date() + VideoProtocol.reconnectWindow
        open()
    }

    /// A session that was working, or is resuming, is retried for a while.
    private func fail(_ message: String, retry: Bool = true) {
        if wakeKey != nil {
            teardown()
            phase = .failed(message)
            return
        }
        if phase == .connected { reconnectUntil = Date() + VideoProtocol.reconnectWindow }
        teardown()
        guard retry, let deadline = reconnectUntil, Date() < deadline else {
            reconnectUntil = nil
            // Reachability, not a key problem: direct may still work.
            if retry, triedTailscale {
                offerDirect = true
                return offerDirectAfter(message)
            }
            phase = .failed(message)
            return
        }
        phase = .connecting
        Task {
            try? await Task.sleep(for: .seconds(3))
            // Skip if the user left, or something else already reconnected.
            if phase == .connecting, connection == nil, browser == nil, probes.isEmpty, !resumeWhenActive {
                open()
            }
        }
    }

    /// Shows why Tailscale failed, then blames the Wi-Fi if a check finds it
    /// has no internet.
    private func offerDirectAfter(_ message: String) {
        let offer = " Connect directly? \(Self.directRange)"
        let shown = Phase.failed(message + offer)
        phase = shown
        Task {
            // Unless the user has moved on during the check.
            if await PhoneNetwork.wifiLacksInternet(), phase == shown {
                phase = .failed("Can't reach internet through connected Wi-Fi." + offer)
            }
        }
    }

    private func teardown() {
        heartbeat?.cancel()
        heartbeat = nil
        browser?.browseResultsChangedHandler = nil
        browser?.stateUpdateHandler = nil
        browser?.cancel()
        browser = nil
        for probe in probes {
            probe.stateUpdateHandler = nil
            probe.cancel()
        }
        probes = []
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        if wakeKey == nil { audio.stop() }
        clearPicture()
        let link = files
        files = nil  // first, so its close doesn't schedule a retry
        link?.stop()
        fileSide?.cancel()
        fileSide = nil
        fileRetryDelay = 3
        authenticated = false
        pendingClipboard = nil
        buttons = 0
        screen = nil
        macVolume = nil
        macBrightness = nil
        if wakeKey == nil { UIApplication.shared.isIdleTimerDisabled = false }
        wakePings = 0
    }

    private func readNext(from connection: NWConnection, key: String) {
        VideoProtocol.receive(on: connection, maxLength: 8 << 20) { [weak self] message in
            MainActor.assumeIsolated {
                guard let self, connection === self.connection else { return }
                guard let (kind, payload) = message else {
                    return self.fail("Mac Puppet Helper closed the connection.")
                }
                self.lastHeard = Date()
                guard self.authenticated || self.authenticate(kind, payload, key: key) else {
                    return self.fail("The Mac didn't prove it has your video key.", retry: false)
                }
                switch kind {
                case .ping where self.wakeKey != nil:
                    self.wakePings += 1
                case .welcome where self.wakeKey != nil:
                    self.phase = .connected
                case .welcome:
                    self.openFiles(beside: connection, key: key)
                    self.startAudio()
                    self.send(.watching, Data([self.holdsPicture ? 1 : 0]))
                    if self.displayOff { self.send(.picture, Data([0])) }
                    // There is no first frame to wait for.
                    if self.trackpadOnly || self.displayOff { self.markConnected() }
                case .macVolume where payload.count == 1:
                    self.macVolume = Self.level(payload)
                case .macBrightness where payload.count == 1:
                    self.macBrightness = Self.level(payload)
                case .copy where self.pendingClipboard == .copy:
                    self.pendingClipboard = nil
                    if let text = VideoProtocol.clipboardText(payload) {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                        self.onClipboardStatus?("Copied to iPhone")
                    } else {
                        self.onClipboardStatus?("No Mac text to copy (1 MB max)")
                    }
                case .paste where self.pendingClipboard == .paste:
                    self.pendingClipboard = nil
                    self.onClipboardStatus?(payload == Data([1]) ? "Sent to Mac" : "Couldn’t paste on Mac")
                case .audioFormat:
                    self.audio.setFormat(payload)
                case .audio:
                    self.audio.play(payload)
                case .screen where payload.count == 9:
                    let value = { CGFloat(payload.bigEndianUInt16(at: $0)) }
                    let screen = (size: CGSize(width: value(0), height: value(2)),
                                  cursor: CGPoint(x: value(4), y: value(6)),
                                  displays: Int(payload[payload.startIndex + 8]))
                    self.screen = screen
                    self.onScreen?(screen.size, screen.cursor, screen.displays)
                case .format:
                    self.format = Self.makeFormat(payload)
                    if self.format != nil { self.askedForFormat = false }
                case .frame where payload.count > 4:
                    // One may still be on its way after the display goes off.
                    if !self.displayOff { self.show(Data(payload.dropFirst(4))) }
                    self.send(.ack, Data(payload.prefix(4)))
                default:
                    break
                }
                self.readNext(from: connection, key: key)
            }
        }
    }

    /// An older helper refuses the file connection every time, so retries back off.
    private func openFiles(beside connection: NWConnection, key: String) {
        guard connection === self.connection, authenticated, files == nil, fileSide == nil else { return }
        let parameters = VideoProtocol.secureParameters(key: key, peerToPeer: usingDirect)
        parameters.requiredInterface = connection.parameters.requiredInterface
        let side = NWConnection(to: connection.endpoint, using: parameters)
        fileSide = side
        FileLink.open(side, key: key) { [weak self] link in
            guard let self, side === self.fileSide, connection === self.connection else { link?.stop(); return }
            guard let link else { return self.retryFiles(beside: connection, key: key) }
            self.fileRetryDelay = 3
            self.files = link
            link.onClose = { [weak self, weak link] in
                guard let self, let link, link === self.files else { return }
                self.files = nil
                self.retryFiles(beside: connection, key: key)
            }
        }
    }

    private func retryFiles(beside connection: NWConnection, key: String) {
        fileSide = nil
        let delay = fileRetryDelay
        fileRetryDelay = min(delay * 2, 60)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.openFiles(beside: connection, key: key)
        }
    }

    /// Clipboard access only on an explicit shortcut in a live session.
    func transferClipboard(copy: Bool) {
        guard authenticated, pendingClipboard == nil else { return }
        if copy {
            pendingClipboard = .copy
            send(.copy)
        } else {
            guard let data = VideoProtocol.clipboardData(UIPasteboard.general.string) else {
                onClipboardStatus?("No iPhone text to paste (1 MB max)")
                return
            }
            pendingClipboard = .paste
            send(.paste, data)
        }
    }

    func setMacVolume(_ percent: Int) {
        guard percent != macVolume else { return }
        macVolume = percent
        send(.volume, Data([UInt8(clamping: percent)]))
    }

    /// The mic button's dictation needs the phone's audio session to record.
    func setRecording(_ on: Bool) {
        audio.setRecording(on)
    }

    func setMacBrightness(_ percent: Int) {
        guard percent != macBrightness else { return }
        macBrightness = percent
        send(.brightness, Data([UInt8(clamping: percent)]))
    }

    private static func level(_ payload: Data) -> Int? {
        let value = payload[payload.startIndex]
        return value == VideoProtocol.noLevel ? nil : Int(value)
    }

    private func startAudio() {
        audio.onMacVolume = { [weak self] percent in
            guard let self, !self.inputLocked else { return }
            self.setMacVolume(percent)
        }
        // Without sound here, the volume buttons drive the Mac.
        audio.start(soundOn: playsSound)
        send(.sound, Data([playsSound ? 1 : 0]))
    }

    /// Handles the two handshake messages. False means the other end is not
    /// our helper.
    private func authenticate(_ kind: VideoProtocol.Kind, _ payload: Data, key: String) -> Bool {
        switch kind {
        case .challenge where serverNonce.isEmpty:
            serverNonce = payload
            let proof = VideoProtocol.proof(key: key, role: "phone", serverNonce, clientNonce)
            let mode: VideoProtocol.Mode = trackpadOnly ? .trackpad : .video
            connection?.send(content: VideoProtocol.message(.hello, clientNonce + proof + Data([mode.rawValue])),
                             completion: .idempotent)
            return true
        case .welcome:
            authenticated = VideoProtocol.isValid(payload, key: key, role: "mac", clientNonce, serverNonce)
            return authenticated
        default:
            return false
        }
    }

    private func send(_ kind: VideoProtocol.Kind, _ payload: Data = Data()) {
        guard authenticated else { return }
        connection?.send(content: VideoProtocol.message(kind, payload), completion: .idempotent)
    }

    private func show(_ video: Data) {
        // Not with AirPods: their own delay is too long to wait for.
        let hold = holdsPicture && soundOn && !trackpadOnly && !audio.isBluetooth
        // Frames must reach the decoder in order, so none overtakes one still waiting.
        guard hold || !held.isEmpty else { return display(video, format: format) }
        held.append((video, format, .now() + (hold ? Self.pictureHold : .seconds(0))))
        scheduleRelease()
    }

    private func scheduleRelease() {
        guard !releaseScheduled, let first = held.first else { return }
        releaseScheduled = true
        DispatchQueue.main.asyncAfter(deadline: first.due) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releaseScheduled = false
                self.releaseHeld(all: false)
            }
        }
    }

    private func releaseHeld(all: Bool) {
        while let first = held.first, all || first.due <= .now() {
            held.removeFirst()
            display(first.video, format: first.format)
        }
        scheduleRelease()
    }

    private func display(_ video: Data, format: CMVideoFormatDescription?) {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            send(.keyframeRequest)
            return
        }
        // Without a format nothing can be shown; a keyframe brings a new one.
        if format == nil, !askedForFormat {
            askedForFormat = true
            send(.keyframeRequest)
        }
        guard let format, let sample = Self.makeSample(video, format: format) else { return }
        renderer.enqueue(sample)
        markConnected()
    }

    private static func makeFormat(_ payload: Data) -> CMVideoFormatDescription? {
        let bytes = [UInt8](payload)
        guard bytes.count > 2 else { return nil }
        let spsLength = Int(bytes[0]) << 8 | Int(bytes[1])
        guard spsLength > 0, bytes.count > 2 + spsLength else { return nil }
        let sps = Array(bytes[2..<(2 + spsLength)])
        let pps = Array(bytes[(2 + spsLength)...])
        var format: CMVideoFormatDescription?
        sps.withUnsafeBufferPointer { sps in
            pps.withUnsafeBufferPointer { pps in
                let pointers = [sps.baseAddress!, pps.baseAddress!]
                let sizes = [sps.count, pps.count]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        return format
    }

    private static func makeSample(_ video: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: video.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: video.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block,
            video.withUnsafeBytes({
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: video.count)
            }) == noErr else { return nil }

        var sample: CMSampleBuffer?
        var size = video.count
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }

        // Show each frame as soon as it is decoded; there is no playback clock.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(first,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

// MARK: - RemoteInput

extension VideoSession: RemoteInput {
    func mouseMove(x: UInt16, y: UInt16) {
        if isTrackpad { return sendMove(dx: 0, dy: 0) }
        var payload = Data()
        payload.appendBigEndian(x)
        payload.appendBigEndian(y)
        payload.append(buttons)
        send(.pointer, payload)
    }

    /// Moves the Mac's pointer relatively, in Mac points.
    func move(by delta: CGPoint) {
        moveRemainder.x += delta.x
        moveRemainder.y += delta.y
        let dx = Int16(clamping: Int(moveRemainder.x))
        let dy = Int16(clamping: Int(moveRemainder.y))
        guard dx != 0 || dy != 0 else { return }
        moveRemainder.x -= CGFloat(dx)
        moveRemainder.y -= CGFloat(dy)
        sendMove(dx: dx, dy: dy)
    }

    private func sendMove(dx: Int16, dy: Int16) {
        var payload = Data()
        payload.appendBigEndian(dx)
        payload.appendBigEndian(dy)
        payload.append(buttons)
        send(.move, payload)
    }

    /// Passes a pinch on to the Mac. `amount` is the change since the last
    /// call, where 0.1 means 10% bigger.
    func magnify(by amount: CGFloat, phase: VideoProtocol.MagnifyPhase) {
        if phase == .began { magnifyRemainder = 0 }
        magnifyRemainder += amount * 1000
        let thousandths = Int16(clamping: Int(magnifyRemainder))
        magnifyRemainder -= CGFloat(thousandths)
        guard thousandths != 0 || phase != .changed else { return }
        var payload = Data()
        payload.appendBigEndian(thousandths)
        payload.append(phase.rawValue)
        send(.magnify, payload)
    }

    func perform(_ action: VideoProtocol.Action) {
        send(.action, Data([action.rawValue]))
    }

    /// Puts the pointer on the next display, which video then shows.
    func showNextDisplay() {
        send(.nextDisplay)
    }

    func mouseButtonDown(_ button: VNCMouseButton, x: UInt16, y: UInt16) {
        buttons |= Self.mask(button)
        mouseMove(x: x, y: y)
    }

    func mouseButtonUp(_ button: VNCMouseButton, x: UInt16, y: UInt16) {
        buttons &= ~Self.mask(button)
        mouseMove(x: x, y: y)
    }

    private static func mask(_ button: VNCMouseButton) -> UInt8 {
        switch button {
        case .left: 1
        case .middle: 2
        case .right: 4
        @unknown default: 0
        }
    }

    func beginScroll() {
        scrollRemainder = .zero
    }

    func scroll(by delta: CGPoint, x: UInt16, y: UInt16) {
        // Mac pixels per point of finger movement.
        let speed: CGFloat = 3
        scrollRemainder.x += delta.x * speed
        scrollRemainder.y += delta.y * speed
        let dx = Int16(clamping: Int(scrollRemainder.x))
        let dy = Int16(clamping: Int(scrollRemainder.y))
        guard dx != 0 || dy != 0 else { return }
        scrollRemainder.x -= CGFloat(dx)
        scrollRemainder.y -= CGFloat(dy)

        mouseMove(x: x, y: y)  // scroll lands under the pointer
        var payload = Data()
        payload.appendBigEndian(dx)
        payload.appendBigEndian(dy)
        send(.scroll, payload)
    }

    func keyDown(_ key: VNCKeyCode) { sendKey(key, down: true) }
    func keyUp(_ key: VNCKeyCode) { sendKey(key, down: false) }

    private func sendKey(_ key: VNCKeyCode, down: Bool) {
        var payload = Data()
        payload.appendBigEndian(key.rawValue)
        payload.append(down ? 1 : 0)
        send(.key, payload)
    }
}
