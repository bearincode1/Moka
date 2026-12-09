import AVFoundation
@preconcurrency import Speech

/// Dictation through Apple's Speech framework, recognised on this Mac only: audio is never sent to a server.
/// Only ever created where `DictationAvailability.bundleAllows` holds, since asking for the microphone without
/// usage strings ends the process.
@MainActor public final class SpeechDictationEngine: DictationEngine {
    static let noLanguageMessage = "Dictation isn't available for this Mac's language."
    static let noOnDeviceMessage = "On-device dictation isn't installed for this language."
    static let unavailableMessage = "Dictation isn't available right now."
    static let noMicrophoneMessage = "No microphone was found."
    static let microphoneChangedMessage = "The microphone changed. Start dictation again."

    private var audio: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var configurationObserver: NSObjectProtocol?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var onEvent: (@MainActor (DictationEvent) -> Void)?
    /// Callbacks of an earlier run carry an older number and are dropped.
    private var run = 0

    public init() {}

    public func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) {
        stop()
        run += 1
        let id = run
        self.onEvent = onEvent
        SFSpeechRecognizer.requestAuthorization { @Sendable [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, id == self.run else { return }
                guard status == .authorized else { self.finish(.denied); return }
                AVCaptureDevice.requestAccess(for: .audio) { @Sendable [weak self] granted in
                    Task { @MainActor [weak self] in
                        guard let self, id == self.run else { return }
                        if granted { self.listen(run: id) } else { self.finish(.denied) }
                    }
                }
            }
        }
    }

    public func stop() {
        run += 1
        onEvent = nil
        tearDown()
    }

    private func listen(run id: Int) {
        guard let recognizer = SFSpeechRecognizer() else { finish(.failed(Self.noLanguageMessage)); return }
        guard recognizer.supportsOnDeviceRecognition else { finish(.failed(Self.noOnDeviceMessage)); return }
        guard recognizer.isAvailable else { finish(.failed(Self.unavailableMessage)); return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true

        let audio = AVAudioEngine()
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { finish(.failed(Self.noMicrophoneMessage)); return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in request.append(buffer) }
        audio.prepare()
        do { try audio.start() } catch {
            input.removeTap(onBus: 0)
            finish(.failed(error.localizedDescription))
            return
        }
        self.audio = audio
        self.request = request
        self.recognizer = recognizer
        // Unplugging or switching the microphone stops the audio engine without a word from the recogniser.
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio,
                                                                       queue: nil) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, id == self.run else { return }
                self.finish(.failed(Self.microphoneChangedMessage))
            }
        }
        task = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let message = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, id == self.run else { return }
                if let text {
                    if isFinal { self.finish(.final(text)) } else { self.onEvent?(.partial(text)) }
                } else if let message {
                    self.finish(.failed(message))
                }
            }
        }
        onEvent?(.started)
    }

    /// Ends the run from the engine's side and reports why.
    private func finish(_ event: DictationEvent) {
        let report = onEvent
        run += 1
        onEvent = nil
        tearDown()
        report?(event)
    }

    private func tearDown() {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        recognizer = nil
        if let audio {
            audio.stop()
            audio.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        audio = nil
        request = nil
        task = nil
    }
}
