import Foundation
import HarcDomain
import HarcClientStore
import HarcIdentity
import HarcProtocol
import XCTest
@testable import HarcMobile

final class HarcMobileRecordingDetailPresentationTests: XCTestCase {
    func testCopySnapshotReflectsOnlyAvailableSectionsAndKeepsLocalTranscript() throws {
        let snapshot = try XCTUnwrap(HarcMobilePromptCopy(title: "Interview", detail: nil,
            notes: "Draft note", localText: "Text on this phone"))
        XCTAssertEqual(snapshot.sections, "Title, Notes, On-device transcript")
        XCTAssertTrue(snapshot.text.contains("Draft note"))
        XCTAssertTrue(snapshot.text.contains("Text on this phone"))
        XCTAssertFalse(snapshot.text.contains("Summary"))
        XCTAssertNil(HarcMobilePromptCopy(title: "Interview", detail: nil, notes: " ", localText: nil))
    }

    func testDiscardOnlyDropsChangesSinceLastQueuedVersion() {
        var draft = HarcMobileRecordingTextDraft(text: "Original")
        draft.text = "Queued"
        draft.markQueued(submitted: draft.text, expectedServerText: draft.text, operationID: OperationID(UUID()))
        draft.text = "Later"
        draft.discardUnsavedChanges()
        XCTAssertEqual(draft.text, "Queued")
        XCTAssertTrue(draft.hasQueuedSubmission)
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testSpeakerChoicesUseOneBasedVoiceNamesAndPreserveWireIdentity() {
        let choices = HarcMobileSpeakerChoice.choices(
            in: "Speaker 1: First\nSpeaker 0: Invalid\nSpeaker 2: Second\nSpeaker 1: Again",
            excluding: [])
        XCTAssertEqual(choices.map(\.id), [0, 1])
        XCTAssertEqual(choices.map(\.example), ["First", "Second"])
        XCTAssertEqual(HarcMobileRecordingFormatting.speaker(0), "Speaker 1")
        XCTAssertEqual(HarcMobileRecordingFormatting.speaker(.max), "Speaker 4294967296")
    }

    @MainActor
    func testPinMutationReportsWhetherProtectedEditsAcceptedIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = HarcMobileRecordingReference.origin(
            try localRecording().originID
        )
        let edits = HarcMobileRecordingEdits(
            files: .init(root: root)
        )

        XCTAssertFalse(edits.setPinned(true, for: reference))
        XCTAssertFalse(edits.isPinned(reference))

        await edits.start(
            coordinator: RecordingEditHostFixture(),
            foreground: true
        )
        XCTAssertTrue(edits.setPinned(true, for: reference))
        XCTAssertTrue(edits.isPinned(reference))
        edits.setForeground(false)
    }

    func testPromotionRetainsOriginAndLocalPlayback() throws {
        let local = try localRecording()
        let reference = HarcMobileRecordingReference.origin(local.originID)
        XCTAssertNil(reference.resolve(local: [local], host: []).host)
        let host = try hostRecording(origin: local.originID)
        let resolved = reference.resolve(local: [local], host: [host])
        XCTAssertEqual(resolved.local, local)
        XCTAssertEqual(resolved.host, host)
        XCTAssertEqual(reference, .origin(local.originID))
    }

    func testUUIDCollisionAcrossDevicesNeverEnrichesOrUsesFallback() throws {
        let local = try localRecording()
        let foreign = try localRecording(deviceByte: 2)
        XCTAssertEqual(local.id, foreign.id)
        let host = try hostRecording(origin: foreign.originID)
        let reference = HarcMobileRecordingReference.origin(local.originID)
        XCTAssertNil(reference.resolve(local: [local], host: [host]).host)
        XCTAssertNil(reference.resolve(local: [], host: [], fallbackLocal: foreign).local)
        XCTAssertNil(HarcMobileRecordingReference.canonical(host.canonicalID)
            .resolve(local: [local], host: [host], fallbackLocal: local).local)
    }

    func testMatchingFallbackSurvivesInventoryRefresh() throws {
        let local = try localRecording()
        XCTAssertEqual(HarcMobileRecordingReference.origin(local.originID)
            .resolve(local: [], host: [], fallbackLocal: local).local, local)
    }

    func testCanonicalWithoutOriginDoesNotGuessLocalAudio() throws {
        let local = try localRecording()
        let host = try hostRecording(origin: nil)
        XCTAssertNil(HarcMobileRecordingReference.canonical(host.canonicalID)
            .resolve(local: [local], host: [host], fallbackLocal: local).local)
    }

    func testReadyDoesNotMeanSummaryExists() throws {
        for summary in [nil, "", "  \n"] as [String?] {
            let presentation = try presentation(state: .ready, summary: summary)
            XCTAssertNotNil(presentation.summaryPlaceholder)
            XCTAssertFalse(presentation.processingTitle.localizedCaseInsensitiveContains("summary"))
        }
        XCTAssertNil(try presentation(state: .ready, summary: "Actual summary").summaryPlaceholder)
    }

    func testCachedProcessingNeverClaimsLiveProgress() throws {
        for state in RecordingProcessingState.allCases {
            let result = try presentation(state: state, offline: true)
            XCTAssertTrue(result.processingTitle.hasPrefix("Last known:"))
            XCTAssertTrue(result.processingMessage.contains("Showing saved status"))
            XCTAssertNotNil(result.summaryPlaceholder)
        }
    }

