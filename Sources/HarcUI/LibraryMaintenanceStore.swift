import Foundation
import Combine
import HarcStore

/// Drives the two whole-library operations that only make sense locally:
/// re-transcribing the archive when a better engine ships, and building the
/// search index over transcripts already on disk.
///
/// Both are long-running, cancellable, and safe to interrupt — the user closes
/// Settings mid-run far more often than they wait for one to finish. Neither
/// blocks recording; both are explicitly user-initiated rather than something
/// Harc decides to do to a warm laptop on battery.
@MainActor
public final class LibraryMaintenanceStore: ObservableObject {

    public enum Job: Equatable, Sendable {
        case idle
        case reprocessing(ArchiveReprocessor.Progress)
        case indexing(completed: Int, total: Int)

        public var isRunning: Bool { self != .idle }
    }

    @Published public private(set) var job: Job = .idle
    /// Recordings whose transcript came from an older engine.
    @Published public private(set) var reprocessBacklog: Int?
    /// Recordings with a transcript but no search index.
    @Published public private(set) var indexBacklog: Int?
    @Published public private(set) var checking = false
    @Published public private(set) var failedIndexCount = 0
    private var refreshID = UUID()
    static let batchLimit = 1000
    /// Outcome of the last reprocess run, for a result line in Settings.
    @Published public private(set) var lastOutcome: String?

    /// Optional because Settings can be opened before the database finishes
    /// bootstrapping. Every operation no-ops until it lands rather than
    /// pretending an empty library.
    private let store: RecordingStore?
    private let embedder: any TextEmbedder
    /// Supplies the current STT engine. A closure because the engine identity
    /// can change under the app (model swap) without this object being rebuilt.
    private let transcriberProvider: @MainActor () -> (any ArchiveTranscriber)?
    private var reprocessor: ArchiveReprocessor?
    private var activeTask: Task<Void, Never>?

    public init(
        store: RecordingStore?,
        embedder: any TextEmbedder = HashedLexicalEmbedder(),
        transcriberProvider: @escaping @MainActor () -> (any ArchiveTranscriber)?
    ) {
        self.store = store
        self.embedder = embedder
        self.transcriberProvider = transcriberProvider
    }

    /// Recompute both backlogs. Cheap enough to call whenever Settings appears.
    public func refreshBacklogs() async {
        let request = UUID()
        refreshID = request
        checking = true
        var stale: Int?
        var unindexed: Int?
        if let store {
            if let transcriber = transcriberProvider() {
                stale = try? await store.reprocessBacklogCount(currentModelID: transcriber.modelID)
            }
            unindexed = try? await store.recordingsNeedingIndex().count
        }
        guard refreshID == request else { return }
        reprocessBacklog = stale
        indexBacklog = unindexed
        checking = false
    }

    // MARK: - Reprocess

    public func startReprocess() {
        guard !job.isRunning, !checking, let store, let reprocessBacklog, reprocessBacklog > 0 else { return }
        guard let transcriber = transcriberProvider() else {
            self.reprocessBacklog = nil
            lastOutcome = "The speech engine is unavailable. Check again when it’s ready."
            return
        }
        let limit = min(Self.batchLimit, reprocessBacklog)
        let reprocessor = ArchiveReprocessor(store: store)
        self.reprocessor = reprocessor
        job = .reprocessing(.init(completed: 0, total: limit, failed: 0, currentTitle: nil))
        lastOutcome = nil

        activeTask = Task { [weak self] in
            let outcome = await reprocessor.reprocessStale(
                using: transcriber, limit: limit,
                onProgress: { progress in
                    // Hop to the main actor to publish; the callback arrives on
                    // the reprocessor's executor.
                    Task { @MainActor in
                        guard let store = self, store.reprocessor === reprocessor else { return }
                        store.job = .reprocessing(progress)
                    }
                }
            )
            await MainActor.run {
                self?.finishReprocess(outcome)
            }
        }
    }

    private func finishReprocess(_ outcome: ArchiveReprocessor.Outcome) {
        checking = true
        job = .idle
        reprocessor = nil
        var parts: [String] = []
        if outcome.queryFailed { parts.append("Couldn’t read the recording list. Please try again.") }
        if outcome.reprocessed > 0 {
            parts.append("\(outcome.reprocessed) re-transcribed")
        }
        if outcome.failed > 0 { parts.append("\(outcome.failed) failed") }
        if outcome.missingAudio > 0 { parts.append("\(outcome.missingAudio) missing audio") }
        if outcome.cancelled { parts.append("stopped early") }
        lastOutcome = parts.isEmpty ? "Everything was already current." : parts.joined(separator: " · ")
        Task { await refreshBacklogs() }
    }

    // MARK: - Search index

    public func startIndexing() {
        guard !job.isRunning, !checking, let store, let indexBacklog, indexBacklog > 0 else { return }
        job = .indexing(completed: 0, total: indexBacklog)
        failedIndexCount = 0
        lastOutcome = nil

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.checking = true
                self.job = .idle
                Task { await self.refreshBacklogs() }
            }
            let pending: [Recording]
            do {
                pending = try await store.recordingsNeedingIndex()
            } catch {
                self.indexBacklog = nil
                self.lastOutcome = "Couldn’t read the search backlog. Please try again."
                return
            }
            var indexed = 0
            for (offset, recording) in pending.enumerated() {
                if Task.isCancelled { break }
                defer { self.job = .indexing(completed: offset + 1, total: pending.count) }
                guard let id = recording.id, let text = recording.transcriptText,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.failedIndexCount += 1
                    continue
                }
                let durationMs = recording.endedAt.map { Int($0.timeIntervalSince(recording.startedAt) * 1000) }
                do {
                    let count = try await store.indexTranscript(
                        recordingID: id, text: text, durationMs: durationMs, embedder: self.embedder
                    )
                    if count > 0 { indexed += 1 } else { self.failedIndexCount += 1 }
                } catch {
                    self.failedIndexCount += 1
                }
            }
            var parts = ["\(indexed) indexed for search"]
            if self.failedIndexCount > 0 { parts.append("\(self.failedIndexCount) failed") }
            if Task.isCancelled { parts.append("stopped early") }
            self.lastOutcome = parts.joined(separator: " · ")
        }
    }

    /// Index a single recording — the post-stop hook, so new recordings are
    /// searchable without waiting for a manual pass.
    public func indexNewRecording(id: Int64, text: String, durationMs: Int?) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let store else { return }
        Task { [store, embedder] in
            _ = try? await store.indexTranscript(
                recordingID: id,
                text: text,
                durationMs: durationMs,
                embedder: embedder
            )
        }
    }

    // MARK: - Cancellation

    public func cancel() {
        activeTask?.cancel()
        if let reprocessor {
            Task { await reprocessor.cancel() }
        }
        // The in-flight database call still owns its result. Keep the job
        // occupied until its task exits, so it cannot finish over a new job.
    }

    /// The embedder search should use, so the query is embedded by the same
    /// model the index was built with.
    public var searchEmbedder: any TextEmbedder { embedder }
}
