import AppKit
import AVFoundation
import Foundation
import Observation
import Speech
import Translation

struct LanguageChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let language: Locale.Language
}

struct VoiceOption: Identifiable, Hashable {
    let id: String
    let title: String
}

struct DubLine: Identifiable {
    let id = UUID()
    var heard: String
    var spoken: String
    var voiceIdentifier: String?
}

enum PackStatus: Equatable {
    case checking
    case installed
    case needsDownload
    case unsupported
}

enum DubPhase: Equatable {
    case idle
    case preparing(String)
    case listening
}

@MainActor
@Observable
final class DubbingController {
    var sourceChoices: [LanguageChoice] = []
    var targetChoices: [LanguageChoice] = []
    var sourceID: String {
        didSet { UserDefaults.standard.set(sourceID, forKey: Keys.source) }
    }
    var targetID: String {
        didSet { UserDefaults.standard.set(targetID, forKey: Keys.target) }
    }
    var voiceOptions: [VoiceOption] = []
    var voiceID: String {
        didSet {
            UserDefaults.standard.set(voiceID, forKey: Keys.voice)
            speaker.useVoice(identifier: voiceID)
            updateVoiceDetail()
        }
    }
    var originalLevel: Double {
        didSet {
            UserDefaults.standard.set(originalLevel, forKey: Keys.original)
            speaker.setOriginalVolume(Float(originalLevel))
        }
    }
    var speechRate: Double {
        didSet {
            UserDefaults.standard.set(speechRate, forKey: Keys.speechRate)
            applySpeechTuning()
        }
    }
    var speechPitch: Double {
        didSet {
            UserDefaults.standard.set(speechPitch, forKey: Keys.speechPitch)
            applySpeechTuning()
        }
    }
    var speechVolume: Double {
        didSet {
            UserDefaults.standard.set(speechVolume, forKey: Keys.speechVolume)
            applySpeechTuning()
        }
    }
    var sentencePause: Double {
        didSet {
            UserDefaults.standard.set(sentencePause, forKey: Keys.sentencePause)
            applySpeechTuning()
        }
    }

    var phase: DubPhase = .idle
    var packStatus: PackStatus = .checking
    var speechDetail = "Checking on-device speech recognition…"
    var voiceDetail = ""
    var speechReady = false
    var voiceReady = false
    var voiceSoundsSynthetic = false
    var errorMessage: String?
    var permissionHint = false
    var inputLevel: Float = 0
    var liveHeard = ""
    var lines: [DubLine] = []

    var translationConfiguration: TranslationSession.Configuration?
    private var awaitingPack = false
    private var packContinuation: CheckedContinuation<Void, Error>?

    private let availability = LanguageAvailability(preferredStrategy: .highFidelity)
    private let capture = SystemAudioCapture()
    private let transcriber = LiveTranscriber()
    private let speaker = DubSpeaker()
    private let translator = OnDeviceTranslator()
    private var translationChain: Task<Void, Never>?
    private var dubWindowTask: Task<Void, Never>?
    private var latestHypothesis = ""
    private var dubbedThrough = ""
    private var segmentClosed = false
    private var lastTranscriptActivityAt = Date.distantPast
    private var pendingWindowStartedAt: Date?
    private var generation = 0
    private var allLanguages: [LanguageChoice] = []

    private static let pauseBeforeDubbingSeconds = 2.0
    private static let maxDubWindowSeconds = 8.0

    var isRunning: Bool {
        if case .listening = phase { return true }
        return false
    }

    var isPreparing: Bool {
        if case .preparing = phase { return true }
        return false
    }

    var canStart: Bool {
        sourceLanguage != nil && targetLanguage != nil && speechReady && packStatus != .unsupported && packStatus != .checking && !isPreparing && !isRunning
    }

    var sourceLanguage: Locale.Language? {
        allLanguages.first { $0.id == sourceID }?.language
    }

    var targetLanguage: Locale.Language? {
        allLanguages.first { $0.id == targetID }?.language
    }

