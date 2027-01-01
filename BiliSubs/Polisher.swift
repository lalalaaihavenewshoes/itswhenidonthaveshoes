import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Optional rewrite of a draft translation with Apple's on-device model (iOS 26+).
/// Every failure returns nil, so the draft stays on screen.
enum Polisher {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    static func polish(chinese: String, draft: String, domain: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), isAvailable {
            // A new session each time, so the context never fills up.
            let session = LanguageModelSession(instructions: """
                You edit English subtitles translated from Chinese. Rewrite the draft as natural, \
                conversational English with the same meaning. Do not add, explain or guess anything. \
                If the draft already reads well, return it unchanged. Reply with the subtitle only.
                Topic of the video: \(domain)
                """)
            do {
                let response = try await session.respond(
                    to: "Chinese: \(chinese)\nDraft: \(draft)",
                    options: GenerationOptions(temperature: 0.2))
                let text = response.content
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"“”"))
                // A much longer answer means it added content or chatted.
                return text.isEmpty || text.count > draft.count * 2 + 20 ? nil : text
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }
}
