@preconcurrency import AVFoundation
import SwiftUI
@preconcurrency import Translation

@MainActor
final class CaptionCoordinator: ObservableObject {
    @Published var sourceID: String { didSet { languagesChanged() } }
    @Published var targetID: String { didSet { languagesChanged() } }
    @Published var mode: DisplayMode { didSet { saveSettings(); redraw() } }
    @Published var model: WhisperModel { didSet { if model != oldValue { saveSettings(); modelChanged() } } }
    @Published var naturalPhrasing: Bool { didSet { saveSettings(); if !naturalPhrasing { pendingPolish = nil } } }
    @Published private(set) var modelPhase = ModelPhase.loading(nil)
    @Published private(set) var isListening = false
    @Published private(set) var hasPartial = false
    @Published private(set) var lines: [CaptionLine] = []
    @Published var notice: String? = nil
    @Published private(set) var history: [HistoryEntry]
    /// Used only before iOS 26, where a session must come from `.translationTask`.
    @Published private(set) var viewConfiguration: TranslationSession.Configuration? = nil

    @Published var captureSource: CaptureSource { didSet {
        UserDefaults.standard.set(captureSource.rawValue, forKey: "capture")
        if isListening { startListening() }
    } }

    private let receiver = BroadcastReceiver()
    private var llmFinals: [TranslationJob] = []
    private var llmWorkers: [String: Task<Void, Never>] = [:]
    private var llmPartial: (key: String, task: Task<Void, Never>)?
    private var llmPending: TranslationJob?

    let renderer: CaptionRenderer
    let pip: PiPController

    private let audio = AudioController()
    private var speech: SpeechEngine?
    private var transcriber: StreamingTranscriber?
    private var previousLoop: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var recognizerID = ""
    private var openJob: TranslationJob?
    private var wantsListening = true
    private var partialQueuedAt = Date.distantPast
    private var partialWork: (key: String, task: Task<String, Error>)?
    private var polishing = false
    private var pendingPolish: (job: TranslationJob, draft: String)?
    private var directTranslation: Task<Void, Never>?
    private var activated = false
    private let historySession = UUID().uuidString

    private var seenText: [String: String] = [:]
    private var finished: Set<String> = []
    private var cleared: Set<String> = []
    private var finalJobs: [TranslationJob] = []
    private var partialJob: TranslationJob?