    init() {
        let defaults = UserDefaults.standard
        sourceID = defaults.string(forKey: Keys.source) ?? "en"
        targetID = defaults.string(forKey: Keys.target) ?? ""
        voiceID = defaults.string(forKey: Keys.voice) ?? ""
        speechRate = defaults.object(forKey: Keys.speechRate) == nil ? Double(AVSpeechUtteranceDefaultSpeechRate) : defaults.double(forKey: Keys.speechRate)
        speechPitch = defaults.object(forKey: Keys.speechPitch) == nil ? 1.0 : defaults.double(forKey: Keys.speechPitch)
        speechVolume = defaults.object(forKey: Keys.speechVolume) == nil ? 1.0 : defaults.double(forKey: Keys.speechVolume)
        sentencePause = defaults.object(forKey: Keys.sentencePause) == nil ? 0.0 : defaults.double(forKey: Keys.sentencePause)
        if defaults.object(forKey: Keys.original) == nil {
            originalLevel = 0.2
        } else {
            originalLevel = min(max(defaults.double(forKey: Keys.original), 0), 1)
        }
    }

    func loadLanguages() async {
        let supported = await availability.supportedLanguages
        let speechLocales = await speechLocalesAvailable()
        let speechCodes = Set(speechLocales.compactMap { $0.language.languageCode?.identifier })

        allLanguages = collapse(supported)
        sourceChoices = allLanguages.filter { choice in
            guard let code = choice.language.languageCode?.identifier else { return false }
            return speechCodes.contains(code)
        }
        if sourceChoices.isEmpty {
            sourceChoices = allLanguages
        }

        if !sourceChoices.contains(where: { $0.id == sourceID }) {
            let savedCode = Locale.Language(identifier: sourceID).languageCode?.identifier
            sourceID = sourceChoices.first { $0.language.languageCode?.identifier == savedCode }?.id
                ?? sourceChoices.first { $0.id == "en" }?.id
                ?? sourceChoices.first?.id
                ?? ""
        }
        syncTargetChoices()
        await refreshAvailability()
    }