    func testFailuresDoNotEraseIndependentAudioSafety() throws {
        for state in [RecordingProcessingState.degraded, .failedRecoverable] {
            let result = try presentation(state: state, transfer: .committed)
            XCTAssertEqual(result.localAudioMessage, "Saved on this iPhone")
            XCTAssertEqual(result.macAudioMessage, "Mac receipt verified")
            XCTAssertTrue(result.processingTitle.contains("needs"))
            XCTAssertNotNil(result.summaryPlaceholder)
        }
    }

    func testPendingAndProjectingNeverClaimSummaryGeneration() throws {
        for state in [RecordingProcessingState.pending, .transcribing, .projecting] {
            let result = try presentation(state: state)
            XCTAssertFalse(result.processingMessage.contains("summary"))
            XCTAssertNotNil(result.summaryPlaceholder)
        }
    }

    func testLocalOnlyPairingOfflineAndSecurityStates() throws {
        let local = try localRecording()
        let unpaired = HarcMobileRecordingDetailPresentation.make(
            recording: .init(local: local, host: nil), hostHealth: .unpaired,
            libraryIsOffline: true, summary: nil)
        XCTAssertTrue(unpaired.processingMessage.contains("Pair with your Mac"))
        XCTAssertEqual(unpaired.localAudioMessage, "Saved on this iPhone")
        let offline = HarcMobileRecordingDetailPresentation.make(
            recording: .init(local: local, host: nil),
            hostHealth: .unavailable(lastAttemptedAt: .distantPast),
            libraryIsOffline: true, summary: nil)
        XCTAssertTrue(offline.processingMessage.contains("Reconnect"))
        let blocked = HarcMobileRecordingDetailPresentation.make(
            recording: .init(local: try localRecording(transfer: .securityBlocked), host: nil),
            hostHealth: .unpaired, libraryIsOffline: true, summary: nil)
        XCTAssertEqual(blocked.processingTitle, "Connection needs attention")
        XCTAssertTrue(blocked.macAudioMessage.contains("blocked"))
    }

    @MainActor
    func testAutoOpenOnlySavedInRecordTabAndNewRecordingWaitsForStop() {
        let id = UUID()
        XCTAssertEqual(HarcMobilePostRecordingDecision.autoOpenSavedRecording(
            state: .saved(recordingUUID: id), isRecordTab: true), id)
        XCTAssertNil(HarcMobilePostRecordingDecision.autoOpenSavedRecording(
            state: .saved(recordingUUID: id), isRecordTab: false))
        for state in [HarcMobileCaptureCoordinator.State.stopping,
                      .recording(startedAt: .distantPast), .starting, .requestingPermission] {
            XCTAssertFalse(HarcMobilePostRecordingDecision.canStartNewRecording(state: state))
            XCTAssertNil(HarcMobilePostRecordingDecision.autoOpenSavedRecording(state: state, isRecordTab: true))
        }
        XCTAssertEqual(HarcMobilePostRecordingDecision.autoOpenSavedRecording(
            state: .storageExhausted(recordingUUID: id), isRecordTab: true), id)
        XCTAssertTrue(HarcMobilePostRecordingDecision.canStartNewRecording(state: .saved(recordingUUID: id)))
    }

    func testPartialRecordingCarriesStorageWarning() throws {
        let result = HarcMobileRecordingDetailPresentation.make(
            recording: .init(local: try localRecording(), host: nil),
            hostHealth: .unpaired, libraryIsOffline: true, summary: nil, partialRecording: true)
        XCTAssertTrue(result.warning?.contains("Only the audio captured") == true)
    }

    func testDirtyDraftRefreshPreservesTextAndOriginalRevision() throws {
        let original = try hostRecording(origin: nil)
        let refreshed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "My unsaved edit"
        draft.receive(text: "Changed on Mac", summary: refreshed)
        XCTAssertEqual(draft.text, "My unsaved edit")
        XCTAssertEqual(draft.baselineText, "Original")
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertTrue(draft.isDirty)
    }

    func testCleanDraftRefreshAdoptsTextAndRevision() throws {
        let original = try hostRecording(origin: nil)
        let refreshed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.receive(text: "Changed on Mac", summary: refreshed)
        XCTAssertEqual(draft.text, "Changed on Mac")
        XCTAssertEqual(draft.baselineText, "Changed on Mac")
        XCTAssertEqual(draft.baselineSummary, refreshed)
        XCTAssertFalse(draft.isDirty)
    }

    func testSuccessfulSaveAcceptsServerNormalizationWhenTextUnchanged() throws {
        let original = try hostRecording(origin: nil)
        let saved = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "  Submitted  "
        XCTAssertTrue(draft.acceptSaved(submitted: "  Submitted  ", summary: saved, serverText: "Submitted", expectedServerText: "Submitted"))
        XCTAssertEqual(draft.text, "Submitted")
        XCTAssertEqual(draft.baselineText, "Submitted")
        XCTAssertEqual(draft.baselineSummary, saved)
        XCTAssertFalse(draft.isDirty)
    }

