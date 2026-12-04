import AVFoundation
import Observation

@MainActor
@Observable
final class PaneReadAloud: NSObject, AVSpeechSynthesizerDelegate, PaneAudioParticipant {
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var verification: Task<Void, Never>?
    @ObservationIgnored private var finalUtterance: ObjectIdentifier?
    private var current: UUID?
    var isReading: Bool { current != nil }
    private(set) var issue: String?

    override init() {
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = false
    }

    func read(_ excerpt: String, verifying target: (@MainActor () async throws -> Void)? = nil) {
        guard !excerpt.isEmpty else { return }
        stop()
        issue = nil
        PaneAudioFocus.shared.claim(self)
        let request = UUID()
        current = request
        let chunks = TerminalOutput.speechChunks(excerpt)
        guard let target else {
            enqueue(chunks, request: request)
            return
        }
        verification = Task { [weak self] in
            do {
                try await target()
                try Task.checkCancellation()
                self?.enqueue(chunks, request: request)
                while self?.current == request {
                    try await Task.sleep(for: .seconds(2))
                    try await target()
                }
            } catch {
                guard let self, self.current == request, !Task.isCancelled else { return }
                self.stop()
                self.issue = "Reading stopped because the foreground terminal could not be verified."
            }
        }
    }

    private func enqueue(_ chunks: [String], request: UUID) {
        guard current == request else { return }
        let utterances = chunks.filter { !$0.allSatisfy(\.isWhitespace) }.map { AVSpeechUtterance(string: $0) }
        finalUtterance = utterances.last.map(ObjectIdentifier.init)
        for utterance in utterances { synthesizer.speak(utterance) }
    }

    func stop() {
        current = nil
        finalUtterance = nil
        verification?.cancel()
        verification = nil
        synthesizer.stopSpeaking(at: .immediate)
        PaneAudioFocus.shared.release(self)
    }

    func stopForAudioHandoff() { stop() }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        completed(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        completed(ObjectIdentifier(utterance))
    }

    private nonisolated func completed(_ utterance: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, self.finalUtterance == utterance else { return }
            self.current = nil
            self.finalUtterance = nil
            self.verification?.cancel()
            self.verification = nil
            PaneAudioFocus.shared.release(self)
        }
    }
}
