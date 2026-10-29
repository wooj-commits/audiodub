import AVFoundation
import Foundation
import Speech

/// On-device live transcription. Prefers the SpeechTranscriber model and falls back to dictation
/// for languages that model doesn't cover.
final class LiveTranscriber {
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analysisTask: Task<Void, Error>?
    private var converter: AVAudioConverter?
    private var speechFormat: AVAudioFormat?
    private var reservedLocale: Locale?
    private var createdReservation = false
    private var ready = false

    func start(language: Locale.Language, onUpdate: @escaping (_ text: String, _ isFinal: Bool) -> Void) async throws {
        await stop()
        setHandler(onUpdate)

        let requested = Locale(identifier: language.maximalIdentifier)
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) {
            let module = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: [.audioTimeRange]
            )
            try await prepare(module: module, locale: locale)
            try await listen(module) { result in
                (String(result.text.characters), result.isFinal)
            }
            return
        }

        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: requested) {
            let module = DictationTranscriber(
                locale: locale,
                contentHints: [],
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: [.audioTimeRange]
            )
            try await prepare(module: module, locale: locale)
            try await listen(module) { result in
                (String(result.text.characters), result.isFinal)
            }
            return
        }

        throw TranscriberError.unavailable(language)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard ready, let speechFormat, let continuation else { return }

        if converter == nil, !sameFormat(buffer.format, speechFormat) {
            converter = AVAudioConverter(from: buffer.format, to: speechFormat)
        }

        let output: AVAudioPCMBuffer?
        if sameFormat(buffer.format, speechFormat) {
            output = copy(buffer)
        } else if let converter {
            output = convert(buffer, with: converter, to: speechFormat)
        } else {
            output = nil
        }

        guard let output, output.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: output))
    }

    func stop() async {
        let stopped = detachSession()
        stopped.continuation?.finish()
        resultsTask?.cancel()
        analysisTask?.cancel()
        if let analyzer = stopped.analyzer {
            await analyzer.cancelAndFinishNow()
        }
        resultsTask = nil
        analysisTask = nil
        if stopped.shouldRelease, let locale = stopped.locale {
            await AssetInventory.release(reservedLocale: locale)
        }
    }

    private func setHandler(_ onUpdate: @escaping (String, Bool) -> Void) {
        lock.lock()
        self.onUpdate = onUpdate
        lock.unlock()
    }

    private func detachSession() -> StoppedSession {
        lock.lock()
        defer { lock.unlock() }
        let stopped = StoppedSession(
            continuation: continuation,
            analyzer: analyzer,
            locale: reservedLocale,
            shouldRelease: createdReservation
        )
        ready = false
        continuation = nil
        analyzer = nil
        converter = nil
        speechFormat = nil
        reservedLocale = nil
        createdReservation = false
        onUpdate = nil
        return stopped
    }

    private func attachSession(analyzer: SpeechAnalyzer, continuation: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat) {
        lock.lock()
        self.analyzer = analyzer
        self.continuation = continuation
        speechFormat = format
        ready = true
        lock.unlock()
    }

    private var onUpdate: ((String, Bool) -> Void)?

    private func prepare(module: any SpeechModule, locale: Locale) async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        createdReservation = try await AssetInventory.reserve(locale: locale)
        reservedLocale = locale
    }

    private func listen<Module: SpeechModule>(
        _ module: Module,
        transcript: @escaping (Module.Result) -> (String, Bool)
    ) async throws {
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            ?? AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        guard let format else {
            throw TranscriberError.formatUnavailable
        }

        #if os(iOS)
        let retention = SpeechAnalyzer.Options.ModelRetention.processLifetime
        #else
        let retention = SpeechAnalyzer.Options.ModelRetention.whileInUse
        #endif
        let analyzer = SpeechAnalyzer(
            modules: [module],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: retention)
        )
        try await analyzer.prepareToAnalyze(in: format)

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        attachSession(analyzer: analyzer, continuation: continuation, format: format)

        resultsTask = Task { [weak self] in
            do {
                for try await result in module.results {
                    let (text, isFinal) = transcript(result)
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    self?.emit(trimmed, isFinal)
                }
            } catch {
                return
            }
        }

        analysisTask = Task {
            try await analyzer.start(inputSequence: stream)
        }
    }

    private func emit(_ text: String, _ isFinal: Bool) {
        lock.lock()
        let handler = onUpdate
        lock.unlock()
        handler?(text, isFinal)
    }

    private func sameFormat(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    private func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let source = buffer.floatChannelData,
              let destination = copy.floatChannelData
        else { return nil }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        for channel in 0..<Int(buffer.format.channelCount) {
            destination[channel].update(from: source[channel], count: frames)
        }
        return copy
    }

    private func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(capacity, 32)) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

