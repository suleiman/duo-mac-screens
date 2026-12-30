import AVFoundation
import Speech

/// Dictation for the PC: listens through the phone's microphone, turns speech into text on the
/// device (nothing is sent anywhere) and hands each finished phrase to `onCommit`, which types it
/// into the PC as Unicode text, the same way swipe-typed words go.
///
/// Only finished phrases are handed over, so nothing has to be erased when the recogniser changes
/// its mind: the live transcript is shown in `partial` and typed once the speaker pauses. After a
/// pause the next phrase starts fresh; a longer silence (or `stop()`) ends the listening.
///
/// While listening, the shared audio session records as well as plays, so the PC's sound carries
/// on in headphones. On the phone's own speaker it is paused instead, so the microphone doesn't
/// hear it and type it back; key clicks are muted for the same reason.
@MainActor
final class Dictation: ObservableObject {
    @Published private(set) var isListening = false
    /// What has been heard of the phrase in progress.
    @Published private(set) var partial = ""

    /// A finished phrase, ready to be typed.
    var onCommit: ((String) -> Void)?
    /// Something the user should know: permission declined, language not supported.
    var onNotice: ((String) -> Void)?

    /// A pause this long ends a phrase, which is then typed.
    private static let phrasePause: TimeInterval = 1.5
    /// After a phrase, this much more silence stops the listening.
    private static let quietAfterPhrase: TimeInterval = 2.5
    /// Listening stops if nothing at all is said for this long.
    private static let quietFromStart: TimeInterval = 6

    /// Waiting for the permission prompts; a second tap cancels the start.
    private var starting = false
    private var recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var task: SFSpeechRecognitionTask?
    private let feed = AudioFeed()
    /// Counts recognition requests, so a result from an ended one is ignored.
    private var generation = 0
    private var timer: Timer?
    private var lastChange = Date()
    private var startedAt = Date()
    private var typedAnything = false

    func toggle() {
        if isListening || starting { stop() } else { start() }
    }

    /// Asks for speech and microphone access the first time, then starts listening.
    func start() {
        guard !isListening, !starting else { return }
        starting = true
        Task { [weak self] in
            let speech = await Dictation.speechAllowed()
            var microphone = false
            if speech { microphone = await Dictation.microphoneAllowed() }
            guard let self, self.starting else { return }
            self.starting = false
            guard speech, microphone else {
                self.onNotice?("Dictate needs the microphone and Speech Recognition. Turn them on in Settings ▸ Foldside.")
                return
            }
            self.begin()
        }
    }

    /// Stops listening. Whatever was heard of the current phrase is typed first.
    func stop() {
        starting = false
        guard isListening else { return }
        commitPhrase()
        isListening = false
        timer?.invalidate()
        timer = nil
        generation += 1
        feed.set(nil)
        task?.cancel()
        task = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        recognizer = nil
        ml_audio_set_muted(false)
        KeySounds.shared.muted = false
        // Back to playing only, as the stream and the key sounds set it up.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } catch {
            ml_log_line("Dictate: couldn't restore the audio session: \(error.localizedDescription)")
        }
    }

    // MARK: Listening

    private func begin() {
        guard !isListening else { return }
        // Follows the phone's language.
        guard let recognizer = SFSpeechRecognizer() else {
            onNotice?("Dictate isn't available in \(Self.languageName(Locale.current)).")
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            // Never falls back to recognition on a server: what is said stays on the phone.
            onNotice?("Dictate works on the device only, and \(Self.languageName(recognizer.locale)) isn't available for that on this iPhone.")
            return
        }
        guard recognizer.isAvailable else {
            onNotice?("Dictate isn't available right now. Check that Dictation is on in Settings ▸ General ▸ Keyboard.")
            return
        }

        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .default,
                                  options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try audio.setActive(true)
        } catch {
            ml_log_line("Dictate: couldn't start recording: \(error.localizedDescription)")
            restorePlayback()
            onNotice?("Dictate couldn't use the microphone.")
            return
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            restorePlayback()
            onNotice?("Dictate couldn't use the microphone.")
            return
        }
        Self.installTap(on: input, format: format, feed: feed)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            ml_log_line("Dictate: the microphone didn't start: \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            restorePlayback()
            onNotice?("Dictate couldn't use the microphone.")
            return
        }

        // The PC's sound from the phone's speaker would be heard and typed back.
        let onSpeaker = audio.currentRoute.outputs.contains {
            $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver
        }
        ml_audio_set_muted(onSpeaker)
        KeySounds.shared.muted = true

        self.engine = engine
        self.recognizer = recognizer
        partial = ""
        typedAnything = false
        startedAt = Date()
        lastChange = startedAt
        isListening = true
        startPhrase()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func restorePlayback() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
    }

    /// Starts recognising a new phrase; the microphone keeps running across phrases.
    private func startPhrase() {
        guard isListening, let recognizer else { return }
        let previous = task
        generation += 1
        let current = generation
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        feed.set(request)
        previous?.cancel()
        task = Self.recognize(request, with: recognizer) { [weak self] text, isFinal, failure in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.heard(text, isFinal: isFinal, failure: failure, generation: current)
                }
            }
        }
    }

    private func heard(_ text: String?, isFinal: Bool, failure: String?, generation: Int) {
        guard isListening, generation == self.generation else { return }
        if let text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != partial {
                partial = trimmed
                lastChange = Date()
            }
        }
        if let failure {
            ml_log_line("Dictate: recognition ended: \(failure)")
            let heardNothing = !typedAnything && partial.isEmpty
            let atOnce = Date().timeIntervalSince(startedAt) < 1
            stop()
            if heardNothing, atOnce {
                onNotice?("Dictate couldn't start. Check that Dictation is on in Settings ▸ General ▸ Keyboard.")
            }
        } else if isFinal {
            commitPhrase()
            startPhrase()
        }
    }

    private func tick() {
        guard isListening else { return }
        let quiet = Date().timeIntervalSince(lastChange)
        if !partial.isEmpty {
            if quiet >= Self.phrasePause {
                commitPhrase()
                startPhrase()
            }
        } else if quiet >= (typedAnything ? Self.quietAfterPhrase : Self.quietFromStart) {
            stop()
        }
    }

    /// Hands over the phrase heard so far, if there is one.
    private func commitPhrase() {
        let text = partial
        partial = ""
        lastChange = Date()
        guard !text.isEmpty else { return }
        typedAnything = true
        onCommit?(text)
    }

    // MARK: Off the main thread
    // These run on the audio and speech frameworks' own threads, so they touch nothing of the
    // main actor's: the tap only appends to the current request, and results come back as values.

    /// The recognition request the microphone is feeding, swapped between phrases.
    private final class AudioFeed: @unchecked Sendable {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?

        func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
            lock.lock()
            self.request = request
            lock.unlock()
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            let request = self.request
            lock.unlock()
            request?.append(buffer)
        }
    }

    private nonisolated static func installTap(on input: AVAudioInputNode, format: AVAudioFormat, feed: AudioFeed) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            feed.append(buffer)
        }
    }

    private nonisolated static func recognize(
        _ request: SFSpeechAudioBufferRecognitionRequest, with recognizer: SFSpeechRecognizer,
        deliver: @escaping @Sendable (_ text: String?, _ isFinal: Bool, _ failure: String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            deliver(result?.bestTranscription.formattedString, result?.isFinal ?? false, error?.localizedDescription)
        }
    }

    private nonisolated static func speechAllowed() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private nonisolated static func microphoneAllowed() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private static func languageName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? "this language"
    }
}