    private func collapse(_ languages: [Locale.Language]) -> [LanguageChoice] {
        var scriptsByCode: [String: Set<String>] = [:]
        for language in languages {
            let code = language.languageCode?.identifier ?? language.minimalIdentifier
            scriptsByCode[code, default: []].insert(language.script?.identifier ?? "")
        }

        var groups: [String: [Locale.Language]] = [:]
        for language in languages {
            groups[groupKey(language), default: []].append(language)
        }
        return groups.map { key, variants in
            let language = preferredVariant(variants)
            let code = language.languageCode?.identifier ?? key
            let distinguishScript = (scriptsByCode[code]?.count ?? 0) > 1
            return LanguageChoice(
                id: key,
                name: displayName(for: language, key: key, distinguishScript: distinguishScript),
                language: language
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Regional variants such as English (US) and English (Australia) share one Translate pack.
    /// Scripts other than Latin stay separate, so Simplified and Traditional Chinese both remain.
    private func groupKey(_ language: Locale.Language) -> String {
        let code = language.languageCode?.identifier ?? language.minimalIdentifier
        if let script = language.script?.identifier, script != "Latn" {
            return "\(code)-\(script)"
        }
        return code
    }

    private func preferredVariant(_ variants: [Locale.Language]) -> Locale.Language {
        let regions = Locale.preferredLanguages.compactMap { Locale(identifier: $0).region?.identifier }
        if let match = variants.first(where: { language in
            guard let region = language.region?.identifier else { return false }
            return regions.contains(region)
        }) {
            return match
        }
        return variants.min { lhs, rhs in
            let leftRank = lhs.region == nil ? 0 : 1
            let rightRank = rhs.region == nil ? 0 : 1
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.minimalIdentifier.count < rhs.minimalIdentifier.count
        } ?? variants[0]
    }

    private func displayName(for language: Locale.Language, key: String, distinguishScript: Bool) -> String {
        let code = language.languageCode?.identifier ?? key
        if distinguishScript, let name = Locale.current.localizedString(forIdentifier: key) {
            return name.localizedCapitalized
        }
        return (Locale.current.localizedString(forLanguageCode: code) ?? key).localizedCapitalized
    }

    func languagesChanged() {
        syncTargetChoices()
        Task { await refreshAvailability() }
    }

    func start() async {
        guard let sourceLanguage, let targetLanguage else { return }
        errorMessage = nil
        permissionHint = false
        generation += 1
        let generation = self.generation
        phase = .preparing("Checking Apple Translate…")

        do {
            try await ensureLanguagePack(source: sourceLanguage, target: targetLanguage)
            guard generation == self.generation else { return }

            phase = .preparing("Preparing speech recognition…")
            try await transcriber.start(language: sourceLanguage) { [weak self] text, isFinal in
                Task { @MainActor in
                    self?.receiveTranscript(text, isFinal: isFinal)
                }
            }
            guard generation == self.generation else {
                await transcriber.stop()
                return
            }

            phase = .preparing("Opening the speakers…")
            refreshVoices()
            speaker.useVoice(identifier: voiceID)
            speaker.setOriginalVolume(Float(originalLevel))
            applySpeechTuning()
            try speaker.prepare()
            translator.prepare(source: sourceLanguage, target: targetLanguage)
            phase = .preparing("Listening to system audio…")
            let transcriber = self.transcriber
            let speaker = self.speaker
            try capture.start { buffer in
                transcriber.append(buffer)
                guard speaker.currentOriginalVolume() > 0.001, let copy = speaker.copyForPlayback(buffer) else { return }
                DispatchQueue.main.async {
                    speaker.playOriginal(copy)
                }
            } onLevel: { [weak self] level in
                Task { @MainActor in
                    self?.inputLevel = level
                }
            }
            guard generation == self.generation else {
                capture.stop()
                await transcriber.stop()
                return
            }
            phase = .listening
            startDubWindow()
        } catch is CancellationError {
            if generation == self.generation {
                phase = .idle
            }
        } catch {
            stopDubWindow(clearPending: true)
            capture.stop()
            await transcriber.stop()
            speaker.stop()
            if generation == self.generation {
                phase = .idle
                inputLevel = 0
                errorMessage = error.localizedDescription
                permissionHint = error is CaptureError
            }
        }
    }

    func stop() {
        generation += 1
        if let packContinuation {
            self.packContinuation = nil
            awaitingPack = false
            packContinuation.resume(throwing: CancellationError())
        }
        translationChain?.cancel()
        translationChain = nil
        stopDubWindow(clearPending: true)
        capture.stop()
        speaker.stop()
        let transcriber = self.transcriber
        Task { await transcriber.stop() }
        phase = .idle
        inputLevel = 0
        liveHeard = ""
    }

    func openPrivacySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ]
        for candidate in candidates {
            guard let url = URL(string: candidate), NSWorkspace.shared.open(url) else { continue }
            return
        }
    }

    func handleTranslationSession(_ session: TranslationSession) async {
        guard awaitingPack else { return }
        do {
            try await session.prepareTranslation()
            resumePack(.success(()))
        } catch {
            resumePack(.failure(error))
        }
    }

    private func receiveTranscript(_ text: String, isFinal: Bool) {
        guard isRunning else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if segmentClosed {
            dubbedThrough = ""
            pendingWindowStartedAt = nil
            segmentClosed = false
        }
        lastTranscriptActivityAt = Date()
        liveHeard = trimmed
        latestHypothesis = trimmed
        let fresh = DubText.freshSpeech(hypothesis: trimmed, alreadySpoken: dubbedThrough)
        if pendingWindowStartedAt == nil, !fresh.isEmpty {
            pendingWindowStartedAt = Date()
        }
        if isFinal {
            segmentClosed = true
            flushDubWindowIfReady(speakerPaused: true)
        }
    }

    private func startDubWindow() {
        stopDubWindow(clearPending: true)
        dubWindowTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self?.flushDubWindowIfReady(speakerPaused: false)
            }
        }
    }

    private func stopDubWindow(clearPending: Bool) {
        dubWindowTask?.cancel()
        dubWindowTask = nil
        if clearPending {
            latestHypothesis = ""
            dubbedThrough = ""
            segmentClosed = false
            lastTranscriptActivityAt = .distantPast
            pendingWindowStartedAt = nil
        }
    }

    private func flushDubWindowIfReady(speakerPaused forcedPause: Bool) {
        let fresh = DubText.freshSpeech(hypothesis: latestHypothesis, alreadySpoken: dubbedThrough)
        guard !fresh.isEmpty, pendingWindowStartedAt != nil || forcedPause else { return }
        let now = Date()
        let voiceGap = forcedPause || now.timeIntervalSince(lastTranscriptActivityAt) >= Self.pauseBeforeDubbingSeconds
        let started = pendingWindowStartedAt ?? now
        let hitMaxWindow = now.timeIntervalSince(started) >= Self.maxDubWindowSeconds
        guard voiceGap || hitMaxWindow else { return }
        let split = DubText.speakable(fresh, speakerPaused: voiceGap)
        let text = split.speak.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { return }
        if split.holdBack.isEmpty {
            dubbedThrough = latestHypothesis
            pendingWindowStartedAt = nil
        } else if latestHypothesis.hasSuffix(split.holdBack) {
            dubbedThrough = String(latestHypothesis.dropLast(split.holdBack.count))
            pendingWindowStartedAt = Date()
        } else {
            dubbedThrough = latestHypothesis
            pendingWindowStartedAt = nil
        }
        guard lines.last?.heard != text else { return }
        let voiceIdentifier = voiceID.isEmpty ? nil : voiceID
        let line = DubLine(heard: text, spoken: "", voiceIdentifier: voiceIdentifier)
        lines.append(line)
        if lines.count > 40 {
            lines.removeFirst(lines.count - 40)
        }
        let lineID = line.id
        enqueueTranslation(lineID: lineID, text: text, voiceIdentifier: voiceIdentifier)
    }

    private func enqueueTranslation(lineID: UUID, text: String, voiceIdentifier: String?) {
        let previous = translationChain
        translationChain = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            do {
                let translated = try await self.translator.translate(text)
                guard !Task.isCancelled else { return }
                if let index = self.lines.firstIndex(where: { $0.id == lineID }) {
                    self.lines[index].spoken = translated
                }
                self.speaker.speak(translated, voiceIdentifier: voiceIdentifier)
            } catch is CancellationError {
                return
            } catch TranslationError.nothingToTranslate {
                return
            } catch {
                if let index = self.lines.firstIndex(where: { $0.id == lineID }) {
                    self.lines[index].spoken = "Couldn't translate"
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func ensureLanguagePack(source: Locale.Language, target: Locale.Language) async throws {
        let status = await availability.status(from: source, to: target)
        switch status {
        case .installed:
            packStatus = .installed
            return
        case .unsupported:
            packStatus = .unsupported
            throw DubError.unsupportedPair
        case .supported:
            packStatus = .needsDownload
            phase = .preparing("Downloading the Apple Translate language pack…")
            try await withCheckedThrowingContinuation { continuation in
                packContinuation = continuation
                awaitingPack = true
                var configuration = translationConfiguration ?? TranslationSession.Configuration(
                    source: source,
                    target: target,
                    preferredStrategy: .highFidelity
                )
                configuration.source = source
                configuration.target = target
                configuration.preferredStrategy = .highFidelity
                configuration.invalidate()
                translationConfiguration = configuration
            }
            let refreshed = await availability.status(from: source, to: target)
            guard refreshed == .installed else {
                throw DubError.packNotInstalled
            }
            packStatus = .installed
        @unknown default:
            throw DubError.unsupportedPair
        }
    }

    private func resumePack(_ result: Result<Void, Error>) {
        awaitingPack = false
        guard let packContinuation else { return }
        self.packContinuation = nil
        switch result {
        case .success:
            packContinuation.resume()
        case .failure(let error):
            packContinuation.resume(throwing: error)
        }
    }

    private func refreshAvailability() async {
        guard let sourceLanguage, let targetLanguage else {
            packStatus = .unsupported
            speechReady = false
            return
        }

        let generation = self.generation
        let status = await availability.status(from: sourceLanguage, to: targetLanguage)
        guard generation == self.generation else { return }
        switch status {
        case .installed:
            packStatus = .installed
        case .supported:
            packStatus = .needsDownload
        case .unsupported:
            packStatus = .unsupported
        @unknown default:
            packStatus = .unsupported
        }

        let requested = Locale(identifier: sourceLanguage.maximalIdentifier)
        var speechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requested)
        if speechLocale == nil {
            speechLocale = await DictationTranscriber.supportedLocale(equivalentTo: requested)
        }
        if let speechLocale {
            let speechInstalled = await SpeechTranscriber.installedLocales
            let dictationInstalled = await DictationTranscriber.installedLocales
            let ready = (speechInstalled + dictationInstalled).contains { $0.identifier == speechLocale.identifier }
            speechReady = true
            let name = Locale.current.localizedString(forIdentifier: speechLocale.identifier)
                ?? sourceChoices.first { $0.id == sourceID }?.name
                ?? "this language"
            speechDetail = ready
                ? "On-device speech model for \(name) is installed."
                : "The speech model for \(name) downloads the first time you dub."
        } else {
            speechReady = false
            speechDetail = "On-device speech recognition doesn't include this language."
        }

        voiceReady = DubSpeaker.bestVoice(for: targetLanguage) != nil
        refreshVoices()
    }

    func previewVoice() {
        guard let targetLanguage, !voiceID.isEmpty else { return }
        speaker.useVoice(identifier: voiceID)
        applySpeechTuning()
        do {
            try speaker.prepare()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        speaker.speak(Self.samplePhrase(for: targetLanguage))
    }

    func openVoiceSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent",
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent",
        ]
        for candidate in candidates {
            guard let url = URL(string: candidate), NSWorkspace.shared.open(url) else { continue }
            return
        }
    }

    func refreshInstalledVoices() {
        DubSpeaker.refreshInstalledVoiceCache()
        refreshVoices()
        speaker.useVoice(identifier: voiceID)
        applySpeechTuning()
    }

    private func applySpeechTuning() {
        speaker.setSpeechTuning(rate: speechRate, pitch: speechPitch, volume: speechVolume, sentencePause: sentencePause)
    }

    private func refreshVoices() {
        guard let targetLanguage else {
            voiceOptions = []
            voiceReady = false
            voiceSoundsSynthetic = false
            voiceDetail = "Choose a language to see its voices."
            return
        }
        let voices = DubSpeaker.matchingVoices(for: targetLanguage)
        voiceOptions = DubSpeaker.optionTitles(for: voices).map { VoiceOption(id: $0.id, title: $0.title) }
        if !voiceOptions.contains(where: { $0.id == voiceID }) {
            voiceID = voices.first?.identifier ?? ""
        }
        updateVoiceDetail()
    }

    private func updateVoiceDetail() {
        guard let targetLanguage else {
            voiceReady = false
            voiceSoundsSynthetic = false
            voiceDetail = "Choose a language to see its voices."
            return
        }
        let voices = DubSpeaker.matchingVoices(for: targetLanguage)
        guard let selected = voices.first(where: { $0.identifier == voiceID }) else {
            voiceReady = false
            voiceSoundsSynthetic = true
            voiceDetail = "No spoken voice is installed for this language. Download one in System Settings → Accessibility → Spoken Content → System Voices."
            return
        }
        voiceReady = true
        let rank = DubSpeaker.qualityRank(selected)
        voiceSoundsSynthetic = rank <= 1
        let quality = DubSpeaker.qualityLabel(selected)
        let voiceName = DubSpeaker.displayName(selected)
        switch rank {
        case 6, 5:
            voiceDetail = "\(voiceName) is a \(quality) voice, so the dub sounds more natural."
        case 4, 3:
            voiceDetail = "\(voiceName) is a natural voice. Download a Premium voice if you want it even closer to a person."
        case 2:
            voiceDetail = "\(voiceName) is an expressive voice. A Natural or Premium voice sounds less stylized."
        default:
            voiceDetail = "\(voiceName) is a standard voice and can sound synthetic. Choose a Natural or Premium voice, or download one with Download voices."
        }
    }

    private static func samplePhrase(for language: Locale.Language) -> String {
        switch language.languageCode?.identifier {
        case "ja": return "吹き替えの声はこのように聞こえます。"
        case "ko": return "더빙 목소리는 이렇게 들립니다."
        case "es": return "Así sonará la voz del doblaje."
        case "fr": return "Voici comment sonnera la voix doublée."
        case "de": return "So wird die Synchronstimme klingen."
        case "zh": return "配音听起来会是这样。"
        case "pt": return "É assim que a voz da dublagem vai soar."
        case "it": return "La voce del doppiaggio suonerà così."
        default: return "This is how the dubbed voice will sound."
        }
    }

    private func syncTargetChoices() {
        targetChoices = allLanguages.filter { $0.id != sourceID }
        if !targetChoices.contains(where: { $0.id == targetID }) {
            targetID = preferredTargetID() ?? targetChoices.first?.id ?? ""
        }
    }

    private func preferredTargetID() -> String? {
        let preferred = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        let ordered = preferred + ["es", "ko", "ja", "fr", "de", "zh"]
        for code in ordered {
            if let match = targetChoices.first(where: { $0.language.languageCode?.identifier == code }) {
                return match.id
            }
        }
        return targetChoices.first?.id
    }

    private func speechLocalesAvailable() async -> [Locale] {
        var locales = await SpeechTranscriber.supportedLocales
        locales.append(contentsOf: await DictationTranscriber.supportedLocales)
        return locales
    }
}

