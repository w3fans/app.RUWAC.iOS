import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class PaneDictation: PaneAudioParticipant {
    enum Phase: Equatable {
        case idle, authorizing, recording, finishing
    }

    private(set) var phase = Phase.idle
    private(set) var transcript: String
    private(set) var issue: String?

    @ObservationIgnored private let attempt = PaneDictationAttempt()
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var phrases = PaneSpeechPhrases()
    @ObservationIgnored private var recognition: SFSpeechRecognitionTask?
    @ObservationIgnored private var longForm: (any PaneSpeechSession)?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var audioSessionActive = false

    init(transcript: String = "") {
        self.transcript = transcript
    }

    func start() async {
        guard phase == .idle, transcript.isEmpty else { return }
        issue = nil
        #if DEBUG && targetEnvironment(simulator)
        // UI tests exercise transcript review without requesting a real microphone.
        let environment = ProcessInfo.processInfo.environment
        if environment["RUWAC_UI_TEST_CATALOG"] != nil,
           let scripted = environment["RUWAC_UI_TEST_DICTATION_TRANSCRIPT"] {
            transcript = scripted
            return
        }
        #endif
        PaneAudioFocus.shared.claim(self)
        let id = attempt.begin()
        phase = .authorizing
        let speechAllowed: Bool = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        guard attempt.canContinue(id, onCancel: suspend) else { return }
        guard speechAllowed else {
            finish(issue: "Allow speech recognition in Settings to dictate a draft.")
            return
        }
        let microphoneAllowed = await AVAudioApplication.requestRecordPermission()
        guard attempt.canContinue(id, onCancel: suspend) else { return }
        guard microphoneAllowed else {
            finish(issue: "Allow microphone access in Settings to dictate a draft.")
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement)
            try audio.setActive(true)
            audioSessionActive = true

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                finish(issue: "An audio input is unavailable.")
                return
            }

            transcript = ""
            if #available(iOS 26.0, *),
               let transcriber = await LongFormPaneSpeech.supportedTranscriber(for: .current) {
                guard attempt.canContinue(id, onCancel: suspend) else { return }
                let session = try await LongFormPaneSpeech.start(transcriber, input: input, format: format) { [weak self] value in
                    guard let self, self.attempt.owns(id) else { return }
                    self.transcript = value
                } finish: { [weak self] success in
                    guard let self, self.attempt.owns(id) else { return }
                    self.finish(issue: success ? (self.transcript.isEmpty ? "No speech was detected." : nil)
                                               : "Dictation ended early. Review any captured speech.")
                }
                guard attempt.canContinue(id, onCancel: suspend) else {
                    input.removeTap(onBus: 0)
                    session.cancel()
                    return
                }
                longForm = session
            } else {
                guard attempt.canContinue(id, onCancel: suspend) else { return }
                guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable,
                      recognizer.supportsOnDeviceRecognition else {
                    finish(issue: "On-device dictation is unavailable for this language or device.")
                    return
                }
                self.recognizer = recognizer
                startPhrase(on: input, format: format, using: recognizer, attemptID: id)
            }
            self.engine = engine
            engine.prepare()
            try engine.start()
            phase = .recording
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                guard let self, self.attempt.owns(id) else { return }
                self.stop()
            }
            deadline = timeout
        } catch {
            guard attempt.canContinue(id, onCancel: suspend) else { return }
            finish(issue: "Couldn’t start on-device dictation.")
        }
    }

    func stop() {
        guard phase == .recording, let id = attempt.current else { return }
        phase = .finishing
        stopAudio()
        request?.endAudio()
        longForm?.finishInput()
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.attempt.owns(id) else { return }
            self.finish(issue: self.transcript.isEmpty ? "No speech was detected." : nil)
        }
    }

    func handleInterruption(_ notification: Notification) {
        guard phase == .recording || phase == .finishing,
              let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              type == AVAudioSession.InterruptionType.began.rawValue else { return }
        finish(issue: transcript.isEmpty ? "Dictation was interrupted."
                                          : "Dictation was interrupted. Review the captured transcript.")
    }

    func stopForAudioHandoff() { suspend() }

    func suspend() {
        if phase != .idle { finish() }
    }

    func cancel() {
        finish()
        transcript = ""
        issue = nil
    }

    func discardTranscript() {
        guard phase == .idle else { return }
        transcript = ""
        issue = nil
    }

    private func stopAudio() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        if audioSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioSessionActive = false
        }
    }

    private func finish(issue: String? = nil) {
        attempt.invalidate()
        deadline?.cancel()
        deadline = nil
        stopAudio()
        recognition?.cancel()
        recognition = nil
        longForm?.cancel()
        longForm = nil
        request = nil
        recognizer = nil
        phrases = PaneSpeechPhrases()
        self.issue = issue
        phase = .idle
        PaneAudioFocus.shared.release(self)
    }

    private func startPhrase(on input: AVAudioInputNode, format: AVAudioFormat,
                             using recognizer: SFSpeechRecognizer, attemptID: UUID) {
        let id = phrases.begin()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        input.installTap(onBus: 0, bufferSize: 1_024, format: format, block: AudioSink(request).tap)
        recognition = recognizer.recognitionTask(with: request,
                                                resultHandler: resultHandler(attemptID: attemptID, phraseID: id))
    }

    private nonisolated func resultHandler(attemptID: UUID, phraseID: UUID)
        -> @Sendable (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.attempt.owns(attemptID), self.phrases.owns(phraseID) else { return }
                let updated = self.phrases.update(text, final: final, for: phraseID)
                if let updated { self.transcript = updated }
                guard final || failed else { return }
                if final, !failed, updated != nil, self.phase == .recording,
                   let engine = self.engine, let recognizer = self.recognizer, recognizer.isAvailable {
                    let input = engine.inputNode
                    input.removeTap(onBus: 0)
                    self.request?.endAudio()
                    self.startPhrase(on: input, format: input.outputFormat(forBus: 0), using: recognizer,
                                     attemptID: attemptID)
                } else {
                    self.finish(issue: self.transcript.isEmpty ? "Speech could not be recognized." : nil)
                }
            }
        }
    }
}

/// Appends input buffers on the audio callback thread. Removal of the tap precedes ending the request.
private final class AudioSink: @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest

    init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }

    var tap: AVAudioNodeTapBlock {
        { buffer, _ in self.request.append(buffer) }
    }
}