    func testSuccessfulSavePreservesNewTypingAndAdvancesConfirmedBaseline() throws {
        let original = try hostRecording(origin: nil)
        let saved = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Submitted"
        let submitted = draft.text
        draft.text = "Typed while saving"
        XCTAssertFalse(draft.acceptSaved(submitted: submitted, summary: saved, serverText: "Submitted"))
        draft.receive(text: "Submitted", summary: saved)
        XCTAssertEqual(draft.text, "Typed while saving")
        XCTAssertEqual(draft.baselineText, "Submitted")
        XCTAssertEqual(draft.baselineSummary, saved)
        XCTAssertTrue(draft.isDirty)
    }

    func testQueuedDraftHasNoUnsavedChangesAndConfirmationAdvancesBaseline() throws {
        let original = try hostRecording(origin: nil)
        let confirmed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued"
        draft.markQueued(submitted: "Queued")
        XCTAssertTrue(draft.hasQueuedSubmission)
        XCTAssertTrue(draft.isDirty)
        XCTAssertFalse(draft.hasUnsavedChanges)
        XCTAssertEqual(draft.baselineSummary, original)
        draft.receive(text: "Queued", summary: confirmed)
        XCTAssertEqual(draft.text, "Queued")
        XCTAssertEqual(draft.baselineText, "Queued")
        XCTAssertEqual(draft.baselineSummary, confirmed)
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testQueuedConfirmationPreservesFurtherTypingAgainstConfirmedRevision() throws {
        let original = try hostRecording(origin: nil)
        let confirmed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued"
        draft.markQueued(submitted: "Queued")
        XCTAssertTrue(draft.hasQueuedSubmission)
        draft.text = "Further typing"
        XCTAssertTrue(draft.hasUnsavedChanges)
        draft.receive(text: "Queued", summary: confirmed)
        XCTAssertEqual(draft.text, "Further typing")
        XCTAssertEqual(draft.baselineText, "Queued")
        XCTAssertEqual(draft.baselineSummary, confirmed)
        XCTAssertTrue(draft.hasUnsavedChanges)
        draft.text = "Queued"
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testQueuedDraftDoesNotAcceptDifferentRemoteValue() throws {
        let original = try hostRecording(origin: nil)
        let unrelated = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued"
        draft.markQueued(submitted: "Queued")
        XCTAssertTrue(draft.hasQueuedSubmission)
        draft.receive(text: "Mac edit", summary: unrelated)
        XCTAssertEqual(draft.text, "Queued")
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertEqual(draft.baselineText, "Original")
        XCTAssertFalse(draft.hasUnsavedChanges)
        // Reverting locally is another edit relative to the persisted queue.
        draft.text = "Original"
        draft.receive(text: "Mac edit", summary: unrelated)
        XCTAssertEqual(draft.text, "Original")
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertTrue(draft.hasUnsavedChanges)
    }

    func testQueuedCanonicalTagsReconcileWithoutDiscardWarning() throws {
        let original = try hostRecording(origin: nil)
        let confirmed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = " zeta, alpha, zeta,  "
        draft.markQueued(submitted: draft.text, expectedServerText: "alpha, zeta")
        XCTAssertFalse(draft.hasUnsavedChanges)
        draft.receive(text: "alpha, zeta", summary: confirmed)
        XCTAssertEqual(draft.text, "alpha, zeta")
        XCTAssertEqual(draft.baselineSummary, confirmed)
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testQueuedWhitespaceClearingReconcilesNilServerRepresentation() throws {
        let original = try hostRecording(origin: nil)
        let confirmed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "  \n"
        draft.markQueued(submitted: draft.text, expectedServerText: "")
        XCTAssertFalse(draft.hasUnsavedChanges)
        draft.receive(text: "", summary: confirmed)
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.baselineText, "")
        XCTAssertEqual(draft.baselineSummary, confirmed)
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testNormalizedQueueConfirmationKeepsNewerTypingAndRejectsUnrelatedText() throws {
        let original = try hostRecording(origin: nil)
        let confirmed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "zeta,alpha"
        draft.markQueued(submitted: draft.text, expectedServerText: "alpha, zeta")
        draft.text = "zeta,alpha,beta"
        draft.receive(text: "Something else", summary: confirmed)
        XCTAssertEqual(draft.baselineSummary, original)
        draft.receive(text: "alpha, zeta", summary: confirmed)
        XCTAssertEqual(draft.text, "zeta,alpha,beta")
        XCTAssertEqual(draft.baselineText, "alpha, zeta")
        XCTAssertEqual(draft.baselineSummary, confirmed)
        XCTAssertTrue(draft.hasUnsavedChanges)
    }

    func testExplicitHostAcceptanceClearsOlderQueuedConflict() throws {
        let original = try hostRecording(origin: nil)
        let accepted = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued A"
        draft.markQueued(submitted: draft.text)
        draft.text = "Typed B"
        XCTAssertTrue(draft.acceptHostValue(submittedEditorText: "Typed B", summary: accepted,
                                            serverText: "Mac C"))
        XCTAssertEqual(draft.text, "Mac C")
        XCTAssertEqual(draft.baselineText, "Mac C")
        XCTAssertEqual(draft.baselineSummary, accepted)
        XCTAssertFalse(draft.hasUnsavedChanges)
        let newer = try revisedSummary(accepted)
        draft.receive(text: "Mac D", summary: newer)
        XCTAssertEqual(draft.text, "Mac D")
        XCTAssertEqual(draft.baselineSummary, newer)
    }

    func testExplicitHostAcceptancePreservesTypingAfterTapAndClearsQueue() throws {
        let original = try hostRecording(origin: nil)
        let accepted = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued A"
        draft.markQueued(submitted: draft.text)
        draft.text = "Typed B"
        let textAtTap = draft.text
        draft.text = "Typed after tap"
        XCTAssertFalse(draft.acceptHostValue(submittedEditorText: textAtTap, summary: accepted,
                                             serverText: "Mac C"))
        XCTAssertEqual(draft.text, "Typed after tap")
        XCTAssertEqual(draft.baselineText, "Mac C")
        XCTAssertEqual(draft.baselineSummary, accepted)
        XCTAssertTrue(draft.hasUnsavedChanges)
        draft.text = "Queued A"
        XCTAssertTrue(draft.hasUnsavedChanges, "The discarded queue must no longer count as persisted text")
        draft.text = "Mac C"
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    func testAppliedSaveFetchOfLaterRemoteEditDoesNotRebaseOrClearQueue() throws {
        let original = try hostRecording(origin: nil)
        let laterRemote = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "zeta,alpha"
        draft.markQueued(submitted: draft.text, expectedServerText: "alpha, zeta")
        let beforeFetch = draft
        XCTAssertFalse(draft.acceptSaved(submitted: "zeta,alpha", summary: laterRemote,
                                         serverText: "Another client edit", expectedServerText: "alpha, zeta"))
        XCTAssertEqual(draft, beforeFetch)
        draft.text = "New typing during fetch"
        let beforeSecondFetch = draft
        XCTAssertFalse(draft.acceptSaved(submitted: "zeta,alpha", summary: laterRemote,
                                         serverText: "Another client edit", expectedServerText: "alpha, zeta"))
        XCTAssertEqual(draft, beforeSecondFetch)
    }

    func testAppliedSaveDefaultExpectedValueRejectsUnrelatedRemoteText() throws {
        let original = try hostRecording(origin: nil)
        let laterRemote = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Submitted"
        let beforeFetch = draft
        XCTAssertFalse(draft.acceptSaved(submitted: "Submitted", summary: laterRemote, serverText: "Later edit"))
        XCTAssertEqual(draft, beforeFetch)
    }

    func testQueuedSpeakerRemovalReconcilesMissingLabelAndFutureReplacement() throws {
        let original = try hostRecording(origin: nil)
        let removed = try revisedSummary(original)
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Old name", summary: original)
        draft.markQueued(submitted: draft.text, expectedServerText: "")
        XCTAssertTrue(draft.hasQueuedSubmission)
        draft.receive(text: "", summary: removed)
        XCTAssertFalse(draft.hasQueuedSubmission)
        XCTAssertFalse(draft.hasUnsavedChanges)
        let replaced = try revisedSummary(removed)
        draft.receive(text: "Replacement", summary: replaced)
        XCTAssertEqual(draft.text, "Replacement")
        XCTAssertEqual(draft.baselineSummary, replaced)
    }

    func testSettledQueuedOperationReleasesSaveWithoutAdoptingLaterRemoteEdit() throws {
        let original = try hostRecording(origin: nil)
        let remote = try revisedSummary(original)
        let operation = OperationID(UUID())
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued A"
        draft.markQueued(submitted: draft.text, operationID: operation)
        draft.text = "Further typing"
        draft.receive(text: "Later remote D", summary: remote)
        draft.reconcilePendingOperations([])
        XCTAssertNil(draft.queuedOperationID)
        XCTAssertFalse(draft.hasQueuedSubmission)
        XCTAssertEqual(draft.text, "Further typing")
        XCTAssertEqual(draft.baselineText, "Original")
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertTrue(draft.hasUnsavedChanges)
        draft.receive(text: "Later remote D", summary: remote)
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertEqual(draft.text, "Further typing")
    }

    func testPendingOperationIdentityRetainsQueueUntilExactOperationSettles() throws {
        let original = try hostRecording(origin: nil)
        let remote = try revisedSummary(original)
        let operation = OperationID(UUID())
        let unrelated = OperationID(UUID())
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued A"
        draft.markQueued(submitted: draft.text, operationID: operation)
        let queued = draft
        draft.receive(text: "Remote D", summary: remote)
        draft.reconcilePendingOperations([operation, unrelated])
        XCTAssertEqual(draft, queued)
        XCTAssertEqual(draft.queuedOperationID, operation)
        XCTAssertTrue(draft.hasQueuedSubmission)
        XCTAssertFalse(draft.hasUnsavedChanges)
        draft.reconcilePendingOperations([unrelated])
        XCTAssertFalse(draft.hasQueuedSubmission)
        XCTAssertNil(draft.queuedOperationID)
        XCTAssertEqual(draft.baselineSummary, original)
        XCTAssertTrue(draft.hasUnsavedChanges)
    }

    func testMatchingRemoteTextCannotAcknowledgeStillPendingOperation() throws {
        let original = try hostRecording(origin: nil)
        let remote = try revisedSummary(original)
        let operation = OperationID(UUID())
        var draft = HarcMobileRecordingTextDraft()
        draft.receive(text: "Original", summary: original)
        draft.text = "Queued"
        draft.markQueued(submitted: "Queued", operationID: operation)
        draft.receive(text: "Queued", summary: remote, pendingOperations: [operation])
        XCTAssertTrue(draft.hasQueuedSubmission)
        XCTAssertEqual(draft.baselineSummary, original)
        draft.receive(text: "Queued", summary: remote, pendingOperations: nil)
        XCTAssertTrue(draft.hasQueuedSubmission, "A cache read failure cannot acknowledge an operation")
        draft.receive(text: "Queued", summary: remote, pendingOperations: [])
        XCTAssertFalse(draft.hasQueuedSubmission)
        XCTAssertEqual(draft.baselineSummary, remote)
        XCTAssertFalse(draft.hasUnsavedChanges)
    }

    @MainActor
    func testNotesAutosaveBeforeHostAndSurviveRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = HarcMobileRecordingEditFiles(root: root)
        let reference = HarcMobileRecordingReference.origin(try localRecording().originID)
        let host = RecordingEditHostFixture()
        let edits = HarcMobileRecordingEdits(files: files)
        await edits.start(coordinator: host, foreground: true)
        edits.editNotes("First thought", for: reference)
        edits.editNotes("First thought plus the next step", for: reference)
        try await waitUntil { !edits.hasUnpersistedText(reference) }
        XCTAssertEqual(edits.status(for: reference), .waitingForMac)
        edits.setPinned(true, for: reference)
        try await waitUntil { !edits.hasUnpersistedText(reference) }
        edits.setForeground(false)
        let relaunched = HarcMobileRecordingEdits(files: files)
        await relaunched.start(coordinator: host, foreground: true)
        XCTAssertEqual(relaunched.text(for: reference), "First thought plus the next step")
        XCTAssertTrue(relaunched.isPinned(reference))
        XCTAssertEqual(host.submissions.count, 0)
        relaunched.setForeground(false)
    }

    @MainActor
    func testNewerTypingSurvivesQueuedNotesAndRelaunchThenSyncs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = HarcMobileRecordingEditFiles(root: root)
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        let edits = HarcMobileRecordingEdits(files: files)
        await edits.start(coordinator: host, foreground: true)
        edits.editNotes("Queued version", for: reference)
        try await waitUntil { host.submissions.count == 1 }
        edits.editNotes("Newest typing while Mac is offline", for: reference)
        try await waitUntil { !edits.hasUnpersistedText(reference) }
        edits.setForeground(false)
        let relaunched = HarcMobileRecordingEdits(files: files)
        await relaunched.start(coordinator: host, foreground: true)
        XCTAssertEqual(relaunched.text(for: reference), "Newest typing while Mac is offline")
        XCTAssertTrue(relaunched.entries[reference]?.notes.hasQueuedSubmission == true)
        try host.completeQueuedNotes()
        host.applyImmediately = true
        // Let the already scheduled cycle read the settled operation.
        try await waitUntil { host.submissions.count == 2 }
        try await waitUntil { relaunched.status(for: reference) == .synced }
        XCTAssertEqual(host.notes, "Newest typing while Mac is offline")
        XCTAssertEqual(relaunched.text(for: reference), host.notes)
        relaunched.setForeground(false)
    }

    @MainActor
    func testAutosaveKeepsBothVersionsWhenMacNotesChanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        edits.editNotes("Phone notes before sync", for: reference)
        host.notes = "1\n2\n3\n4\n5\n6\nDifferent notes on Mac"
        try await waitUntil { edits.status(for: reference) == .conflict }
        let action = try XCTUnwrap(RecordingNoteAction.parse("- [ ] Call at 10:15").first)
        XCTAssertEqual(edits.addAction(action, for: reference, expectedBinding: host.binding), .unavailable)
        XCTAssertEqual(edits.text(for: reference), "Phone notes before sync")
        XCTAssertTrue(host.submissions.isEmpty)
        XCTAssertEqual(edits.macNotesForConflict(reference), host.notes)
        XCTAssertTrue(edits.resolveNotes(reference, useMac: false))
        XCTAssertFalse(edits.resolveNotes(reference, useMac: true))
        host.applyImmediately = true
        try await waitUntil { host.notes == "Phone notes before sync" }
        try await waitUntil { edits.status(for: reference) == .synced }
        XCTAssertEqual(edits.addAction(action, for: reference, expectedBinding: host.binding), .added)
        XCTAssertEqual(edits.addAction(action, for: reference, expectedBinding: host.binding), .unavailable)
        try await waitUntil { host.notes == "Phone notes before sync\n- [ ] Call at 10:15" }
        try await waitUntil { edits.status(for: reference) == .synced }
        // Clearing notes is also an autosaved edit, not a missing value.
        edits.editNotes("   \n", for: reference)
        try await waitUntil { host.notes.isEmpty }
        try await waitUntil { edits.text(for: reference).isEmpty }
        edits.setForeground(false)
    }

    @MainActor
    func testNotesDoNotAutomaticallyFollowAnotherHostAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        edits.observe(try .init(summary: summary), reference: reference, expectedBinding: try host.recordingEditBinding())
        edits.editNotes("Notes for original adopted Mac", for: reference)
        let previousBinding = host.binding
        host.binding = "different-authority"
        let action = try XCTUnwrap(RecordingNoteAction.parse("- [ ] Follow up").first)
        XCTAssertEqual(edits.addAction(action, for: reference, expectedBinding: previousBinding), .unavailable)
        try await waitUntil { edits.status(for: reference) == .differentMac }
        XCTAssertEqual(edits.addAction(action, for: reference, expectedBinding: host.binding), .unavailable)
        XCTAssertTrue(host.submissions.isEmpty)
        XCTAssertEqual(edits.text(for: reference), "Notes for original adopted Mac")
        edits.setForeground(false)
    }