private struct StoppedSession {
    var continuation: AsyncStream<AnalyzerInput>.Continuation?
    var analyzer: SpeechAnalyzer?
    var locale: Locale?
    var shouldRelease: Bool
}

/// Decides which new words are safe to translate so a live transcript is not spoken twice
/// or cut in the middle of a word.
enum DubText {
    static func freshSpeech(hypothesis: String, alreadySpoken: String) -> String {
        let hypothesis = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = alreadySpoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if hypothesis.isEmpty || hypothesis == spoken { return "" }
        if spoken.isEmpty { return hypothesis }
        if hypothesis.hasPrefix(spoken) {
            return String(hypothesis.dropFirst(spoken.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let spokenWords = words(in: spoken)
        let nextWords = words(in: hypothesis)
        guard !spokenWords.isEmpty, !nextWords.isEmpty else { return hypothesis }
        let shared = commonPrefixCount(spokenWords, nextWords)
        let overlap = Double(shared) / Double(spokenWords.count)
        if overlap >= 0.34 {
            guard nextWords.count > spokenWords.count + 2 else { return "" }
            return nextWords.dropFirst(shared).joined(separator: " ")
        }
        return hypothesis
    }

    /// At a pause, speak the whole new phrase. During ongoing speech, keep a partial word or
    /// an unfinished sentence for the next window.
    static func speakable(_ text: String, speakerPaused: Bool) -> (speak: String, holdBack: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("", "") }
        if speakerPaused { return (text, "") }
        if let end = lastSentenceEnd(in: text) {
            let speak = String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(text[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if speak.count >= 2 { return (speak, rest) }
        }
        guard text.contains(where: { $0 == " " || $0 == "\n" }),
              let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards)
        else {
            return (text, "")
        }
        let speak = String(text[..<space.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let hold = String(text[space.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard speak.count >= 2, !hold.isEmpty else { return (text, "") }
        return (speak, hold)
    }

    private static func words(in text: String) -> [String] {
        text.split { $0.isWhitespace }.map { String($0).lowercased() }
    }

    private static func commonPrefixCount(_ left: [String], _ right: [String]) -> Int {
        var count = 0
        while count < left.count, count < right.count, left[count] == right[count] {
            count += 1
        }
        return count
    }

    private static func lastSentenceEnd(in text: String) -> String.Index? {
        let endings = Set(".!?。！？…".map { $0 })
        var last: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let after = text.index(after: index)
            if endings.contains(character) {
                let previous = index > text.startIndex ? text[text.index(before: index)] : nil
                let next = after < text.endIndex ? text[after] : nil
                let isDecimal = (previous?.isNumber ?? false) && (next?.isNumber ?? false)
                if !isDecimal {
                    last = after
                }
            }
            index = after
        }
        return last
    }
}

enum TranscriberError: LocalizedError {
    case unavailable(Locale.Language)
    case formatUnavailable

    var errorDescription: String? {
        switch self {
        case .unavailable(let language):
            let name = Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
            return "On-device speech recognition doesn't include \(name). Choose another language to hear."
        case .formatUnavailable:
            return "Speech recognition didn't provide an audio format."
        }
    }
}
