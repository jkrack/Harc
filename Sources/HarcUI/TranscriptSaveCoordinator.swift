import Foundation
import os
import HarcCore

/// The app owns this queue even while the Library is hidden. Register edits
/// synchronously when the AppKit binding changes, so navigation and quit see
/// the last keystroke even before SwiftUI's next update or the debounce.
@MainActor
public final class TranscriptSaveCoordinator {
    struct Key: Hashable, Sendable {
        let recordingID: Int64?
        let wavPath: String
    }

    struct Edit: Sendable {
        let key: Key
        let generation: UUID
        let revision: UUID
        let document: TranscriptDocument
        let previous: String
        let text: String
    }

    struct Failure {
        let edit: Edit
        let error: Error
    }

    struct Receipt: Sendable {
        let document: TranscriptDocument
        let boundaries: [Int]
        let corrections: [VocabularyCorrectionDetector.Candidate]
    }

    typealias Completion = @MainActor (Edit, Result<Receipt, Error>) -> Void
    typealias FileWrite = @Sendable (TranscriptDocument, String) throws -> Void
    typealias Commit = @Sendable (Int64, String) async throws -> Void

    private struct Request {
        let edit: Edit
        let commit: Commit
        let completion: Completion
    }

    private let files = OperationQueue()
    private let write: FileWrite
    private var debounce: [Key: Task<Void, Never>] = [:]
    private var pending: [Key: Request] = [:]
    private var active: [Key: Task<Void, Never>] = [:]
    private var failed: [Key: (Request, Error)] = [:]

    init(write: @escaping FileWrite = { document, text in
        _ = try document.save(editedText: text)
    }) {
        self.write = write
        files.name = "Harc.TranscriptSave"
        // Reopening a document and application termination can both be
        // waiting for an autosave. Avoid starving these writes behind
        // unrelated background work when the machine is under load.
        files.qualityOfService = .userInitiated
        files.maxConcurrentOperationCount = 2
    }

    func stage(_ edit: Edit, commit: @escaping Commit, completion: @escaping Completion) {
        let key = edit.key
        failed[key] = nil
        pending[key] = Request(edit: edit, commit: commit, completion: completion)
        debounce[key]?.cancel()
        debounce[key] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard self?.pending[key]?.edit.revision == edit.revision else { return }
            self?.flush(key)
        }
    }

    /// Only unstarted requests are replaceable. A single owner spans both
    /// the file write and the Store's awaited transaction and reprojection.
    func flush(_ key: Key) {
        debounce.removeValue(forKey: key)?.cancel()
        guard active[key] == nil, pending[key] != nil else { return }
        active[key] = Task {
            while debounce[key] == nil, let request = pending.removeValue(forKey: key) {
                let trace = OSSignposter(subsystem: "com.harc.Harc", category: "Library")
                let interval = trace.beginInterval("Save transcript revision", id: trace.makeSignpostID())
                defer { trace.endInterval("Save transcript revision", interval) }
                let edit = request.edit
                let result: Result<Receipt, Error>
                do {
                    let receipt = try await writeFiles(edit)
                    if let id = key.recordingID {
                        try await request.commit(id, edit.text)
                    }
                    result = .success(receipt)
                } catch {
                    result = .failure(error)
                }
                // A newer draft supersedes both UI feedback and retries.
                if pending[key] == nil {
                    if case .failure(let error) = result { failed[key] = (request, error) }
                    request.completion(edit, result)
                }
            }
            active[key] = nil
        }
    }

    private func writeFiles(_ edit: Edit) async throws -> Receipt {
        try await withCheckedThrowingContinuation { continuation in
            files.addOperation { [write] in
                continuation.resume(with: Result {
                    try write(edit.document, edit.text)
                    return Receipt(
                        document: edit.document.replacingInitialText(edit.text),
                        boundaries: TranscriptDocument.speakerTurnOffsets(in: edit.text),
                        corrections: VocabularyCorrectionDetector.detect(old: edit.previous, new: edit.text)
                    )
                })
            }
        }
    }

    /// Reopening A waits only for A. A failure keeps its original text even
    /// when Markdown was replaced but the database transaction failed.
    func settle(_ key: Key) async -> Failure? {
        flush(key)
        while let task = active[key] { await task.value }
        return failed[key].map { request, error in Failure(edit: request.edit, error: error) }
    }

    /// Called from applicationShouldTerminate before any services shut down.
    /// Retry previously failed edits once. A fresh error vetoes this quit.
    public func flushForTermination() async throws {
        for (key, failure) in failed {
            pending[key] = failure.0
        }
        failed.removeAll()
        while !pending.isEmpty || !active.isEmpty {
            for key in pending.keys { flush(key) }
            for task in active.values { await task.value }
        }
        if let failure = failed.values.first { throw failure.1 }
    }
}
