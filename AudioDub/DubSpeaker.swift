import AVFoundation
import Foundation
import os

/// Speaks translated lines through this app's own audio output.
///
/// System speech playback comes from another process. The capture tap mutes every process except
/// this one, so `speak()` would be silent. Synthesizing into buffers and playing them here keeps
/// the dubbed voice on the speakers.
final class DubSpeaker: NSObject, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.woojincho.AudioDub", category: "speaker")
    private let synthesizer = AVSpeechSynthesizer()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let originalPlayer = AVAudioPlayerNode()
    private var voice: AVSpeechSynthesisVoice?
    private var connectedFormat: AVAudioFormat?
    private var originalFormat: AVAudioFormat?
    private var originalConverter: AVAudioConverter?
    private var originalConverterSource: AVAudioFormat?
    private var originalVolume: Float = 0.2
    private var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate
    private var speechPitch: Float = 1
    private var speechVolume: Float = 1
    private var sentencePause: TimeInterval = 0
    private var originalQueuedSeconds = 0.0
    private let volumeLock = NSLock()
    private struct SpeechRequest {
        var text: String
        var voiceIdentifier: String?
    }
    private var queued: [SpeechRequest] = []
    private var writing = false
    private var enabled = false
    private var speechConverter: AVAudioConverter?
    private var speechConverterSource: AVAudioFormat?
    private var writeWatchdog: Task<Void, Never>?
    private var writeGeneration = 0
    private var deliveredThisLine = 0
    #if os(iOS)
    private let inputGate = OSAllocatedUnfairLock(initialState: false)
    private var phoneTapInstalled = false
    private let keepAlivePlayer = AVAudioPlayerNode()
    private var keepAliveBuffer: AVAudioPCMBuffer?
    private var keepAliveScheduled = false
    #endif

    func useVoice(identifier: String) {
        voice = AVSpeechSynthesisVoice(identifier: identifier)
    }

    func setOriginalVolume(_ volume: Float) {
        let clamped = min(max(volume, 0), 1)
        volumeLock.lock()
        originalVolume = clamped
        volumeLock.unlock()
        let apply = {
            if self.originalPlayer.engine != nil {
                self.originalPlayer.volume = clamped
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func currentOriginalVolume() -> Float {
        volumeLock.lock()
        defer { volumeLock.unlock() }
        return originalVolume
    }

    func setSpeechTuning(rate: Double, pitch: Double, volume: Double, sentencePause: Double) {
        speechRate = Float(min(max(rate, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
        speechPitch = Float(min(max(pitch, 0.5), 2.0))
        speechVolume = Float(min(max(volume, 0), 1))
        self.sentencePause = min(max(sentencePause, 0), 2)
    }

    func copyForPlayback(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        copy(buffer)
    }

    /// Plays a quiet copy of the captured video audio behind the dubbed voice.
    func playOriginal(_ buffer: AVAudioPCMBuffer) {
        dispatchPrecondition(condition: .onQueue(.main))
        let volume = currentOriginalVolume()
        guard enabled, volume > 0.001 else { return }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        guard seconds.isFinite, seconds > 0 else { return }
        if originalQueuedSeconds > 0.4 {
            return
        }
        guard let playback = convertToOriginal(buffer) else { return }
        let playbackSeconds = Double(playback.frameLength) / playback.format.sampleRate
        guard playbackSeconds.isFinite, playbackSeconds > 0 else { return }
        originalQueuedSeconds += playbackSeconds
        if !engine.isRunning {
            try? engine.start()
        }
        resumeNodes()
        originalPlayer.volume = volume
        originalPlayer.scheduleBuffer(playback) { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.originalQueuedSeconds = max(0, self.originalQueuedSeconds - playbackSeconds)
            }
        }
    }

    /// Starts the playback engine before system-audio capture so this process can be left unmuted.
    func prepare() throws {
        dispatchPrecondition(condition: .onQueue(.main))
        enabled = true
        // One fixed format for the life of the engine. Changing it later stops playback, and on
        // the Mac the system-audio tap then mutes the new player, so the dub goes silent.
        if connectedFormat == nil, let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1) {
            connect(format)
        }
        #if os(iOS)
        ensureKeepAliveLoop()
        #else
        installOriginalOutput()
        #endif
        engine.mainMixerNode.outputVolume = 1
        player.volume = 1
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                enabled = false
                throw SpeakerError.engineFailed(error.localizedDescription)
            }
        }
        if !player.isPlaying {
            player.play()
        }
        #if os(iOS)
        if !keepAlivePlayer.isPlaying {
            keepAlivePlayer.play()
        }
        #endif
    }

    func speak(_ text: String, voiceIdentifier: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let deliver = {
            guard self.enabled else { return }
            self.queued.append(SpeechRequest(text: trimmed, voiceIdentifier: voiceIdentifier))
            if self.queued.count > 4 {
                self.queued.removeFirst(self.queued.count - 3)
            }
            self.pump()
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    func stop() {
        let deliver = {
            self.enabled = false
            self.queued.removeAll()
            self.writing = false
            self.writeGeneration += 1
            self.writeWatchdog?.cancel()
            self.writeWatchdog = nil
            self.synthesizer.stopSpeaking(at: .immediate)
            self.player.stop()
            self.originalPlayer.stop()
            self.originalQueuedSeconds = 0
            #if os(iOS)
            self.keepAlivePlayer.stop()
            self.keepAliveScheduled = false
            self.engine.stop()
            #endif
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    #if os(iOS)
    /// Installs the microphone tap. Call this before `prepare()` so the engine starts with the tap in place.
    func startPhoneMicrophone(_ onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        if engine.isRunning {
            engine.stop()
        }
        if let settings = voice?.audioFileSettings, let speechFormat = AVAudioFormat(settings: settings) {
            connect(speechFormat)
        } else if connectedFormat == nil, let speechFormat = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1) {
            connect(speechFormat)
        }
        let input = engine.inputNode
        if phoneTapInstalled {
            input.removeTap(onBus: 0)
            phoneTapInstalled = false
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeakerError.engineFailed("The microphone didn't start.")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, !self.inputIsSuppressed, let copy = self.copy(buffer) else { return }
            onBuffer(copy)
        }
        phoneTapInstalled = true
    }

    func stopPhoneMicrophone() {
        let stopTap = {
            guard self.phoneTapInstalled else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.phoneTapInstalled = false
        }
        if Thread.isMainThread {
            stopTap()
        } else {
            DispatchQueue.main.async(execute: stopTap)
        }
    }

    /// Keeps the audio session playing so iOS does not suspend Audio Dub after you leave for YouTube.
    func keepAwake() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled else { return }
        let session = AVAudioSession.sharedInstance()
        if !engine.isRunning {
            try? session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers, .duckOthers])
        }
        try? session.setActive(true)
        if !engine.isRunning {
            keepAliveScheduled = false
            do {
                try engine.start()
                PhoneLog.write("engine restarted")
            } catch {
                PhoneLog.write("engine restart failed: \(error.localizedDescription)")
                return
            }
        }
        ensureKeepAliveLoop()
        if !player.isPlaying { player.play() }
    }

    private func ensureKeepAliveLoop() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1) else { return }
        if keepAlivePlayer.engine == nil {
            let restart = engine.isRunning
            if restart {
                engine.stop()
                keepAliveScheduled = false
            }
            engine.attach(keepAlivePlayer)
            engine.connect(keepAlivePlayer, to: engine.mainMixerNode, format: format)
            if restart {
                try? engine.start()
            }
        }
        if keepAliveBuffer == nil, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050) {
            buffer.frameLength = 22_050
            if let samples = buffer.floatChannelData?[0] {
                for index in 0..<22_050 {
                    samples[index] = (index & 1 == 0) ? 0.001 : -0.001
                }
            }
            keepAliveBuffer = buffer
        }
        guard let keepAliveBuffer else { return }
        if !keepAliveScheduled {
            keepAlivePlayer.scheduleBuffer(keepAliveBuffer, at: nil, options: .loops)
            keepAliveScheduled = true
        }
        keepAlivePlayer.volume = 1
        if !keepAlivePlayer.isPlaying {
            keepAlivePlayer.play()
        }
    }

    func setInputSuppressed(_ suppressed: Bool) {
        inputGate.withLock { $0 = suppressed }
    }

    func isInputSuppressed() -> Bool {
        inputIsSuppressed
    }

    private var inputIsSuppressed: Bool {
        inputGate.withLock { $0 }
    }
    #endif

    private static var installedVoiceCache: [AVSpeechSynthesisVoice]?

    /// Drops the cached voice list so a download from System Settings shows up on the next refresh.
    static func refreshInstalledVoiceCache() {
        installedVoiceCache = nil
    }

    /// Voices `speechVoices()` already returns, plus downloaded Premium and Enhanced voices that
    /// the system list leaves out until they are asked for by identifier.
    static func installedVoices() -> [AVSpeechSynthesisVoice] {
        if let installedVoiceCache { return installedVoiceCache }
        var byIdentifier: [String: AVSpeechSynthesisVoice] = [:]
        for voice in AVSpeechSynthesisVoice.speechVoices() where isListedQuality(voice) {
            byIdentifier[voice.identifier] = voice
        }
        for identifier in VoiceCatalog.identifiers {
            guard byIdentifier[identifier] == nil else { continue }
            guard let voice = AVSpeechSynthesisVoice(identifier: identifier) else { continue }
            guard isListedQuality(voice) else { continue }
            byIdentifier[voice.identifier] = voice
        }
        let voices = Array(byIdentifier.values)
        installedVoiceCache = voices
        return voices
    }

    static func matchingVoices(for language: Locale.Language) -> [AVSpeechSynthesisVoice] {
        let code = language.languageCode?.identifier ?? language.minimalIdentifier
        let matched = installedVoices().filter { matches(languageCode: code, voice: $0) }
        var bestByTier: [String: AVSpeechSynthesisVoice] = [:]
        for voice in matched {
            let key = "\(displayName(voice))|\(voice.language.lowercased())|\(qualityLabel(voice))"
            if let existing = bestByTier[key], qualityRank(existing) >= qualityRank(voice) { continue }
            bestByTier[key] = voice
        }
        return bestByTier.values.sorted { lhs, rhs in
            let left = qualityRank(lhs)
            let right = qualityRank(rhs)
            if left != right { return left > right }
            let leftRegion = regionMatch(lhs)
            let rightRegion = regionMatch(rhs)
            if leftRegion != rightRegion { return leftRegion > rightRegion }
            return displayName(lhs).localizedCaseInsensitiveCompare(displayName(rhs)) == .orderedAscending
        }
    }

    static func optionTitles(for voices: [AVSpeechSynthesisVoice]) -> [(id: String, title: String)] {
        let base = voices.map { choiceTitle(for: $0, disambiguateRegion: false) }
        let duplicateBase = Set(Dictionary(grouping: base, by: { $0 }).filter { $0.value.count > 1 }.keys)
        return zip(voices, base).map { voice, title in
            let shown = duplicateBase.contains(title) ? choiceTitle(for: voice, disambiguateRegion: true) : title
            return (voice.identifier, shown)
        }
    }

    static func displayName(_ voice: AVSpeechSynthesisVoice) -> String {
        let raw = voice.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw.range(of: #"^Voice \d+$"#, options: .regularExpression) != nil {
            return nameFromIdentifier(voice.identifier)
        }
        return raw
    }

    static func choiceTitle(for voice: AVSpeechSynthesisVoice, disambiguateRegion: Bool) -> String {
        let quality = qualityLabel(voice)
        if disambiguateRegion {
            let region = voice.language.replacingOccurrences(of: "_", with: "-")
            return "\(displayName(voice)) · \(quality) · \(region)"
        }
        return "\(displayName(voice)) · \(quality)"
    }

    private static func matches(languageCode code: String, voice: AVSpeechSynthesisVoice) -> Bool {
        let voiceCode = voice.language.replacingOccurrences(of: "_", with: "-")
        if voiceCode.caseInsensitiveCompare(code) == .orderedSame { return true }
        return voiceCode.lowercased().hasPrefix(code.lowercased() + "-")
    }

    private static func nameFromIdentifier(_ identifier: String) -> String {
        let token = identifier.split(separator: ".").last.map(String.init) ?? identifier
        let pieces = token.split(separator: "_").map(String.init)
        let raw: String
        if pieces.count >= 2, pieces[0].lowercased().contains("gryphon") || identifier.contains("ttsbundle") {
            raw = pieces[1]
        } else {
            raw = token
        }
        guard let first = raw.first else { return raw }
        return first.uppercased() + raw.dropFirst()
    }

    static func bestVoice(for language: Locale.Language) -> AVSpeechSynthesisVoice? {
        matchingVoices(for: language).first
    }

    static func qualityLabel(_ voice: AVSpeechSynthesisVoice) -> String {
        switch qualityRank(voice) {
        case 6: return "Premium"
        case 5: return "Enhanced"
        case 4, 3: return "Natural"
        case 2: return "Expressive"
        default: return "Standard"
        }
    }

    /// System voices often share one quality value. The identifier is what separates Premium,
    /// Enhanced, and Natural from novelty voices.
    static func qualityRank(_ voice: AVSpeechSynthesisVoice) -> Int {
        let identifier = voice.identifier.lowercased()
        if isNovelty(voice) { return 0 }
        if identifier.contains("premium") || voice.quality == .premium { return 6 }
        if identifier.contains("siri") || identifier.contains("ttsbundle") { return 6 }
        if identifier.contains("enhanced") || voice.quality == .enhanced { return 5 }
        if identifier.contains("super-compact") { return 3 }
        if identifier.contains("compact") || identifier.contains("natural") { return 4 }
        return 1
    }

    static func isNaturalSounding(_ voice: AVSpeechSynthesisVoice) -> Bool {
        qualityRank(voice) >= 3
    }

    private static func isListedQuality(_ voice: AVSpeechSynthesisVoice) -> Bool {
        isNaturalSounding(voice)
    }

    private static func isNovelty(_ voice: AVSpeechSynthesisVoice) -> Bool {
        let identifier = voice.identifier.lowercased()
        if voice.voiceTraits.contains(.isNoveltyVoice) { return true }
        if identifier.contains("eloquence") { return true }
        if identifier.contains("speech.synthesis.voice") { return true }
        return false
    }

    static func regionMatch(_ voice: AVSpeechSynthesisVoice) -> Int {
        let voiceLanguage = voice.language.replacingOccurrences(of: "_", with: "-").lowercased()
        for (index, preferred) in Locale.preferredLanguages.enumerated() {
            let language = preferred.replacingOccurrences(of: "_", with: "-").lowercased()
            if voiceLanguage == language {
                return 100 - index
            }
        }
        return 0
    }

    private func pump() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard enabled, !writing, !queued.isEmpty else { return }
        let request = queued.removeFirst()
        writing = true
        writeGeneration += 1
        let generation = writeGeneration
        deliveredThisLine = 0
        let utterance = AVSpeechUtterance(string: request.text)
        let requestedVoice = request.voiceIdentifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
        utterance.voice = requestedVoice ?? voice
        utterance.rate = speechRate
        utterance.pitchMultiplier = speechPitch
        utterance.volume = speechVolume >= 0.05 ? speechVolume : 1
        utterance.postUtteranceDelay = sentencePause
        utterance.prefersAssistiveTechnologySettings = false
        logger.info("Speaking \(request.text.count, privacy: .public) characters")
        #if os(iOS)
        PhoneLog.write("synthesizing \(request.text.count) characters")
        keepAwake()
        #endif
        armWriteWatchdog(generation: generation)
        let canRetry = request.voiceIdentifier != nil
        synthesizer.write(utterance) { [weak self] buffer in
            guard let self else { return }
            let copy = (buffer as? AVAudioPCMBuffer).flatMap { pcm -> AVAudioPCMBuffer? in
                guard pcm.frameLength > 0 else { return nil }
                return self.copy(pcm)
            }
            let ended = (buffer as? AVAudioPCMBuffer)?.frameLength == 0 || !(buffer is AVAudioPCMBuffer)
            DispatchQueue.main.async {
                guard generation == self.writeGeneration, self.enabled else { return }
                if let copy {
                    self.deliveredThisLine += Int(copy.frameLength)
                    self.play(copy)
                }
                if ended {
                    self.finishWriting(canRetry: canRetry && self.deliveredThisLine == 0, text: request.text, generation: generation)
                }
            }
        }
    }

    /// If a voice produces no audio, speak the same line with the system voice once so the dub is not dropped.
    private func finishWriting(canRetry: Bool, text: String, generation: Int) {
        guard generation == writeGeneration else { return }
        writeWatchdog?.cancel()
        writeWatchdog = nil
        writing = false
        guard enabled else { return }
        if canRetry {
            logger.error("Selected voice produced no audio. Retrying with the fallback voice.")
            #if os(iOS)
            PhoneLog.write("voice produced no audio, retrying")
            #endif
            queued.insert(SpeechRequest(text: text, voiceIdentifier: nil), at: 0)
        }
        pump()
    }

    private func armWriteWatchdog(generation: Int) {
        writeWatchdog?.cancel()
        writeWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, generation == self.writeGeneration, self.writing, self.enabled else { return }
            self.logger.error("Speech synthesis stalled. Continuing with the next line.")
            self.writeGeneration += 1
            self.synthesizer.stopSpeaking(at: .immediate)
            self.writing = false
            self.pump()
        }
    }

    private func play(_ buffer: AVAudioPCMBuffer) {
        guard let output = bufferForPlayer(buffer) else { return }
        #if os(iOS)
        if !engine.isRunning {
            keepAliveScheduled = false
            try? AVAudioSession.sharedInstance().setActive(true)
            try? engine.start()
            ensureKeepAliveLoop()
        }
        #else
        if !engine.isRunning {
            try? engine.start()
        }
        #endif
        engine.mainMixerNode.outputVolume = 1
        player.volume = 1
        resumeNodes()
        player.scheduleBuffer(output, completionHandler: nil)
    }

    /// Converts speech onto the player's existing format so playback does not stop the engine.
    private func bufferForPlayer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if connectedFormat == nil {
            connect(buffer.format)
        }
        guard let connectedFormat else { return buffer }
        if sameFormat(buffer.format, connectedFormat) { return buffer }
        if speechConverter == nil || speechConverterSource.map({ !sameFormat($0, buffer.format) }) ?? true {
            speechConverter = AVAudioConverter(from: buffer.format, to: connectedFormat)
            speechConverterSource = buffer.format
        }
        guard let converter = speechConverter else { return nil }
        let ratio = connectedFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: connectedFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status == .haveData || status == .inputRanDry, output.frameLength > 0 else {
            self.speechConverter = nil
            logger.error("Couldn't convert speech for playback")
            #if os(iOS)
            PhoneLog.write("speech convert failed")
            #endif
            return nil
        }
        return output
    }

    /// Connects the background-audio player once, with a format AVAudioEngine always accepts.
    /// Connecting it later with the tap's own format raises an exception and quits the app.
    private func installOriginalOutput() {
        guard originalPlayer.engine == nil,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { return }
        let restart = engine.isRunning
        if restart {
            engine.stop()
        }
        engine.attach(originalPlayer)
        engine.connect(originalPlayer, to: engine.mainMixerNode, format: format)
        originalFormat = format
        originalPlayer.volume = currentOriginalVolume()
        if restart {
            try? engine.start()
            resumeNodes()
        }
    }

    private func convertToOriginal(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let originalFormat, buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }
        if sameFormat(buffer.format, originalFormat) {
            return copy(buffer, format: originalFormat)
        }
        if originalConverter == nil || originalConverterSource.map({ !sameFormat($0, buffer.format) }) ?? true {
            originalConverter = AVAudioConverter(from: buffer.format, to: originalFormat)
            originalConverterSource = buffer.format
        }
        guard let originalConverter else { return nil }
        let ratio = originalFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: originalFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = originalConverter.convert(to: output, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, status == .haveData || status == .inputRanDry, output.frameLength > 0 else {
            self.originalConverter = nil
            return nil
        }
        return output
    }

    private func resumeNodes() {
        if !player.isPlaying {
            player.play()
        }
        if originalFormat != nil, !originalPlayer.isPlaying {
            originalPlayer.play()
        }
    }

    private func connect(_ format: AVAudioFormat) {
        if player.engine == nil {
            engine.attach(player)
        } else if let connectedFormat, sameFormat(connectedFormat, format) {
            return
        } else {
            engine.disconnectNodeOutput(player)
        }
        engine.connect(player, to: engine.mainMixerNode, format: format)
        connectedFormat = format
    }

    private func copy(_ buffer: AVAudioPCMBuffer, format: AVAudioFormat? = nil) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format ?? buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if let source = buffer.floatChannelData, let destination = copy.floatChannelData {
            let count = buffer.format.isInterleaved ? frames * max(channels, 1) : frames
            let channelCount = buffer.format.isInterleaved ? 1 : channels
            for channel in 0..<channelCount {
                destination[channel].update(from: source[channel], count: count)
            }
            return copy
        }
        if let source = buffer.int16ChannelData, let destination = copy.int16ChannelData {
            let count = buffer.format.isInterleaved ? frames * max(channels, 1) : frames
            let channelCount = buffer.format.isInterleaved ? 1 : channels
            for channel in 0..<channelCount {
                destination[channel].update(from: source[channel], count: count)
            }
            return copy
        }
        return nil
    }

    private func sameFormat(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }
}

enum SpeakerError: LocalizedError {
    case engineFailed(String)

    var errorDescription: String? {
        switch self {
        case .engineFailed(let detail):
            return "Couldn't play the dubbed voice. \(detail)"
        }
    }
}