private enum Keys {
    static let source = "sourceLanguage"
    static let target = "targetLanguage"
    static let voice = "voiceIdentifier"
    static let original = "originalLevel"
    static let speechRate = "speechRate"
    static let speechPitch = "speechPitch"
    static let speechVolume = "speechVolume"
    static let sentencePause = "sentencePause"
}

enum DubError: LocalizedError {
    case unsupportedPair
    case packNotInstalled

    var errorDescription: String? {
        switch self {
        case .unsupportedPair:
            return "Apple Translate can't translate between these two languages. Pick a different pair."
        case .packNotInstalled:
            return "The Apple Translate language pack isn't installed yet."
        }
    }
}

@MainActor
final class OnDeviceTranslator {
    private var session: TranslationSession?
    private var sourceID = ""
    private var targetID = ""
    private var sourceName = ""
    private var targetName = ""

    func prepare(source: Locale.Language, target: Locale.Language) {
        sourceName = AppleIntelligenceDub.languageName(source)
        targetName = AppleIntelligenceDub.languageName(target)
        AppleIntelligenceDub.warm()
        let nextSource = source.minimalIdentifier
        let nextTarget = target.minimalIdentifier
        guard session == nil || sourceID != nextSource || targetID != nextTarget else { return }
        session = TranslationSession(installedSource: source, target: target, preferredStrategy: .highFidelity)
        sourceID = nextSource
        targetID = nextTarget
    }

    func translate(_ text: String) async throws -> String {
        guard let session else {
            throw DubError.packNotInstalled
        }
        let response = try await session.translate(text)
        let draft = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { throw TranslationError.nothingToTranslate }
        return await AppleIntelligenceDub.polish(
            source: text,
            draft: draft,
            sourceLanguage: sourceName,
            targetLanguage: targetName
        )
    }
}
