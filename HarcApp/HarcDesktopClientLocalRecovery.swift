import Foundation
import Synchronization
import HarcClient
import HarcCore
import HarcStore
import HarcUI

/// The resident Client owns publication and recovery. An in-process claim
/// spans suspension points and disappears on termination; the sidecar is
/// the durable pending work. Independent recordings never share a claim.
final class HarcDesktopCaptureLease: Sendable {
    private static let owners = Mutex<Set<URL>>([])
    private let url: URL
    private init(_ url: URL) { self.url = url }

    static func acquire(_ url: URL) -> HarcDesktopCaptureLease? {
        let key = url.standardizedFileURL.resolvingSymlinksInPath()
        return owners.withLock { $0.insert(key).inserted } ? HarcDesktopCaptureLease(key) : nil
    }

    deinit { _ = Self.owners.withLock { $0.remove(url) } }
}

struct HarcDesktopClientLocalTranscription: Sendable {
    let transcript: SessionTranscript
    let speakerEmbeddings: [SpeakerEmbeddingRow]
}

enum HarcDesktopClientLocalRecovery {
    struct Outcome: Sendable {
        var added = 0
        var alreadyVisible = 0
        var transcribed = 0
        var transcriptReused = 0
        var failed = 0
        var issues: [ClientRecoverSyncIssue] = []
    }

    /// Reconcile every verified ClientState master into the local Library
    /// before Host delivery is attempted. Each recording is isolated so a bad
    /// file or failed inference cannot stop the rest of the archive.
    @MainActor
    static func reconcile(
        _ candidates: [HarcDesktopClientRecovery.LocalCandidate],
        store: RecordingStore,
        currentModelID: String,
        onLibraryChange: @MainActor () async -> Void = {},
        transcribe: @MainActor (HarcDesktopClientRecovery.LocalCandidate) async throws
            -> HarcDesktopClientLocalTranscription
    ) async -> Outcome {
        var outcome = Outcome()

        for candidate in candidates {
            guard !Task.isCancelled else { break }
            let capture = candidate.sidecar.capture
            let shortID = String(
                capture.originRecordingID.recordingUUID.uuidString
                    .lowercased().prefix(8)
            )
            do {
                if candidate.sidecar.needsProtectedLibraryProjection {
                    // A scan can finish before the live worker publishes. Take
                    // ownership and re-read its generation before scheduling STT.
                    guard let lease = HarcDesktopCaptureLease.acquire(candidate.masterURL) else { continue }
                    defer { withExtendedLifetime(lease) {} }
                    let latest = try HarcDesktopClientRecovery.decodeSidecar(candidate.sidecarURL)
                    guard latest.capture == capture else { throw HarcDesktopClientError.captureIdentityMismatch }
                    let current = HarcDesktopClientRecovery.LocalCandidate(
                        masterURL: candidate.masterURL, sidecarURL: candidate.sidecarURL, sidecar: latest
                    )
                    let initial = try await reconcilePersistedCapture(current, store: store, currentModelID: currentModelID)
                    if initial.inserted { outcome.added += 1 } else { outcome.alreadyVisible += 1 }
                    await onLibraryChange()
                    let prefs = latest.pendingFinalization
                    guard latest.pendingSpeakerProjection == nil && (prefs != nil || latest.speakerProcessingNeedsRetry) else {
                        guard latest.transcript != nil else { throw HarcDesktopClientError.finalizationIncomplete }
                        outcome.transcriptReused += 1
                        continue
                    }
                    let modelID = prefs.map {
                        HarcDesktopLocalLibraryReprocessPlanner.currentModelID(diarize: $0.diarize, vad: $0.vad)
                    } ?? currentModelID
                    let generated = try await transcribe(current)
                    try await publishFinalization(current, transcript: generated.transcript,
                        embeddings: generated.speakerEmbeddings, retrySpeakers: false, store: store,
                        modelID: modelID)
                    outcome.transcribed += 1
                    await onLibraryChange()
                    continue
                }
                if let sourceID = candidate.sidecar.sourceLocalCanonicalID,
                   let source = try await store.fetch(canonicalID: sourceID) {
                    outcome.alreadyVisible += 1
                    try await completeExistingSourceIfNeeded(
                        source,
                        candidate: candidate,
                        store: store,
                        currentModelID: currentModelID,
                        transcribe: transcribe,
                        outcome: &outcome
                    )
                    await onLibraryChange()
                    continue
                }

                var sidecar = candidate.sidecar
                let initial = try await reconcilePersistedCapture(
                    candidate,
                    store: store,
                    currentModelID: currentModelID
                )
                if initial.inserted {
                    outcome.added += 1
                } else {
                    outcome.alreadyVisible += 1
                }
                // The row is useful immediately, even when this master still
                // needs local STT. Do not make the Library wait for every
                // older archive item to finish transcribing.
                await onLibraryChange()

                if sidecar.transcript != nil,
                   !sidecar.speakerProcessingNeedsRetry {
                    outcome.transcriptReused += 1
                    continue
                }

                let generated = try await transcribe(candidate)
                var transcript = generated.transcript
                transcript.audioPath = candidate.masterURL.path
                let generatedArtifacts = try writeTranscript(
                    transcript,
                    nextTo: candidate.masterURL
                )
                let completed = try await store.reconcileClientCapture(
                    originID: capture.originRecordingID,
                    canonicalPCMHash: capture.canonicalPCMSHA256,
                    canonicalPCMFrames: capture.totalCanonicalFrames,
                    masterURL: candidate.masterURL,
                    startedAt: capture.captureStartedAt,
                    endedAt: capture.captureEndedAt,
                    transcriptText: persistedTranscriptText(transcript),
                    transcriptJSONURL: generatedArtifacts.json,
                    transcriptMarkdownURL: generatedArtifacts.markdown,
                    sttModelID: currentModelID,
                    transcribedAt: Date(),
                    discontinuities: capture.discontinuities
                )
                try await persistEmbeddings(
                    generated.speakerEmbeddings,
                    recording: completed.recording,
                    store: store
                )
                sidecar = HarcDesktopClientCaptureSidecar(
                    capture: sidecar.capture,
                    transcript: transcript,
                    speakerEmbeddings: generated.speakerEmbeddings,
                    speakerProcessingStatus: .ready, localFinalization: sidecar.localFinalization,
                    persistedAt: sidecar.persistedAt,
                    sourceLocalCanonicalID: sidecar.sourceLocalCanonicalID
                )
                try HarcDesktopClientFiles.replaceSidecar(
                    sidecar,
                    at: candidate.sidecarURL
                )
                outcome.transcribed += 1
                await onLibraryChange()
            } catch {
                outcome.failed += 1
                outcome.issues.append(ClientRecoverSyncIssue(
                    id: "\(shortID):local:\(String(reflecting: type(of: error)))",
                    recording: shortID,
                    message: "The master remains protected, but local Library recovery did not finish: \(error.localizedDescription)"
                ))
            }
        }

        return outcome
    }