    init() {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: "source") ?? "zh-CN"
        sourceID = SpeechLanguage.all.contains { $0.id == saved } ? saved : "zh-CN"
        model = WhisperModel(rawValue: defaults.string(forKey: "model") ?? "") ?? .balanced
        naturalPhrasing = defaults.bool(forKey: "natural")
        targetID = defaults.string(forKey: "target") ?? "en-US"
        mode = DisplayMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .bilingual
        captureSource = CaptureSource(rawValue: defaults.string(forKey: "capture") ?? "") ?? .microphone
        history = HistoryStore.load()
        let renderer = CaptionRenderer()
        self.renderer = renderer
        pip = PiPController(displayLayer: renderer.displayLayer)
    }

    // MARK: - Listening

    func activate() async {
        guard !activated else { return }
        activated = true
        renderer.onTick = { [weak self] in self?.pip.refresh() }
        renderer.start()
        redraw()
        configureTranslation()
        // Silent audio keeps the app (and PiP) alive during a long first download.
        do { try audio.startKeepAlive() } catch { notice = error.localizedDescription }
        guard await AVAudioApplication.requestRecordPermission() else {
            wantsListening = false
            notice = "Allow Microphone access in Settings > BiliSubs, then tap Resume."
            loadModel()
            return
        }
        loadModel()
    }

    func toggleListening() {
        if isListening {
            wantsListening = false
            pause()
        } else {
            wantsListening = true
            Task {
                guard await AVAudioApplication.requestRecordPermission() else {
                    notice = "Allow Microphone access in Settings > BiliSubs."
                    return
                }
                if speech != nil { startListening() } else if case .failed = modelPhase { loadModel() }
            }
        }
    }

    // MARK: - Model

    func loadModel() {
        loading?.cancel()
        speech = nil
        modelPhase = .loading(nil)
        redraw()
        let choice = model
        let owner = self
        let old = previousLoop
        loading = Task {
            await old?.value
            guard !Task.isCancelled else { return }
            do {
                let engine = try await SpeechEngine.load(choice) { fraction in
                    Task { @MainActor in owner.downloadProgress(fraction, for: choice) }
                }
                guard !Task.isCancelled else { return }
                speech = engine
                modelPhase = .ready
                redraw()
                if wantsListening { startListening() }
            } catch {
                guard !Task.isCancelled else { return }
                modelPhase = .failed(error.localizedDescription)
                redraw()
            }
        }
    }

    private func downloadProgress(_ fraction: Double?, for choice: WhisperModel) {
        guard choice == model, speech == nil else { return }
        if case .failed = modelPhase { return }
        modelPhase = .loading(fraction)
        redraw()
    }

    private func modelChanged() {
        guard activated else { return }
        stopTranscriber()
        isListening = false
        do { try audio.startKeepAlive() } catch { notice = error.localizedDescription }
        loadModel()
    }

    // MARK: - Capture

    private func startListening() {
        stopTranscriber()
        guard let speech else { return }
        let transcriber = StreamingTranscriber()
        tune(transcriber.store)
        do {
            if captureSource == .microphone {
                receiver.stop()
                try audio.startMicrophone(into: transcriber.store)
            } else {
                // Silent playback keeps the app running while the extension sends audio.
                try audio.startKeepAlive()
                try receiver.start(into: transcriber.store)
            }
        } catch {
            isListening = false
            notice = error.localizedDescription
            return
        }
        // Each run numbers its segments from 1, so keys include its own ID.
        let runID = UUID().uuidString
        recognizerID = runID
        let source = translationID(for: sourceID)
        let target = targetID
        transcriber.start(
            engine: speech, language: String(sourceID.prefix(2)), after: previousLoop,
            onSegment: { [weak self] segment in
                guard let self, self.recognizerID == runID else { return }
                self.ingest(TranslationJob(key: "\(runID)#\(segment.id)", segment: segment,
                                           source: source, target: target))
            },
            onError: { [weak self] message in self?.report(message) })
        self.transcriber = transcriber
        isListening = true
        notice = nil
        redraw()
    }

    private func stopTranscriber() {
        recognizerID = ""
        if let transcriber { previousLoop = transcriber.stop() }
        transcriber = nil
        // Keep the words on screen: the unfinished line becomes final.
        if let job = openJob {
            let old = job.segment
            ingest(TranslationJob(
                key: job.key,
                segment: CaptionSegment(id: old.id, text: old.text, isFinal: true,
                                        start: old.start, end: old.end),
                source: job.source, target: job.target))
        }
    }

    private func pause() {
        audio.stop()
        receiver.stop()
        stopTranscriber()
        isListening = false
        // Keeps the app alive so a PiP window stays up while paused.
        do { try audio.startKeepAlive() } catch { notice = error.localizedDescription }
        redraw()
    }

    /// Restarts the microphone after an interruption or audio route change.
    func recover() {
        guard activated, !audio.isRunning else { return }
        if isListening {
            startListening()
        } else {
            do { try audio.startKeepAlive() } catch { notice = error.localizedDescription }
        }
    }

    func clearScreen() {
        stopTranscriber()
        cleared.formUnion(lines.map(\.id))
        lines = []
        redraw()
        if isListening { startListening() }
    }

    // MARK: - Incoming speech

    private func ingest(_ job: TranslationJob) {
        let segment = job.segment
        guard !finished.contains(job.key) else { return }
        if !segment.isFinal, seenText[job.key] == segment.text { return }
        seenText[job.key] = segment.text
        openJob = segment.isFinal ? nil : job
        hasPartial = !segment.isFinal
        if segment.isFinal {
            finished.insert(job.key)
            seenText[job.key] = nil
        }

        let sameLanguage = job.source == job.target
        if !cleared.contains(job.key) {
            if let index = lines.lastIndex(where: { $0.id == job.key }) {
                lines[index].original = segment.text
                if sameLanguage { lines[index].translation = segment.text }
            } else {
                lines.append(CaptionLine(id: job.key, original: segment.text,
                                         translation: sameLanguage ? segment.text : ""))
                if lines.count > 200 { lines.removeFirst(lines.count - 200) }
            }
        }

        // A line from before a language change cannot use the new session.
        let outdated = job.source != translationID(for: sourceID) || job.target != targetID
        if sameLanguage || outdated {
            complete(job, translated: "", error: nil)
        } else if LLMSettings.current.isReady {
            enqueueLLM(job)
        } else if segment.isFinal {
            if partialJob?.key == job.key { partialJob = nil }
            if partialWork?.key == job.key { partialWork?.task.cancel() }
            finalJobs.append(job)
        } else {
            partialJob = job
            partialQueuedAt = Date()
        }
        redraw()
    }

    // MARK: - LLM translation

    private func enqueueLLM(_ job: TranslationJob) {
        if job.segment.isFinal {
            llmPending = nil
            if llmPartial?.key == job.key { llmPartial?.task.cancel() }
            llmFinals.append(job)
            // Too far behind: the oldest goes to Apple's translator.
            if llmFinals.count > 3 { finalJobs.append(llmFinals.removeFirst()) }
            startLLMFinals()
        } else {
            // One interim request at a time. The newest text waits, so requests finish.
            llmPending = job
            startLLMPartial()
        }
    }

    private func startLLMPartial() {
        guard llmPartial == nil, let job = llmPending else { return }
        llmPending = nil
        let context = recentContext(before: job.key)
        let task = Task {
            let text = try? await LLMTranslator.translate(
                job.segment.text, context: context, settings: .current)
            if let text, !Task.isCancelled, !finished.contains(job.key) { show(text, for: job.key) }
            llmPartial = nil
            startLLMPartial()
        }
        llmPartial = (job.key, task)
    }

    private func startLLMFinals() {
        while llmWorkers.count < 2, !llmFinals.isEmpty {
            let job = llmFinals.removeFirst()
            let context = recentContext(before: job.key)
            llmWorkers[job.key] = Task {
                do {
                    let text = try await LLMTranslator.translate(
                        job.segment.text, context: context, settings: .current)
                    complete(job, translated: text, error: nil, fromLLM: true)
                } catch {
                    if !Task.isCancelled {
                        notice = "LLM: \(error.localizedDescription) Using Apple translation."
                    }
                    finalJobs.append(job)
                }
                llmWorkers[job.key] = nil
                startLLMFinals()
            }
        }
    }

    private func recentContext(before key: String) -> [(String, String)] {
        lines.prefix { $0.id != key }.suffix(4).map { ($0.original, $0.translation) }
    }

    // MARK: - Tuning

    private func tune(_ store: SampleStore) {
        let defaults = UserDefaults.standard
        let gain = defaults.object(forKey: "gain") as? Double ?? 2
        store.tune(gain: captureSource == .microphone ? Float(gain) : 1,
                   sensitivity: Float(defaults.object(forKey: "sensitivity") as? Double ?? 0.6))
    }

    func applyTuning() { if let store = transcriber?.store { tune(store) } }

    var meter: (level: Float, threshold: Float) { transcriber?.store.meter ?? (0, 0) }

    // MARK: - Translation

    private func translationID(for speechID: String) -> String {
        SpeechLanguage.all.first { $0.id == speechID }?.translationID ?? speechID
    }

    var pairConfiguration: TranslationSession.Configuration {
        TranslationSession.Configuration(
            source: Locale.Language(identifier: translationID(for: sourceID)),
            target: Locale.Language(identifier: targetID))
    }

    private func configureTranslation() {
        if #available(iOS 26.0, *) {
            guard directTranslation == nil else { return }
            directTranslation = Task { [weak self] in
                guard let self else { return }
                await Self.serveDirectly(self)
            }
        } else {
            viewConfiguration = translationID(for: sourceID) == targetID ? nil : pairConfiguration
        }
    }

    @available(iOS 26.0, *)
    nonisolated private static func serveDirectly(_ owner: CaptionCoordinator) async {
        while !Task.isCancelled {
            guard let job = await owner.nextJob() else {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            let work = Task.detached { () -> String in
                let session = TranslationSession(
                    installedSource: Locale.Language(identifier: job.source),
                    target: Locale.Language(identifier: job.target))
                return try await session.translate(job.segment.text).targetText
            }
            // A partial is cancelled as soon as its final text arrives.
            if !job.segment.isFinal { await owner.track(work, for: job.key) }
            do {
                let translated = try await work.value
                await owner.complete(job, translated: translated, error: nil)
            } catch {
                let message = work.isCancelled ? nil : error.localizedDescription
                await owner.complete(job, translated: "", error: message)
            }
        }
    }

    private func track(_ task: Task<String, Error>, for key: String) {
        if finished.contains(key) { task.cancel() }
        partialWork = (key, task)
    }

    nonisolated static func serve(_ session: TranslationSession, for owner: CaptionCoordinator) async {
        nonisolated(unsafe) let session = session
        while !Task.isCancelled {
            guard let job = await owner.nextJob() else {
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            do {
                let response = try await session.translate(job.segment.text)
                await owner.complete(job, translated: response.targetText, error: nil)
            } catch {
                await owner.complete(job, translated: "", error: error.localizedDescription)
            }
        }
    }

    private func nextJob() -> TranslationJob? {
        if !finalJobs.isEmpty { return finalJobs.removeFirst() }
        // Debounce: only the newest partial, after it has settled for a moment.
        guard Date().timeIntervalSince(partialQueuedAt) >= 0.2 else { return nil }
        defer { partialJob = nil }
        return partialJob
    }

    private func complete(_ job: TranslationJob, translated: String, error: String?,
                          fromLLM: Bool = false) {
        // A partial that finishes after its final is stale.
        if !job.segment.isFinal, finished.contains(job.key) { return }
        if let error { notice = "Translation: \(error). Try Download Languages." }
        if !translated.isEmpty { show(translated, for: job.key) }
        guard job.segment.isFinal else { return }

        history.append(HistoryEntry(
            session: historySession, key: job.key, start: job.segment.start, end: job.segment.end,
            original: job.segment.text, translation: translated))
        history = Array(history.suffix(2000))
        HistoryStore.save(history)

        if naturalPhrasing, !fromLLM, !translated.isEmpty, job.source.hasPrefix("zh"), job.target.hasPrefix("en") {
            pendingPolish = (job, translated)    // replaces any older request still waiting
            polishNext()
        }
    }

    private func show(_ translated: String, for key: String) {
        guard let index = lines.lastIndex(where: { $0.id == key }) else { return }
        lines[index].translation = translated
        redraw()
    }

    /// One rewrite at a time, off the caption path, so it can never build up a backlog.
    private func polishNext() {
        guard !polishing, let next = pendingPolish else { return }
        pendingPolish = nil
        polishing = true
        Task {
            let work = Task.detached {
                await Polisher.polish(chinese: next.job.segment.text, draft: next.draft,
                                      domain: LLMSettings.current.domain)
            }
            let timeout = Task {
                try await Task.sleep(for: .seconds(6))
                work.cancel()
            }
            let better = await work.value
            timeout.cancel()
            if let better, naturalPhrasing, !work.isCancelled {
                show(better, for: next.job.key)
                if let index = history.lastIndex(where: { $0.key == next.job.key }) {
                    history[index].translation = better
                    HistoryStore.save(history)
                }
            }
            polishing = false
            polishNext()
        }
    }

    func report(_ message: String) { notice = message }

    // MARK: - Settings and history

    private func languagesChanged() {
        saveSettings()
        partialJob = nil
        pendingPolish = nil
        llmPending = nil
        llmPartial?.task.cancel()
        let queued = llmFinals
        llmFinals = []
        for job in queued { complete(job, translated: "", error: nil) }
        let pending = finalJobs
        finalJobs = []
        for job in pending { complete(job, translated: "", error: nil) }
        if activated { configureTranslation() }
        if isListening { startListening() }
    }

    private func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(sourceID, forKey: "source")
        defaults.set(targetID, forKey: "target")
        defaults.set(mode.rawValue, forKey: "mode")
        defaults.set(model.rawValue, forKey: "model")
        defaults.set(naturalPhrasing, forKey: "natural")
    }

    private var statusText: String {
        switch modelPhase {
        case .loading(let fraction?): return "Downloading model \(Int(fraction * 100))%"
        case .loading: return "Preparing model…"
        case .failed: return "Model failed to load"
        case .ready: return isListening ? (hasPartial ? "Hearing…" : "Listening…") : "Paused"
        }
    }

    private func redraw() {
        renderer.update(previous: lines.dropLast().last,
                        current: lines.last,
                        status: statusText,
                        mode: mode)
    }

    func clearHistory() {
        history = []
        HistoryStore.save(history)
    }
}
