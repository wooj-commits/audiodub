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

    /// Smooths grammar in an Apple Translate draft. Any rewrite that changes the meaning is discarded.
    static func polish(source: String, draft: String, sourceLanguage: String, targetLanguage: String) async -> String {
        guard isAvailable else { return draft }
        let prompt = """
        The draft is already a translation from \(sourceLanguage) into \(targetLanguage).
        Original: \(source)
        Draft: \(draft)
        Return the draft with only small grammar fixes. Do not add, remove, or explain anything. If it is already fine, return the draft unchanged.
        """
        guard let spoken = await respond(prompt, fallback: draft), staysFaithful(spoken, to: draft) else {
            return draft
        }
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
            You edit a translation that will be spoken aloud.
            Never add facts, never finish an unfinished thought, and never explain your answer.
            Return only the edited line.
            """)
    }

    private static func respond(_ prompt: String, fallback: String) async -> String? {
        let session = standby ?? makeSession()
        standby = nil
        let next = makeSession()
        standby = next
        next.prewarm()

        // The model call stays off the main actor. If it is slow, the dub speaks the
        // normal translation instead of waiting.
        let finished: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                do {
                    let response = try await session.respond(
                        to: prompt,
                        options: GenerationOptions(temperature: 0, maximumResponseTokens: 120)
                    )
                    return response.content
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(1500))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let finished, let cleaned = clean(finished), !cleaned.isEmpty else {
            standby = nil
            return fallback
        }
        return cleaned
    }

    private static func clean(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var line = lines.first else { return nil }
        let labels = ["Spoken line:", "Translation:", "Corrected:", "Transcript:"]
        for label in labels where line.lowercased().hasPrefix(label.lowercased()) {
            line = String(line.dropFirst(label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'"))
        return line.isEmpty ? nil : line
    }

    private static func staysFaithful(_ candidate: String, to draft: String) -> Bool {
        let edited = normalized(candidate)
        let original = normalized(draft)
        if edited.isEmpty || original.isEmpty { return false }
        if edited == original { return true }
        let ratio = Double(edited.count) / Double(original.count)
        guard ratio >= 0.65, ratio <= 1.35 else { return false }
        let notes = ["translation", "transcript", "corrected", "spoken line", "here is", "the original"]
        if notes.contains(where: { edited.localizedCaseInsensitiveContains($0) && !original.localizedCaseInsensitiveContains($0) }) {
            return false
        }
        let draftWords = Set(contentWords(in: original))
        if draftWords.isEmpty { return true }
        let shared = draftWords.intersection(contentWords(in: edited))
        return Double(shared.count) / Double(draftWords.count) >= 0.5
    }

    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”'"))
    }

    private static func contentWords(in text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map { String($0).lowercased() }.filter { $0.count >= 4 }
    }
}