    @MainActor
    func testFailedPhoneWriteNeverClaimsSavedAndCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = HarcMobileRecordingReference.origin(try localRecording().originID)
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: RecordingEditHostFixture(), foreground: true)
        // A regular file occupies the directory, inducing a real persistence failure.
        try Data("occupied".utf8).write(to: root)
        edits.editNotes("Keep this text", for: reference)
        try await waitUntil { edits.status(for: reference) == .saveFailed }
        XCTAssertTrue(edits.hasUnpersistedText(reference))
        XCTAssertEqual(edits.text(for: reference), "Keep this text")
        try FileManager.default.removeItem(at: root)
        edits.retrySaving()
        try await waitUntil { !edits.hasUnpersistedText(reference) }
        XCTAssertEqual(edits.status(for: reference), .waitingForMac)
        edits.setForeground(false)
    }

    @MainActor
    func testNotesAndPinBothSyncAfterLocalRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = HarcMobileRecordingEditFiles(root: root)
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let entryHost = RecordingEditHostFixture()
        let local = HarcMobileRecordingEdits(files: files)
        await local.start(coordinator: entryHost, foreground: true)
        local.editNotes("Budget review next steps", for: reference)
        local.setPinned(true, for: reference)
        await local.flushNotes()
        local.setForeground(false)
        let host = RecordingEditHostFixture(summary: summary)
        host.applyImmediately = true
        let restored = HarcMobileRecordingEdits(files: files)
        await restored.start(coordinator: host, foreground: true)
        try await waitUntil { host.notes == "Budget review next steps" && host.recordings.first?.pinned == true }
        try await waitUntil { restored.status(for: reference) == .synced }
        XCTAssertEqual(host.submissions.count, 1)
        XCTAssertEqual(host.pinValues, [true])
        restored.setForeground(false)
    }

    @MainActor
    func testPinWaitsForQueuedNotesRevisionBeforeSending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        edits.editNotes("Queued notes", for: reference)
        try await waitUntil { host.submissions.count == 1 }
        edits.setPinned(true, for: reference)
        await edits.flushNotes()
        // Exercise the autosave controller's delayed next cycle while the exact
        // notes operation is outstanding. Local pinning remains immediate.
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(edits.isPinned(reference))
        XCTAssertTrue(host.pinValues.isEmpty, "Pin must use the revision after queued notes settle")
        try host.completeQueuedNotes()
        host.applyImmediately = true
        edits.synchronize()
        try await waitUntil { host.pinValues == [true] && host.recordings.first?.pinned == true }
        try await waitUntil { edits.status(for: reference) == .synced }
        edits.setForeground(false)
    }

    @MainActor
    func testPinAcknowledgementKeepsPhoneOverrideUntilLibraryCacheCatchesUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = HarcMobileRecordingEditFiles(root: root)
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        host.applyImmediately = true; host.hidePinFromCache = true
        let edits = HarcMobileRecordingEdits(files: files)
        await edits.start(coordinator: host, foreground: true)
        edits.setPinned(true, for: reference)
        try await waitUntil { host.pinValues == [true] }
        await edits.flushNotes()
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(try XCTUnwrap(host.recordings.first).pinned)
        XCTAssertTrue(edits.isPinned(reference, hostValue: false))
        XCTAssertTrue(edits.entries[reference]?.pinPending == true)
        edits.setForeground(false)
        let restored = HarcMobileRecordingEdits(files: files)
        await restored.start(coordinator: host, foreground: true)
        XCTAssertTrue(restored.isPinned(reference, hostValue: false))
        host.revealServerSnapshot()
        restored.synchronize()
        try await waitUntil { restored.entries[reference]?.pinPending == false }
        XCTAssertTrue(restored.isPinned(reference, hostValue: try XCTUnwrap(host.recordings.first).pinned))
        XCTAssertEqual(host.pinValues, [true])
        restored.setForeground(false)
    }

    @MainActor
    func testSettledPinDoesNotOverwriteLaterMacChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        host.applyImmediately = true; host.hidePinFromCache = true
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        edits.setPinned(true, for: reference)
        try await waitUntil { host.pinValues == [true] }
        try await Task.sleep(for: .seconds(2))
        try host.editPinOnMac(false)
        edits.synchronize()
        try await waitUntil { edits.entries[reference]?.pinPending == false }
        XCTAssertEqual(host.pinValues, [true], "An old acknowledged intent must not be signed again")
        XCTAssertFalse(edits.isPinned(reference, hostValue: false))
        edits.setForeground(false)
    }

    @MainActor
    func testLateDetailCannotBindPhoneNotesToAnotherHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let summary = try hostRecording(origin: localRecording().originID)
        let reference = HarcMobileRecordingReference.origin(try XCTUnwrap(summary.originID))
        let host = RecordingEditHostFixture(summary: summary)
        host.changesAuthorityDuringRead = true
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        edits.editNotes("Keep these notes on this iPhone", for: reference)
        try await waitUntil { host.detailReadCount > 0 }
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(edits.entries[reference]?.binding)
        XCTAssertTrue(host.submissions.isEmpty)
        XCTAssertEqual(edits.text(for: reference), "Keep these notes on this iPhone")
        edits.setForeground(false)
    }

    @MainActor
    func testForeignRecordingDetailCannotPopulatePhoneNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let reference = HarcMobileRecordingReference.origin(try localRecording().originID)
        let foreign = try hostRecording(origin: localRecording(deviceByte: 2).originID)
        let host = RecordingEditHostFixture()
        let edits = HarcMobileRecordingEdits(files: .init(root: root))
        await edits.start(coordinator: host, foreground: true)
        XCTAssertFalse(edits.observe(try .init(summary: foreign, notesMarkdown: "Other recording"),
            reference: reference, expectedBinding: try host.recordingEditBinding()))
        XCTAssertNil(edits.entries[reference])
        XCTAssertEqual(edits.text(for: reference), "")
        edits.setForeground(false)
    }

    func testRetainedMetadataCannotRouteToAnotherAuthorityOfSameLibrary() throws {
        let key = SoftwareP256SigningKey()
        let authority = SoftwareP256SigningKey().publicKey.hostAuthorityID
        let library = LibraryID(UUID())
        let operation = OperationID(UUID())
        let canonical = CanonicalRecordingID(UUID())
        let grant = GrantID(UUID())
        let issuedAt = TransportTrustFixtures.nowMilliseconds
        let expiresAt = issuedAt + HarcProtocolLimits.initialCommandLifetimeMilliseconds
        var payload = Harc_V1_MetadataMutationV1()
        payload.protocol = HarcProtocolVersion.v1.protobufV1()
        payload.libraryID = Harc_V1_LibraryIDV1(library)
        payload.hostAuthorityID = Harc_V1_HostAuthorityIDV1(authority)
        payload.requestingDeviceID = Harc_V1_DeviceIDV1(key.publicKey.deviceID)
        payload.grantID = Harc_V1_GrantIDV1(grant)
        payload.grantEpoch = 1
        payload.operationID = Harc_V1_OperationIDV1(operation)
        payload.issuedAtUnixMs = issuedAt; payload.expiresAtUnixMs = expiresAt
        payload.canonicalRecordingID = Harc_V1_CanonicalRecordingIDV1(canonical)
        payload.expectedRevision = EntityRevision.initial.rawValue
        var notes = Harc_V1_SetNotesMarkdownMutationV1(); notes.markdown = "Synthetic protected notes"
        payload.mutation = .setNotesMarkdown(notes)
        let bytes = try payload.serializedData()
        let envelope = try HarcSignedEnvelopeV1(messageType: .metadataMutation, protocolVersion: .v1,
            libraryID: library, hostAuthorityID: authority, signerDeviceID: key.publicKey.deviceID,
            grantID: grant.rawValue, grantEpoch: 1, operationID: operation.rawValue,
            issuedAtUnixMilliseconds: issuedAt, expiresAtUnixMilliseconds: expiresAt,
            payloadType: .metadataMutation, expectedRevision: EntityRevision.initial.rawValue,
            payloadSHA256: HarcSignedEnvelopeV1.payloadDigest(bytes))
        let signed = try HarcSignedObjectV1.sign(header: envelope, exactPayloadBytes: bytes, using: key)
        let queued = try OfflineMetadataMutation(operationID: operation, libraryID: library,
            canonicalRecordingID: canonical, expectedRevision: .initial, kind: .setNotes,
            exactPayload: signed.exactFramedBytes,
            createdAt: Date(timeIntervalSince1970: Double(issuedAt) / 1_000))
        XCTAssertTrue(try HarcMobileSignedMetadataMutation.matchesDestination(queued,
            libraryID: library, hostAuthorityID: authority, devicePublicKey: key.publicKey))
        XCTAssertFalse(try HarcMobileSignedMetadataMutation.matchesDestination(queued,
            libraryID: library, hostAuthorityID: SoftwareP256SigningKey().publicKey.hostAuthorityID,
            devicePublicKey: key.publicKey))
        XCTAssertFalse(try HarcMobileSignedMetadataMutation.matchesDestination(queued,
            libraryID: LibraryID(UUID()), hostAuthorityID: authority, devicePublicKey: key.publicKey))
        XCTAssertThrowsError(try HarcMobileSignedMetadataMutation.matchesDestination(queued,
            libraryID: library, hostAuthorityID: authority, devicePublicKey: SoftwareP256SigningKey().publicKey))
    }

    func testNotesFilesRejectSymlinkedDirectoryWithoutChangingTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let sentinel = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        let link = root.appendingPathComponent("notes")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let files = HarcMobileRecordingEditFiles(root: link)
        let reference = HarcMobileRecordingReference.origin(try localRecording().originID)
        do { try await files.save(.init(reference: reference)); XCTFail("A symlink is not a notes directory") }
        catch { XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8)) }
        do { _ = try await files.loadAll(); XCTFail("A symlink cannot supply restored notes") }
        catch { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["keep.txt"]) }
    }

    @MainActor
    private func waitUntil(file: StaticString = #filePath, line: UInt = #line,
                           _ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), "Expected autosave state did not settle", file: file, line: line)
    }

    private func revisedSummary(_ original: LibraryRecordingSummary) throws -> LibraryRecordingSummary {
        try .init(canonicalID: original.canonicalID, originID: original.originID,
                  revision: original.revision.next(), startedAt: original.startedAt,
                  processing: original.processing)
    }

    private func presentation(
        state: RecordingProcessingState,
        offline: Bool = false,
        summary: String? = nil,
        transfer: HarcMobileLocalRecording.TransferState = .localOnly
    ) throws -> HarcMobileRecordingDetailPresentation {
        let local = try localRecording(transfer: transfer)
        return .make(recording: .init(local: local, host: try hostRecording(origin: local.originID, state: state)),
                     hostHealth: .connected(lastVerifiedAt: .distantPast),
                     libraryIsOffline: offline, summary: summary)
    }

    private func localRecording(
        deviceByte: UInt8 = 1,
        transfer: HarcMobileLocalRecording.TransferState = .localOnly
    ) throws -> HarcMobileLocalRecording {
        let origin = OriginRecordingID(deviceID: try DeviceID(Data(repeating: deviceByte, count: 32)),
            recordingUUID: UUID(uuidString: "11111111-2222-4333-8444-000000000001")!)
        return .init(id: origin.recordingUUID, originID: origin, startedAt: .distantPast,
                     duration: 60, masterFileURL: URL(fileURLWithPath: "/tmp/detail-test.caf"),
                     transferState: transfer, discontinuities: [])
    }

    private func hostRecording(
        origin: OriginRecordingID?, state: RecordingProcessingState = .ready
    ) throws -> LibraryRecordingSummary {
        try .init(canonicalID: CanonicalRecordingID(UUID()), originID: origin, revision: .initial,
                  startedAt: .distantPast, processing: ProcessingDescriptor(state: state))
    }
}

