import Foundation
import HarcDomain
import Testing
@testable import Harc

@Suite("Desktop Client Host-audio policy")
struct HarcDesktopClientAudioPolicyTests {
    @Test("download denial always disables retention")
    func downloadDenialDisablesRetention() {
        let policy = HarcLibraryAudioPolicy(
            allowsDownload: false,
            retainsAfterPlayback: true
        )
        #expect(!policy.allowsDownload)
        #expect(!policy.retainsAfterPlayback)
    }

    @Test("privacy-first playback can download without retaining")
    func playbackOnly() {
        let policy = HarcLibraryAudioPolicy(
            allowsDownload: true,
            retainsAfterPlayback: false
        )
        #expect(policy.allowsDownload)
        #expect(!policy.retainsAfterPlayback)
    }
}

@Suite("Host Library edits")
@MainActor
struct HarcDesktopHostEditsTests {
    @Test("Pinning or changing rows preserves other fields, and a new Host cannot inherit them")
    func independentDrafts() throws {
        let drafts = HostLibraryDrafts()
        let first = CanonicalRecordingID(UUID())
        let second = CanonicalRecordingID(UUID())
        let original = try LibraryRecordingSummary(
            canonicalID: first, revision: EntityRevision(1), startedAt: Date(), title: "Original"
        )
        let pinned = try LibraryRecordingSummary(
            canonicalID: first, revision: EntityRevision(2), startedAt: original.startedAt, title: "New", pinned: true
        )
        let edits = drafts.edits(for: first, binding: "host-one")
        edits.receive(try LibraryRecordingDetail(summary: original, notesMarkdown: "Saved"), pending: [])
        edits.notes.text = "Unsaved notes"
        edits.receive(try LibraryRecordingDetail(summary: pinned, notesMarkdown: "Other notes"), pending: [])
        #expect(edits.notes.text == "Unsaved notes")
        #expect(edits.notes.baselineSummary == original)
        #expect(edits.title.text == "New")
        #expect(drafts.edits(for: second, binding: "host-one").notes.text.isEmpty)
        #expect(drafts.edits(for: first, binding: "host-one").notes.text == "Unsaved notes")
        #expect(drafts.edits(for: first, binding: "host-two").notes.text.isEmpty)
    }

    @Test("An older save can acknowledge only its submitted text")
    func laterTypingWins() throws {
        let edits = HostLibraryEdits()
        let id = CanonicalRecordingID(UUID())
        let operation = OperationID(UUID())
        let summary = try LibraryRecordingSummary(
            canonicalID: id, revision: EntityRevision(1), startedAt: Date()
        )
        edits.receive(try LibraryRecordingDetail(summary: summary), pending: [])
        edits.notes.text = "Saved version"
        edits.notes.markQueued(submitted: edits.notes.text, operationID: operation)
        edits.notes.text = "Later typing"
        let saved = try LibraryRecordingDetail(summary: summary, notesMarkdown: "Saved version")
        edits.receive(saved, pending: [operation])
        #expect(edits.notes.queuedOperationID == operation)
        edits.receive(saved, pending: [])
        #expect(edits.notes.text == "Later typing")
        #expect(edits.notes.baselineText == "Saved version")
        #expect(edits.notes.queuedOperationID == nil)
        #expect(edits.dirty)
    }
}
