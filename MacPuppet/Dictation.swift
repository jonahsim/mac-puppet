import AVFoundation
import Speech
import UIKit

/// Speech to text for the mic button shown over video while the keyboard is
/// hidden. iOS gives apps no way to start keyboard dictation, so this listens
/// with the Speech framework instead, on the phone where it can. Each result is
/// everything heard since starting, revised as recognition goes on.
@MainActor
final class Dictation {
    var onText: ((String) -> Void)?
    /// Called on starting and on stopping.
    var onListeningChange: ((Bool) -> Void)?
    /// The microphone is wanted (true) or done with; the audio session follows.
    var onMicrophone: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var isListening = false

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapped = false
    private var usingMicrophone = false
    /// Bumped on every start and stop, so late results from an old task are dropped.
    private var generation = 0
    /// After a pause iOS may begin a fresh transcription; `earlier` keeps what
    /// came before it.
    private var earlier = ""
    private var current = ""
    private var utteranceEnded = false
    private var idle: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    /// Stops after this long without new words, so a forgotten mic doesn't stay on.
    private static let idleLimit: Duration = .seconds(20)

    func start() {
        guard !isListening else { return }
        isListening = true
        generation += 1
        let started = generation
        earlier = ""
        current = ""
        utteranceEnded = false
        onListeningChange?(true)

        // Leaving the app or a phone call ends it.
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, AVAudioSession.interruptionNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            })
        }

        Task {
            let allowed = await Self.authorize()
            guard started == generation else { return }  // stopped while asking
            guard allowed else {
                stop()
                onFailure?("Dictation needs the microphone and speech recognition. Allow them for Mac Puppet in Settings.")
                return
            }
            do {
                try begin(started)
            } catch {
                stop()
                onFailure?(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard isListening else { return }
        isListening = false
        generation += 1
        idle?.cancel()
        idle = nil
        task?.cancel()
        task = nil
        request?.endAudio()
        request = nil
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if usingMicrophone {
            usingMicrophone = false
            onMicrophone?(false)
        }
        onListeningChange?(false)
    }

    private func begin(_ generation: Int) throws {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            throw Failure("Speech recognition isn't available right now.")
        }
        usingMicrophone = true
        onMicrophone?(true)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        // On the phone where possible: nothing leaves it, and there's no time limit.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw Failure("No microphone is available.") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.feed(request))
        tapped = true
        engine.prepare()
        try engine.start()

        self.request = request
        task = recognizer.recognitionTask(with: request, resultHandler: Self.handler(self, generation))
        resetIdle()
    }

    private func heard(_ text: String?, pause: Bool, done: Bool, generation: Int) {
        guard generation == self.generation else { return }
        if let text {
            if utteranceEnded, !text.hasPrefix(current) {
                // A fresh transcription after a pause: keep what was said before it.
                earlier = Self.joined(earlier, current)
            }
            utteranceEnded = pause
            if text != current { resetIdle() }
            current = text
            onText?(Self.joined(earlier, current))
        }
        if done { stop() }
    }

    private func resetIdle() {
        idle?.cancel()
        let started = generation
        idle = Task { [weak self] in
            try? await Task.sleep(for: Self.idleLimit)
            guard !Task.isCancelled, let self, started == self.generation else { return }
            self.stop()
        }
    }

    private static func joined(_ a: String, _ b: String) -> String {
        [a, b].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private nonisolated static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    // Both run off the main thread, so they're made outside the main actor.

    private nonisolated static func feed(_ request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func handler(_ dictation: Dictation, _ generation: Int)
        -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak dictation] result, error in
            let text = result?.bestTranscription.formattedString
            // Set on the result that closes an utterance.
            let pause = result?.speechRecognitionMetadata != nil
            let done = (result?.isFinal ?? false) || error != nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    dictation?.heard(text, pause: pause, done: done, generation: generation)
                }
            }
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