    /// Caller holds the per-master claim. A crash after replacing the sidecar
    /// leaves an exact completed artifact for ordinary row reconciliation.
    static func publishFinalization(
        _ candidate: HarcDesktopClientRecovery.LocalCandidate, transcript: SessionTranscript,
        embeddings: [SpeakerEmbeddingRow], retrySpeakers: Bool, store: RecordingStore, modelID: String
    ) async throws {
        let pending = try HarcDesktopClientRecovery.decodeSidecar(candidate.sidecarURL)
        let isPending = pending.pendingFinalization != nil && pending.transcript == nil
        let isSpeakerRetry = pending.pendingFinalization == nil && pending.speakerProcessingNeedsRetry && pending.pendingSpeakerProjection == nil
        guard pending.capture == candidate.sidecar.capture, pending.needsProtectedLibraryProjection,
              isPending || isSpeakerRetry,
              pending.pendingFinalization == candidate.sidecar.pendingFinalization,
              pending.speakerProcessingStatus == candidate.sidecar.speakerProcessingStatus,
              pending.transcript == candidate.sidecar.transcript else { throw HarcDesktopClientError.captureIdentityMismatch }
        var transcript = transcript
        transcript.audioPath = candidate.masterURL.path
        var previous: TranscriptWriter.GeneratedRevision?
        if var original = pending.transcript, original.manualEditAt == nil {
            original.audioPath = candidate.masterURL.path
            previous = try TranscriptWriter.GeneratedRevision(original)
        }
        let projectSpeakers = isSpeakerRetry && !retrySpeakers
        let complete = HarcDesktopClientCaptureSidecar(
            capture: pending.capture, transcript: transcript, speakerEmbeddings: embeddings,
            speakerProcessingStatus: (retrySpeakers || projectSpeakers) ? .retryNeeded : .ready, localFinalization: .completed,
            pendingSpeakerProjection: projectSpeakers ? .init(replacing: previous) : nil,
            persistedAt: pending.persistedAt, sourceLocalCanonicalID: pending.sourceLocalCanonicalID
        )
        try HarcDesktopClientFiles.replaceSidecar(complete, at: candidate.sidecarURL)
        _ = try await reconcilePersistedCapture(
            .init(masterURL: candidate.masterURL, sidecarURL: candidate.sidecarURL, sidecar: complete),
            store: store, currentModelID: modelID
        )
    }