@MainActor
private final class RecordingEditHostFixture: HarcMobileRecordingEditSyncing {
    var recordings: [LibraryRecordingSummary]
    var conflicts: [VisibleLibraryConflict] = []
    var binding = "fixture-original-authority"
    var notes = ""
    var serverSummary: LibraryRecordingSummary?
    var hidePinFromCache = false
    var changesAuthorityDuringRead = false
    var detailReadCount = 0
    var applyImmediately = false
    var submissions: [String] = []
    var pinValues: [Bool] = []
    var pending = Set<OperationID>()
    var pendingKinds: [OperationID: OfflineMetadataMutationKind] = [:]
    init(summary: LibraryRecordingSummary? = nil) { recordings = summary.map { [$0] } ?? [] }
    func recordingEditBinding() throws -> String { binding }
    func pendingMetadataOperationIDs() throws -> Set<OperationID> { pending }
    func hasPendingEdit(summary: LibraryRecordingSummary, kind: OfflineMetadataMutationKind) throws -> Bool {
        pendingKinds.values.contains(kind)
    }
    func recordingDetail(canonicalID: CanonicalRecordingID) async throws -> LibraryRecordingDetail {
        detailReadCount += 1
        let detail = try LibraryRecordingDetail(summary: XCTUnwrap(serverSummary ?? recordings.first), notesMarkdown: notes)
        if changesAuthorityDuringRead { binding += "-changed" }
        return detail
    }
    func mutationKind(for conflict: VisibleLibraryConflict) throws -> OfflineMetadataMutationKind? { .setNotes }
    func acceptHostValue(for conflict: VisibleLibraryConflict) throws {}
    func submitMetadataMutationWithOperationID(summary: LibraryRecordingSummary,
        mutation: HarcMobileMetadataMutation, expectedBinding: String?,
        onQueued: (@MainActor (OperationID) async throws -> Void)?) async throws -> HarcMobileLibraryCoordinator.MetadataSubmission {
        guard expectedBinding == binding else { throw CocoaError(.fileReadNoPermission) }
        let op = OperationID(UUID())
        pending.insert(op)
        pendingKinds[op] = mutation.queueKind
        try await onQueued?(op)
        if case .setNotesMarkdown(let text) = mutation { submissions.append(text ?? "") }
        if case .setPinned(let value) = mutation { pinValues.append(value) }
        if applyImmediately { try completeQueuedNotes() }
        return .init(outcome: applyImmediately ? .applied : .queuedOffline, operationID: op)
    }
    func completeQueuedNotes() throws {
        notes = submissions.last ?? ""
        pending.removeAll()
        pendingKinds.removeAll()
        if let summary = serverSummary ?? recordings.first {
            serverSummary = try .init(canonicalID: summary.canonicalID, originID: summary.originID,
                revision: summary.revision.next(), startedAt: summary.startedAt,
                pinned: pinValues.last ?? summary.pinned, processing: summary.processing)
            if !hidePinFromCache || pinValues.isEmpty { revealServerSnapshot() }
        }
    }
    func revealServerSnapshot() {
        if let serverSummary { recordings = [serverSummary] }
    }
    func editPinOnMac(_ pinned: Bool) throws {
        let summary = try XCTUnwrap(serverSummary ?? recordings.first)
        serverSummary = try .init(canonicalID: summary.canonicalID, originID: summary.originID,
            revision: summary.revision.next(), startedAt: summary.startedAt,
            pinned: pinned, processing: summary.processing)
    }
}
