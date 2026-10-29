import Foundation
import FoundationModels
import os

/// Uses the on-device Apple Intelligence model to repair a live transcript and
/// keep the spoken translation faithful. Devices without Apple Intelligence skip this.
@MainActor
enum AppleIntelligenceDub {
    private static let logger = Logger(subsystem: "com.woojincho.AudioDub", category: "intelligence")
    private static let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    private static var standby: LanguageModelSession?

    static var isAvailable: Bool {
        model.isAvailable
    }

    static func warm() {
        guard isAvailable, standby == nil else { return }
        let session = makeSession()
        standby = session
        session.prewarm()
    }

    static func languageName(_ language: Locale.Language) -> String {
        let identifier = language.maximalIdentifier
        if let name = Locale.current.localizedString(forIdentifier: identifier), !name.isEmpty {
            return name
        }
        if let code = language.languageCode?.identifier,
           let name = Locale.current.localizedString(forLanguageCode: code), !name.isEmpty {
            return name
        }
        return identifier
    }

    /// Fixes likely speech-recognition mistakes without changing what was said.
    static func correct(_ text: String, language: String) async -> String {
        guard isAvailable else { return text }
        let prompt = """
        Language: \(language)
        Speech transcript: \(text)
        Return only the corrected transcript in \(language). Keep the same meaning, names, and numbers. Do not translate it.
        """
        guard let corrected = await respond(prompt, fallback: text) else { return text }
        guard plausible(corrected, comparedWith: text) else { return text }
        if corrected != text {
            logger.info("Corrected a transcript with Apple Intelligence")
            #if os(iOS)
            PhoneLog.write("intelligence corrected transcript")
            #endif
        }
        return corrected
    }

    /// Makes the spoken line match the source more closely than the draft translation.
    static func polish(source: String, draft: String, sourceLanguage: String, targetLanguage: String) async -> String {
        guard isAvailable else { return draft }
        let prompt = """
        Source language: \(sourceLanguage)
        Target language: \(targetLanguage)
        What was said: \(source)
        Draft translation: \(draft)
        Return only the \(targetLanguage) line to speak aloud. Preserve meaning, names, and numbers. If the draft is already accurate, return it unchanged. No labels or explanation.
        """
        guard let spoken = await respond(prompt, fallback: draft) else { return draft }
        guard plausible(spoken, comparedWith: draft) else { return draft }
        if spoken != draft {
            logger.info("Polished a dub line with Apple Intelligence")
            #if os(iOS)
            PhoneLog.write("intelligence polished dub")
            #endif
        }
        return spoken
    }

    private static func makeSession() -> LanguageModelSession {
        LanguageModelSession(model: model, instructions: """
            You improve live dubbing. Transcripts come from speech recognition and may contain mistakes.
            Reply with only the requested line. Do not add quotes, labels, or commentary.
            """)
    }

    private static func respond(_ prompt: String, fallback: String) async -> String? {
        let session = standby ?? makeSession()
        standby = nil
        let next = makeSession()
        standby = next
        next.prewarm()

        let finished = await withTaskGroup(of: String?.self) { group in
            group.addTask { @MainActor in
                do {
                    let response = try await session.respond(
                        to: prompt,
                        options: GenerationOptions(temperature: 0.2, maximumResponseTokens: 180)
                    )
                    return response.content
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let finished, let cleaned = clean(finished) else {
            standby = nil
            return nil
        }
        if cleaned.isEmpty { return fallback }
        return cleaned
    }

    private static func clean(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var line = lines.last else { return nil }
        let labels = ["Spoken line:", "Translation:", "Corrected:", "Transcript:"]
        for label in labels where line.lowercased().hasPrefix(label.lowercased()) {
            line = String(line.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'"))
        return line.isEmpty ? nil : line
    }

    private static func plausible(_ candidate: String, comparedWith original: String) -> Bool {
        let limit = max(80, original.count * 3)
        return !candidate.isEmpty && candidate.count <= limit
    }
}