    /// Mirror a capture whose protected master and sidecar are already
    /// durable. This is the fast path used directly by tray recording commit:
    /// it never waits for an archive scan or Host connectivity.
    static func reconcilePersistedCapture(
        _ candidate: HarcDesktopClientRecovery.LocalCandidate,
        store: RecordingStore,
        currentModelID: String
    ) async throws -> ClientCaptureLibraryResult {
        let sidecar = candidate.sidecar
        let capture = sidecar.capture
        if sidecar.pendingSpeakerProjection != nil {
            guard case .completed = sidecar.localFinalization, sidecar.speakerProcessingNeedsRetry,
                  sidecar.transcript != nil else { throw HarcDesktopClientError.finalizationIncomplete }
        }
        // A prior replacement may have reached rename but failed its barrier.
        // Reconciliation must complete it before projecting the derived result.
        if case .completed = sidecar.localFinalization {
            try DurableFileIO.synchronizeFileAndParent(at: candidate.sidecarURL)
        }
        var artifacts: (json: URL, markdown: URL)?
        var replacingText: String?
        var transcript = sidecar.transcript
        transcript?.audioPath = candidate.masterURL.path
        let rendered = transcript.map(persistedTranscriptText)
        if let transcript {
            if sidecar.needsProtectedLibraryProjection {
                let row = try await store.fetchByWavPath(candidate.masterURL.path)
                let existing = row?.transcriptText
                let previous = sidecar.pendingSpeakerProjection?.replacing
                let canReplace = existing.map { $0 == rendered || previous?.matches(text: $0) == true } ?? true
                if canReplace, try TranscriptWriter.reconcileClientSiblings(
                    transcript: transcript, nextTo: candidate.masterURL, replacing: previous, fillingAudioOnlyRow: existing == nil,
                    missingMarkdown: { text in row.map { OKFProjection.markdown(for: $0, transcript: text) } }
                ) {
                    artifacts = siblingURLs(for: candidate.masterURL)
                    replacingText = existing
                }
            } else {
                artifacts = try writeTranscript(transcript, nextTo: candidate.masterURL)
            }
        }
        var result = try await store.reconcileClientCapture(
            originID: capture.originRecordingID,
            canonicalPCMHash: capture.canonicalPCMSHA256,
            canonicalPCMFrames: capture.totalCanonicalFrames,
            masterURL: candidate.masterURL,
            startedAt: capture.captureStartedAt,
            endedAt: capture.captureEndedAt,
            transcriptText: artifacts == nil ? nil : rendered,
            transcriptJSONURL: artifacts?.json,
            transcriptMarkdownURL: artifacts?.markdown,
            sttModelID: artifacts == nil ? nil : currentModelID,
            transcribedAt: artifacts == nil ? nil : sidecar.persistedAt,
            discontinuities: capture.discontinuities,
            replacingGeneratedText: replacingText
        )
        // A metadata save between sibling publication and row adoption can
        // project the previous speaker text along with the new notes. Its
        // snapshot is serialized with the row write. Merge that last projection
        // without disturbing a transcript edited in the meantime.
        if let previous = sidecar.pendingSpeakerProjection?.replacing, let replacingText, let transcript,
           replacingText != result.recording.transcriptText,
           result.recording.transcriptText == rendered {
            _ = try TranscriptWriter.reconcileClientSiblings(
                transcript: transcript, nextTo: candidate.masterURL, replacing: previous
            )
        }
        // v0.14.9 and earlier mirrored SessionTranscript.joinedText into the
        // DB even though TranscriptWriter had produced a speaker-labeled
        // Markdown sibling. Repair only that exact untouched flat value. A
        // divergent DB transcript or a manually edited sidecar is user data
        // and must never be replaced automatically.
        if !sidecar.needsProtectedLibraryProjection, let transcript = sidecar.transcript,
           transcript.manualEditAt == nil {
            let rendered = persistedTranscriptText(transcript)
            if rendered != transcript.joinedText,
               result.recording.transcriptText == transcript.joinedText,
               let recordingID = result.recording.id {
                try await store.applyReprocessedTranscript(
                    recordingID: recordingID,
                    text: rendered,
                    modelID: currentModelID,
                    now: sidecar.persistedAt
                )
                if let refreshed = try await store.fetch(id: recordingID) {
                    result = ClientCaptureLibraryResult(
                        recording: refreshed,
                        inserted: result.inserted
                    )
                }
            }
        }
        try await persistEmbeddings(
            sidecar.speakerEmbeddings ?? [],
            recording: result.recording,
            store: store
        )
        if sidecar.pendingSpeakerProjection != nil {
            // A failed file write or DB commit leaves the recovered result
            // replayable. Publish readiness only after the Library is reconciled.
            if let artifacts {
                try DurableFileIO.synchronizeFileAndParent(at: artifacts.json)
                try DurableFileIO.synchronizeFileAndParent(at: artifacts.markdown)
            }
            try HarcDesktopClientFiles.replaceSidecar(sidecar.completingSpeakerProjection(), at: candidate.sidecarURL)
            try DurableFileIO.synchronizeFileAndParent(at: candidate.sidecarURL)
        }
        return result
    }

