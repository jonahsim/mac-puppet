import AVFoundation

/// The phone's side of sound in video mode: plays the Mac's audio, and watches
/// the volume buttons. While active, either
///   - sound on:  the buttons set the phone's playback volume, as usual, or
///   - sound off: each press is reported so the Mac's volume can follow.
@MainActor
final class PhoneAudio {
    /// 0–100, only while the Mac's sound isn't playing on the phone.
    var onMacVolume: ((Int) -> Void)?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var decoder: AudioCodec.Decoder?
    private var active = false
    private var soundOn = false
    /// The mic button's dictation is listening.
    private var recording = false

    private var volumeWatch: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []
    private var route = ""
    /// Sound is going to AirPods or other Bluetooth audio, which adds a delay
    /// of its own (150–250 ms) that a short hold on the picture can't match.
    private(set) var isBluetooth = false

    /// Samples scheduled but not yet played.
    private var queued: AVAudioFrameCount = 0
    private var dropping = false
    /// Bumped on every flush so late completions don't count.
    private var generation = 0

    // Delay is bounded: start playing at about 100 ms buffered, and past
    // 250 ms discard packets until back down.
    private let target = AVAudioFrameCount(AudioCodec.sampleRate * 0.1)
    private let limit = AVAudioFrameCount(AudioCodec.sampleRate * 0.25)
    /// After a burst the queue can sit high, holding the sound back for no
    /// reason. If it hasn't dipped below `floor` for 3 seconds, drop a packet
    /// every half second until it does.
    private let floor = AVAudioFrameCount(AudioCodec.sampleRate * 0.05)
    private var aboveFloorSince: Date?
    private var lastDrain = Date.distantPast

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: AudioCodec.pcm)
    }

    func start(soundOn: Bool) {
        active = true
        self.soundOn = soundOn
        configure()
        watch()
    }

    func setSound(_ on: Bool) {
        soundOn = on
        guard active else { return }
        configure()
    }

    /// Dictation needs a session that records; it ends with the dictation.
    func setRecording(_ on: Bool) {
        guard on != recording else { return }
        recording = on
        guard active else { return }
        configure()
    }

    func stop() {
        guard active else { return }
        active = false
        volumeWatch = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        flush()
        engine.stop()
        decoder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func setFormat(_ cookie: Data) {
        flush()
        decoder = AudioCodec.Decoder(cookie: cookie)
    }

    func play(_ packet: Data) {
        guard active, soundOn, engine.isRunning, let buffer = decoder?.decode(packet) else { return }
        if queued > limit { dropping = true }
        if queued <= target { dropping = false }
        guard !dropping, !shouldDrain() else { return }

        // Ran dry: wait for a cushion again instead of stuttering.
        if queued == 0 { player.pause() }

        let frames = buffer.frameLength
        let current = generation
        queued += frames
        // .dataRendered, not .dataPlayedBack: the latter includes the device's
        // own delay (large on AirPods), which looks like a backlog and makes
        // the catch-up logic throw sound away.
        player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
            Task { @MainActor in
                guard let self, current == self.generation else { return }
                self.queued -= min(frames, self.queued)
            }
        }
        if !player.isPlaying, queued >= target { player.play() }
    }

    private func shouldDrain() -> Bool {
        guard queued > floor else {
            aboveFloorSince = nil
            return false
        }
        let now = Date()
        let since = aboveFloorSince ?? now
        aboveFloorSince = since
        guard now.timeIntervalSince(since) > 3, now.timeIntervalSince(lastDrain) > 0.5 else { return false }
        lastDrain = now
        return true
    }

    private func flush() {
        generation += 1
        player.stop()
        queued = 0
        dropping = false
        aboveFloorSince = nil
    }

    private func configure() {
        let session = AVAudioSession.sharedInstance()
        flush()
        engine.stop()
        do {
            if recording {
                // The Mac's sound, if on, keeps playing through the speaker or AirPods.
                try session.setCategory(.playAndRecord, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            } else {
                // Ambient + mixing leaves the user's own music playing.
                try session.setCategory(soundOn ? .playback : .ambient,
                                        options: soundOn ? [] : [.mixWithOthers])
            }
            try session.setActive(true)
            if soundOn { try engine.start() }
        } catch {
            print("Audio setup failed: \(error)")
        }
        route = Self.routeName()
        isBluetooth = Self.routeIsBluetooth()
    }

    private func watch() {
        volumeWatch = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let volume = change.newValue else { return }
            Task { @MainActor in self?.volumeChanged(volume) }
        }

        let center = NotificationCenter.default
        // A call ending leaves the engine stopped: set everything up again.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                            object: nil, queue: .main) { [weak self] note in
            let ended = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                == AVAudioSession.InterruptionType.ended.rawValue
            MainActor.assumeIsolated {
                guard let self, self.active, ended else { return }
                self.configure()
            }
        })
        // A route change (AirPods) may stop the engine. If it is still running,
        // leave it alone so the buffer isn't thrown away.
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isBluetooth = Self.routeIsBluetooth() }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                            object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active, self.soundOn, !self.engine.isRunning else { return }
                self.flush()
                try? self.engine.start()
            }
        })
    }

    private func volumeChanged(_ volume: Float) {
        // Headphones have their own level; switching to them isn't a press.
        let now = Self.routeName()
        defer { route = now }
        guard active, !soundOn, now == route else { return }
        onMacVolume?(Int((volume * 100).rounded()))
    }

    private static func routeIsBluetooth() -> Bool {
        let bluetooth: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { bluetooth.contains($0.portType) }
    }

    private static func routeName() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid).joined()
    }
}
