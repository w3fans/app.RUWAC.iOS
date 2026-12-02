@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

@MainActor
protocol PaneSpeechSession: AnyObject {
    func finishInput()
    func cancel()
}

@available(iOS 26.0, *)
@MainActor
final class LongFormPaneSpeech: PaneSpeechSession {
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var reading: Task<Void, Never>?
    private var finalizing: Task<Void, Never>?
    private let onFinish: @MainActor @Sendable (Bool) -> Void

    private init(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation,
                 onFinish: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.analyzer = analyzer
        self.continuation = continuation
        self.onFinish = onFinish
    }

    static func supportedTranscriber(for locale: Locale) async -> SpeechTranscriber? {
        guard SpeechTranscriber.isAvailable,
              let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        return SpeechTranscriber(locale: supported, preset: .progressiveTranscription)
    }

    static func start(_ transcriber: SpeechTranscriber, input: AVAudioInputNode, format: AVAudioFormat,
                      update: @escaping @MainActor @Sendable (String) -> Void,
                      finish: @escaping @MainActor @Sendable (Bool) -> Void) async throws -> LongFormPaneSpeech {
        if let assets = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await assets.downloadAndInstall()
        }
        try Task.checkCancellation()
        guard let compatible = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber],
                                                                             considering: format) else {
            throw SpeechInputError.incompatibleAudio
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let session = LongFormPaneSpeech(analyzer: analyzer, continuation: continuation, onFinish: finish)
        let sink = try SpeechAudioSink(source: format, target: compatible, output: continuation) {
            Task { @MainActor in finish(false) }
        }
        do {
            try await analyzer.prepareToAnalyze(in: compatible)
            try await analyzer.start(inputSequence: stream)
            try Task.checkCancellation()
        } catch {
            session.cancel()
            throw error
        }
        session.reading = Task {
            var finalized = AttributedString()
            var lastEnd = CMTime.zero
            do {
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    if result.isFinal {
                        guard result.range.end > lastEnd else { continue }
                        finalized += result.text
                        lastEnd = result.range.end
                        update(String(finalized.characters))
                    } else if result.range.end > lastEnd {
                        update(String((finalized + result.text).characters))
                    }
                }
                finish(true)
            } catch {
                if !Task.isCancelled { finish(false) }
            }
        }
        input.installTap(onBus: 0, bufferSize: 1_024, format: format, block: sink.tap)
        return session
    }

    func finishInput() {
        continuation.finish()
        finalizing = Task { [analyzer, onFinish] in
            do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
            catch { if !Task.isCancelled { onFinish(false) } }
        }
    }

    func cancel() {
        continuation.finish()
        reading?.cancel()
        finalizing?.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }

    private enum SpeechInputError: Error { case incompatibleAudio }

    /// The audio engine serializes calls on its tap. Each yielded buffer owns its samples.
    private final class SpeechAudioSink: @unchecked Sendable {
        private let converter: AVAudioConverter?
        private let target: AVAudioFormat
        private let output: AsyncStream<AnalyzerInput>.Continuation
        private let onFailure: @Sendable () -> Void
        private var stopped = false

        init(source: AVAudioFormat, target: AVAudioFormat, output: AsyncStream<AnalyzerInput>.Continuation,
             onFailure: @escaping @Sendable () -> Void) throws {
            self.target = target
            self.output = output
            self.onFailure = onFailure
            converter = source == target ? nil : AVAudioConverter(from: source, to: target)
            if source != target, converter == nil { throw SpeechInputError.incompatibleAudio }
        }

        var tap: AVAudioNodeTapBlock {
            { buffer, _ in self.append(buffer) }
        }

        private func append(_ buffer: AVAudioPCMBuffer) {
            guard !stopped else { return }
            let ratio = target.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
            guard let prepared = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                fail()
                return
            }
            if let converter {
                let packet = ConversionInput(buffer)
                var error: NSError?
                let state = converter.convert(to: prepared, error: &error) { _, status in
                    packet.consume(status)
                }
                guard error == nil, state != .error else { fail(); return }
            } else {
                prepared.frameLength = buffer.frameLength
                let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let destination = UnsafeMutableAudioBufferListPointer(prepared.mutableAudioBufferList)
                for (from, to) in zip(source, destination) {
                    if let origin = from.mData, let target = to.mData {
                        memcpy(target, origin, Int(from.mDataByteSize))
                    }
                }
            }
            guard prepared.frameLength > 0 else { return }
            switch output.yield(AnalyzerInput(buffer: prepared)) {
            case .dropped: fail()
            case .terminated: stopped = true
            default: break
            }
        }

        private func fail() {
            stopped = true
            output.finish()
            onFailure()
        }
    }

    private final class ConversionInput: @unchecked Sendable {
        private var remaining: AVAudioPCMBuffer?

        init(_ buffer: AVAudioPCMBuffer) { remaining = buffer }

        func consume(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer = remaining else {
                status.pointee = .noDataNow
                return nil
            }
            remaining = nil
            status.pointee = .haveData
            return buffer
        }
    }
}