    @MainActor
    private static func completeExistingSourceIfNeeded(
        _ source: Recording,
        candidate: HarcDesktopClientRecovery.LocalCandidate,
        store: RecordingStore,
        currentModelID: String,
        transcribe: @MainActor (HarcDesktopClientRecovery.LocalCandidate) async throws
            -> HarcDesktopClientLocalTranscription,
        outcome: inout Outcome
    ) async throws {
        guard source.deletedAt == nil else { return }
        if let existing = candidate.sidecar.transcript,
           !candidate.sidecar.speakerProcessingNeedsRetry {
            let rendered = persistedTranscriptText(existing)
            let isRepairableLegacyFlatText = existing.manualEditAt == nil
                && source.transcriptText == existing.joinedText
                && rendered != existing.joinedText
            if source.transcriptText == nil || isRepairableLegacyFlatText,
               let id = source.id {
                try await store.applyReprocessedTranscript(
                    recordingID: id,
                    text: rendered,
                    modelID: currentModelID,
                    now: candidate.sidecar.persistedAt
                )
            }
            try await persistEmbeddings(
                candidate.sidecar.speakerEmbeddings ?? [],
                recording: source,
                store: store
            )
            outcome.transcriptReused += 1
            return
        }

        let generated = try await transcribe(candidate)
        guard let recordingID = source.id else {
            throw StoreError.invalidData(
                "The source local recording has no identifier"
            )
        }
        try await store.applyReprocessedTranscript(
            recordingID: recordingID,
            text: persistedTranscriptText(generated.transcript),
            modelID: currentModelID
        )
        try await persistEmbeddings(
            generated.speakerEmbeddings,
            recording: source,
            store: store
        )
        var transcript = generated.transcript
        transcript.audioPath = candidate.masterURL.path
        let updated = HarcDesktopClientCaptureSidecar(
            capture: candidate.sidecar.capture,
            transcript: transcript,
            speakerEmbeddings: generated.speakerEmbeddings,
            speakerProcessingStatus: .ready,
            persistedAt: candidate.sidecar.persistedAt,
            sourceLocalCanonicalID: candidate.sidecar.sourceLocalCanonicalID
        )
        try HarcDesktopClientFiles.replaceSidecar(
            updated,
            at: candidate.sidecarURL
        )
        outcome.transcribed += 1
    }

    private static func writeTranscript(
        _ source: SessionTranscript,
        nextTo masterURL: URL
    ) throws -> (json: URL, markdown: URL) {
        var transcript = source
        transcript.audioPath = masterURL.path
        try TranscriptWriter.writeSiblings(transcript: transcript, nextTo: masterURL)
        return siblingURLs(for: masterURL)
    }

    private static func siblingURLs(for masterURL: URL) -> (json: URL, markdown: URL) {
        let stem = masterURL.deletingPathExtension().lastPathComponent
        let parent = masterURL.deletingLastPathComponent()
        return (
            parent.appendingPathComponent("\(stem).json"),
            parent.appendingPathComponent("\(stem).md")
        )
    }

    /// Structured word/speaker timing is the source for generated display
    /// text. Once a user has edited joinedText, preserve that exact text: word
    /// offsets and diarization turns no longer describe its structure safely.
    private static func persistedTranscriptText(
        _ transcript: SessionTranscript
    ) -> String {
        guard transcript.manualEditAt == nil else { return transcript.joinedText }
        return TranscriptPlainTextRenderer.render(transcript)
    }

    private static func persistEmbeddings(
        _ embeddings: [SpeakerEmbeddingRow],
        recording: Recording,
        store: RecordingStore
    ) async throws {
        guard let recordingID = recording.id, !embeddings.isEmpty else {
            return
        }
        try await store.upsertSpeakerEmbeddings(
            recordingID: recordingID,
            rows: embeddings.map {
                RecordingStore.SpeakerEmbeddingRow(
                    recordingID: recordingID,
                    speakerIndex: $0.speakerIndex,
                    embedding: HarcStore.EmbeddingBlob.pack($0.vector),
                    segmentCount: $0.segmentCount,
                    totalMs: $0.totalMs,
                    embedderKind: $0.modelID
                )
            }
        )
    }
}
