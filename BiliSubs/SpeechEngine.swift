import Foundation
import WhisperKit

enum WhisperModel: String, CaseIterable, Identifiable, Sendable {
    case fast = "openai_whisper-small"
    case balanced = "openai_whisper-large-v3-v20240930_turbo_632MB"
    case accurate = "openai_whisper-large-v3-v20240930"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .fast: return "Fast (small, ~0.5 GB)"
        case .balanced: return "Balanced (turbo, ~0.6 GB)"
        case .accurate: return "Accurate (turbo full, ~1.6 GB)"
        }
    }
}

/// A loaded WhisperKit model. Only one transcription loop uses it at a time.
struct SpeechEngine: @unchecked Sendable {
    private let kit: WhisperKit

    /// Downloads on first use, then loads. `progress` is nil once the download is done.
    static func load(_ model: WhisperModel,
                     progress: @escaping @Sendable (Double?) -> Void) async throws -> SpeechEngine {
        var base = URL.applicationSupportDirectory.appending(path: "WhisperModels", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Models can be downloaded again, so keep them out of backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? base.setResourceValues(values)

        // The app container path can change between installs, so a relative path is saved.
        let key = "modelPath.\(model.rawValue)"
        var folder = UserDefaults.standard.string(forKey: key).map { base.appending(path: $0) }
        if let saved = folder, !FileManager.default.fileExists(atPath: saved.path) { folder = nil }

        if folder == nil {
            progress(0)
            let downloaded = try await WhisperKit.download(
                variant: model.rawValue, downloadBase: base,
                progressCallback: { progress($0.fractionCompleted) })
            if let relative = downloaded.path.components(separatedBy: "/WhisperModels/").last {
                UserDefaults.standard.set(relative, forKey: key)
            }
            folder = downloaded
        }
        progress(nil)
        try Task.checkCancellation()

        do {
            // Default compute units avoid the GPU, which iOS blocks in the background (PiP).
            let config = WhisperKitConfig(
                modelFolder: folder!.path, tokenizerFolder: base,
                verbose: false, prewarm: true, load: true, download: false)
            return SpeechEngine(kit: try await WhisperKit(config))
        } catch {
            UserDefaults.standard.removeObject(forKey: key)   // verify the files next time
            throw error
        }
    }

    func transcribe(_ samples: [Float], language: String, isFinal: Bool) async throws -> String {
        var options = DecodingOptions()
        options.task = .transcribe
        options.language = language
        options.usePrefillPrompt = true
        options.detectLanguage = false
        options.skipSpecialTokens = true
        options.withoutTimestamps = true
        options.temperatureFallbackCount = isFinal ? 2 : 0
        options.windowClipTime = 0       // otherwise very short clips are skipped

        // .measurement mode has no automatic gain, so speaker audio arrives quiet.
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        let gain = peak > 0 ? min(0.9 / peak, 40) : 1
        let results: [TranscriptionResult] = try await kit.transcribe(
            audioArray: gain > 1 ? samples.map { $0 * gain } : samples,
            decodeOptions: options)

        var text = results.flatMap { $0.segments }
            .filter { !($0.noSpeechProb > 0.6 && $0.avgLogprob < -1) }
            .map { $0.text }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Whisper invents these over music or silence.
        let invented = ["Amara.org", "请不吝点赞", "明镜与点点", "字幕志愿者"]
        if invented.contains(where: text.contains) { return "" }
        if let first = text.first, let last = text.last,
           "([（【".contains(first), ")]）】".contains(last) { return "" }

        if language == "zh" {
            text = text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
        }
        return text
    }
}

/// Turns the audio in a SampleStore into partial and final caption segments.
@MainActor
final class StreamingTranscriber {
    let store = SampleStore()
    private var loop: Task<Void, Never>?

    /// `after` is the previous loop: the model must not run two transcriptions at once.
    func start(engine: SpeechEngine, language: String, after previous: Task<Void, Never>?,
               onSegment: @escaping @MainActor (CaptionSegment) -> Void,
               onError: @escaping @MainActor (String) -> Void) {
        let store = store
        loop = Task.detached(priority: .userInitiated) {
            await previous?.value
            var id = 1
            var partial = ""
            var start = Date()
            var partialLength = 0

            while !Task.isCancelled {
                let audio: [Float]
                let consumed: Int?
                switch store.next() {
                case .wait:
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                case .partial(let samples):
                    // Wait for at least 0.5 s of new audio.
                    if samples.count - partialLength < SampleStore.sampleRate / 2 {
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                    audio = samples
                    consumed = nil
                case .line(let samples, let count):
                    audio = samples
                    consumed = count
                }

                if partial.isEmpty {
                    start = Date().addingTimeInterval(-Double(audio.count) / Double(SampleStore.sampleRate))
                }
                var text = ""
                do {
                    text = try await engine.transcribe(audio, language: language, isFinal: consumed != nil)
                } catch {
                    if !Task.isCancelled { await onError("Speech: \(error.localizedDescription)") }
                }
                if Task.isCancelled { break }

                if let consumed {
                    // Never lose words already shown if the final pass comes back empty.
                    let final = text.isEmpty ? partial : text
                    if !final.isEmpty {
                        await onSegment(CaptionSegment(id: id, text: final, isFinal: true,
                                                       start: start, end: Date()))
                        id += 1
                    }
                    store.consume(consumed)
                    partial = ""
                    partialLength = 0
                } else {
                    partialLength = audio.count
                    if !text.isEmpty {
                        partial = text
                        await onSegment(CaptionSegment(id: id, text: text, isFinal: false,
                                                       start: start, end: Date()))
                    }
                }
            }
        }
    }

    /// Returns the cancelled loop so the next one can wait for it.
    func stop() -> Task<Void, Never>? {
        loop?.cancel()
        return loop
    }
}
