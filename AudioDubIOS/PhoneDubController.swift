@preconcurrency import AVFoundation
import Foundation
import Observation
import ReplayKit
import Speech
import Translation
import UIKit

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
final class PhoneDubController {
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
    var hearingDevice = false
    var showVoiceDownloadHelp = false
    var translationConfiguration: TranslationSession.Configuration?

    private var awaitingPack = false
    private var packContinuation: CheckedContinuation<Void, Error>?
    private let availability = LanguageAvailability(preferredStrategy: .highFidelity)
    private let transcriber = LiveTranscriber()
    private let speaker = DubSpeaker()
    private let translator = OnDeviceTranslator()
    private let broadcast = PhoneBroadcastListener()
    private let meter = LevelMeter()
    private var translationChain: Task<Void, Never>?
    private var dubWindowTask: Task<Void, Never>?
    private var latestHypothesis = ""
    private var dubbedThrough = ""
    private var segmentClosed = false
    private var lastTranscriptActivityAt = Date.distantPast
    private var pendingWindowStartedAt: Date?
    private var keepAliveTask: Task<Void, Never>?
    private var broadcastPicker: UIView?
    private var generation = 0
    private var suppressGeneration = 0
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
        broadcast.onBuffer = { [weak self] buffer in
            Task { @MainActor in
                self?.ingest(buffer, fromBroadcast: true)
            }
        }
        broadcast.onConnected = { [weak self] in
            Task { @MainActor in self?.broadcastConnected() }
        }
        broadcast.onDisconnected = { [weak self] in
            Task { @MainActor in self?.broadcastDisconnected() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            let type = AVAudioSession.InterruptionType(rawValue: raw)
            Task { @MainActor in self?.audioInterrupted(ended: type == .ended) }
        }
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.audioInterrupted(ended: true) }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keepAudioAlive("background") }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.keepAudioAlive("foreground") }
        }
    }

    private func audioInterrupted(ended: Bool) {
        let running = isRunning
        PhoneLog.write("audio interruption ended=\(ended) running=\(running)")
        guard isRunning else { return }
        if ended {
            keepAudioAlive("interruption ended")
        } else {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard self.isRunning else { return }
                self.keepAudioAlive("interruption began")
            }
        }
    }

    private func keepAudioAlive(_ reason: String) {
        guard isRunning else { return }
        PhoneLog.write("keep awake: \(reason)")
        speaker.keepAwake()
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
        if sourceChoices.isEmpty { sourceChoices = allLanguages }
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
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers, .duckOthers])
            try session.setActive(true)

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
            applySpeechTuning()
            try speaker.prepare()
            translator.prepare(source: sourceLanguage, target: targetLanguage)
            broadcast.start()
            startKeepAlive()
            guard generation == self.generation else {
                stopDubWindow(clearPending: true)
                stopKeepAlive()
                broadcast.stop()
                speaker.stop()
                await transcriber.stop()
                return
            }
            phase = .listening
            PhoneLog.write("start: listening \(sourceLanguage.minimalIdentifier) -> \(targetLanguage.minimalIdentifier)")
            startDubWindow()
            openBroadcastPicker()
        } catch is CancellationError {
            if generation == self.generation { phase = .idle }
        } catch {
            PhoneLog.write("start failed: \(error)")
            stopDubWindow(clearPending: true)
            stopKeepAlive()
            broadcast.stop()
            speaker.stopPhoneMicrophone()
            speaker.stop()
            await transcriber.stop()
            if generation == self.generation {
                phase = .idle
                inputLevel = 0
                errorMessage = error.localizedDescription
                permissionHint = error is PhoneError
            }
        }
    }

    func stop() {
        PhoneLog.write("stop")
        generation += 1
        suppressGeneration += 1
        if let packContinuation {
            self.packContinuation = nil
            awaitingPack = false
            packContinuation.resume(throwing: CancellationError())
        }
        translationChain?.cancel()
        translationChain = nil
        stopDubWindow(clearPending: true)
        stopKeepAlive()
        broadcast.stop()
        speaker.stopPhoneMicrophone()
        speaker.stop()
        let transcriber = self.transcriber
        Task { await transcriber.stop() }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .idle
        inputLevel = 0
        liveHeard = ""
        hearingDevice = false
    }

    func previewVoice() {
        guard let targetLanguage, !voiceID.isEmpty else { return }
        speaker.useVoice(identifier: voiceID)
        applySpeechTuning()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        do {
            try speaker.prepare()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let phrase = Self.samplePhrase(for: targetLanguage)
        speaker.speak(phrase)
        if isRunning {
            suppressInput(for: Double(phrase.count) / 12 + 0.6)
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func openVoiceSettings() {
        showVoiceDownloadHelp = true
    }

    func openSystemVoiceSettings() {
        let candidates = [
            "App-prefs:",
            "App-Prefs:",
        ]
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            UIApplication.shared.open(url)
            return
        }
    }

    func keepPlayingInBackground() {
        keepAudioAlive("scene")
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

    func handleTranslationSession(_ session: TranslationSession) async {
        guard awaitingPack else { return }
        do {
            try await session.prepareTranslation()
            resumePack(.success(()))
        } catch {
            resumePack(.failure(error))
        }
    }

    private func ingest(_ buffer: AVAudioPCMBuffer, fromBroadcast: Bool) {
        if speaker.isInputSuppressed() { return }
        transcriber.append(buffer)
        guard let level = meter.sample(buffer) else { return }
        Task { @MainActor in
            self.inputLevel = level
        }
    }

    private func broadcastConnected() {
        hearingDevice = true
        speaker.stopPhoneMicrophone()
    }

    private func broadcastDisconnected() {
        hearingDevice = false
        inputLevel = 0
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        speaker.keepAwake()
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.speaker.keepAwake()
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        broadcastPicker?.removeFromSuperview()
        broadcastPicker = nil
    }

    private func openBroadcastPicker() {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = "com.woojincho.AudioDub.broadcast"
        picker.showsMicrophoneButton = false
        broadcastPicker?.removeFromSuperview()
        broadcastPicker = picker
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        guard let window else { return }
        picker.frame.origin = CGPoint(x: -80, y: -80)
        window.addSubview(picker)
        DispatchQueue.main.async {
            Self.firstButton(in: picker)?.sendActions(for: .touchUpInside)
        }
    }

    private static func firstButton(in view: UIView) -> UIButton? {
        for subview in view.subviews {
            if let button = subview as? UIButton { return button }
            if let nested = firstButton(in: subview) { return nested }
        }
        return nil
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
            PhoneLog.write("heard: \(trimmed)")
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
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
        PhoneLog.write("window: \(text)")
        enqueueTranslation(lineID: line.id, text: text, voiceIdentifier: voiceIdentifier)
    }

    private func enqueueTranslation(lineID: UUID, text: String, voiceIdentifier: String?) {
        let previous = translationChain
        translationChain = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            do {
                let translated = try await self.translator.translate(text)
                PhoneLog.write("spoke: \(translated)")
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
                PhoneLog.write("translate failed: \(error)")
                if let index = self.lines.firstIndex(where: { $0.id == lineID }) {
                    self.lines[index].spoken = "Couldn't translate"
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func suppressInput(for seconds: Double) {
        suppressGeneration += 1
        let token = suppressGeneration
        speaker.setInputSuppressed(true)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard token == self.suppressGeneration, self.isRunning else { return }
            self.speaker.setInputSuppressed(false)
        }
    }

    private func ensureLanguagePack(source: Locale.Language, target: Locale.Language) async throws {
        let status = await availability.status(from: source, to: target)
        switch status {
        case .installed:
            packStatus = .installed
        case .unsupported:
            packStatus = .unsupported
            throw PhoneError.unsupportedPair
        case .supported:
            packStatus = .needsDownload
            phase = .preparing("Downloading the Apple Translate language pack…")
            try await withCheckedThrowingContinuation { continuation in
                packContinuation = continuation
                awaitingPack = true
                var configuration = translationConfiguration ?? TranslationSession.Configuration(source: source, target: target, preferredStrategy: .highFidelity)
                configuration.source = source
                configuration.target = target
                configuration.preferredStrategy = .highFidelity
                configuration.invalidate()
                translationConfiguration = configuration
            }
            let refreshed = await availability.status(from: source, to: target)
            guard refreshed == .installed else { throw PhoneError.packNotInstalled }
            packStatus = .installed
        @unknown default:
            throw PhoneError.unsupportedPair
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
        case .installed: packStatus = .installed
        case .supported: packStatus = .needsDownload
        case .unsupported: packStatus = .unsupported
        @unknown default: packStatus = .unsupported
        }

        let requested = Locale(identifier: sourceLanguage.maximalIdentifier)
        var speechLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requested)
        if speechLocale == nil {
            speechLocale = await DictationTranscriber.supportedLocale(equivalentTo: requested)
        }
        if let speechLocale {
            speechReady = true
            let name = Locale.current.localizedString(forIdentifier: speechLocale.identifier)
                ?? sourceChoices.first { $0.id == sourceID }?.name
                ?? "this language"
            let installed = await SpeechTranscriber.installedLocales + DictationTranscriber.installedLocales
            let ready = installed.contains { $0.identifier == speechLocale.identifier }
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
            voiceDetail = "No natural voice is installed for this language. Tap Download voices, then search Settings for Voices and download a Premium or Enhanced voice."
            return
        }
        voiceReady = true
        let rank = DubSpeaker.qualityRank(selected)
        voiceSoundsSynthetic = rank <= 1
        let voiceName = DubSpeaker.displayName(selected)
        if rank >= 5 {
            voiceDetail = "\(voiceName) is a \(DubSpeaker.qualityLabel(selected)) voice."
        } else if rank >= 3 {
            voiceDetail = "\(voiceName) is a natural voice."
        } else if rank == 2 {
            voiceDetail = "\(voiceName) is an expressive voice."
        } else {
            voiceDetail = "\(voiceName) can sound synthetic. Choose a Natural voice if one is listed."
        }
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
            return LanguageChoice(id: key, name: displayName(for: language, key: key, distinguishScript: distinguishScript), language: language)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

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
            let left = lhs.region == nil ? 0 : 1
            let right = rhs.region == nil ? 0 : 1
            if left != right { return left < right }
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

    private func syncTargetChoices() {
        targetChoices = allLanguages.filter { $0.id != sourceID }
        if !targetChoices.contains(where: { $0.id == targetID }) {
            targetID = preferredTargetID() ?? targetChoices.first?.id ?? ""
        }
    }

    private func preferredTargetID() -> String? {
        let preferred = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        for code in preferred + ["es", "ko", "ja", "fr", "de", "zh"] {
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

    private static func samplePhrase(for language: Locale.Language) -> String {
        switch language.languageCode?.identifier {
        case "ja": return "吹き替えの声はこのように聞こえます。"
        case "ko": return "더빙 목소리는 이렇게 들립니다."
        case "es": return "Así sonará la voz del doblaje."
        case "fr": return "Voici comment sonnera la voix doublée."
        case "de": return "So wird die Synchronstimme klingen."
        case "zh": return "配音听起来会是这样。"
        default: return "This is how the dubbed voice will sound."
        }
    }
}

private final class LevelMeter: @unchecked Sendable {
    private var last = Date.distantPast

    func sample(_ buffer: AVAudioPCMBuffer) -> Float? {
        let now = Date()
        guard now.timeIntervalSince(last) > 0.08 else { return nil }
        last = now
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count {
            let sample = channel[index]
            sum += sample * sample
        }
        return min(1, sqrt(sum / Float(count)) * 4)
    }
}

private enum Keys {
    static let source = "ios.sourceLanguage"
    static let target = "ios.targetLanguage"
    static let voice = "ios.voiceIdentifier"
    static let speechRate = "ios.speechRate"
    static let speechPitch = "ios.speechPitch"
    static let speechVolume = "ios.speechVolume"
    static let sentencePause = "ios.sentencePause"
}

enum PhoneError: LocalizedError {
    case microphoneDenied
    case unsupportedPair
    case packNotInstalled

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Audio Dub needs the microphone to hear speech. Allow it in Settings."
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
        guard let session else { throw PhoneError.packNotInstalled }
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
