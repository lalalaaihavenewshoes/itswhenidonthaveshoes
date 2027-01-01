import Foundation

struct SpeechLanguage: Identifiable, Sendable {
    let id: String            // its first two letters are the Whisper language code
    let translationID: String // Translation framework language
    let name: String

    static let all: [SpeechLanguage] = [
        .init(id: "zh-CN", translationID: "zh-Hans", name: "Chinese (Mandarin)"),
        .init(id: "en-US", translationID: "en-US", name: "English"),
        .init(id: "ja-JP", translationID: "ja", name: "Japanese"),
        .init(id: "ko-KR", translationID: "ko", name: "Korean"),
        .init(id: "es-ES", translationID: "es", name: "Spanish"),
        .init(id: "fr-FR", translationID: "fr", name: "French"),
        .init(id: "de-DE", translationID: "de", name: "German")
    ]
}

enum DisplayMode: String, CaseIterable, Identifiable, Sendable {
    case bilingual = "Bilingual"
    case translated = "English Only"
    case original = "Original Only"
    var id: String { rawValue }
}

/// One recognized utterance.
struct CaptionSegment: Sendable, Equatable {
    let id: Int
    let text: String
    let isFinal: Bool
    let start: Date
    let end: Date
}

/// A caption as shown on screen.
struct CaptionLine: Identifiable, Equatable, Sendable {
    let id: String
    var original: String
    var translation: String
}

struct HistoryEntry: Codable, Identifiable, Sendable {
    var id = UUID()
    let session: String
    var key: String? = nil    // optional so older history still loads
    let start: Date
    let end: Date
    let original: String
    var translation: String
}

enum ModelPhase: Equatable, Sendable {
    case loading(Double?)     // download fraction; nil while preparing
    case ready
    case failed(String)
}

struct TranslationJob: Sendable {
    let key: String
    let segment: CaptionSegment
    let source: String
    let target: String
}
