import Foundation
@preconcurrency import AVFoundation
import HarcAudio
@testable import HarcIdentity
import AppKit
import SwiftUI
import HarcClient
import HarcClientStore
import HarcCore
import HarcDomain
import HarcStore
import HarcTransfer
import HarcUI
import Testing
@testable import Harc

@Suite("Desktop Client Recover & Sync")
struct HarcDesktopClientRecoveryTests {
    @Test("local recovery publishes and transcribes before Host delivery")
    @MainActor
    func publishesIntoLocalLibraryFirst() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(
            uuidString: "12121212-3434-4567-8899-aaaaaaaaaaaa"
        )!
        try fixture.writeCapture(
            recording: recording,
            deviceID: fixture.deviceID
        )
        let store = try await RecordingStore.inMemory()
        let firstInventory = try fixture.recoveryOutcome()
        var refreshCount = 0
        var visibleBeforeTranscription = false

        let first = await HarcDesktopClientLocalRecovery.reconcile(
            firstInventory.localCandidates,
            store: store,
            currentModelID: "parakeet-test",
            onLibraryChange: {
                refreshCount += 1
                visibleBeforeTranscription = (try? await store.fetchAll().count) == 1
            }
        ) { candidate in
            #expect(visibleBeforeTranscription)
            let capture = candidate.sidecar.capture
            return HarcDesktopClientLocalTranscription(
                transcript: SessionTranscript(
                    startedAt: capture.captureStartedAt,
                    endedAt: capture.captureEndedAt,
                    audioPath: candidate.masterURL.path,
                    joinedText: "recovered locally",
                    words: [
                        Word(text: "recovered", startMs: 0, endMs: 500),
                        Word(text: "locally", startMs: 500, endMs: 1_000),
                    ],
                    speakers: [
                        SpeakerSegment(speaker: 0, startMs: 0, endMs: 500),
                        SpeakerSegment(speaker: 1, startMs: 500, endMs: 1_000),
                    ],
                    chunks: []
                ),
                speakerEmbeddings: []
            )
        }

        #expect(first.added == 1)
        #expect(first.transcribed == 1)
        #expect(first.failed == 0)
        #expect(refreshCount == 2)
        let rows = try await store.fetchAll()
        #expect(rows.count == 1)
        let rendered = "Speaker 1: recovered\n\nSpeaker 2: locally"
        #expect(rows[0].transcriptText == rendered)
        #expect(rows[0].originID?.recordingUUID == recording)
        #expect(try fixture.readSidecar(recording).transcript?.joinedText == "recovered locally")

        // Any later metadata mutation reprojects the canonical Markdown from
        // the DB row. Speaker turns must survive that round trip instead of
        // collapsing back to SessionTranscript.joinedText.
        let recordingID = try #require(rows[0].id)
        try await store.updateSummary(
            id: recordingID,
            markdown: "Summary",
            actionItemsMarkdown: "",
            modelID: "summarizer-test",
            generatedAt: Date(timeIntervalSince1970: 1_800_000_100),
            sourceWordCount: 2
        )
        let projected = TranscriptDocument.load(recording: try #require(
            await store.fetch(id: recordingID)
        ))
        #expect(projected.initialText == rendered)

        // Simulate the pre-fix persisted state. A repeat recovery pass may
        // repair the exact generated flat text, but must not overwrite any
        // other divergent transcript value.
        try await store.updateTranscriptText(id: recordingID, text: "recovered locally")

        let repeated = await HarcDesktopClientLocalRecovery.reconcile(
            try fixture.recoveryOutcome().localCandidates,
            store: store,
            currentModelID: "parakeet-test"
        ) { _ in
            throw StoreError.invalidData("repeat recovery must reuse transcript")
        }
        #expect(repeated.added == 0)
        #expect(repeated.alreadyVisible == 1)
        #expect(repeated.transcriptReused == 1)
        #expect(repeated.failed == 0)
        let repairedRows = try await store.fetchAll()
        #expect(repairedRows.count == 1)
        #expect(repairedRows[0].transcriptText == rendered)
    }

    @Test("a persisted diarization failure is retried from the protected master")
    @MainActor
    func retriesSpeakerProcessingFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(
            uuidString: "abababab-3434-4567-8899-bbbbbbbbbbbb"
        )!
        try fixture.writeCapture(
            recording: recording,
            deviceID: fixture.deviceID
        )
        let original = try fixture.readSidecar(recording)
        let failed = HarcDesktopClientCaptureSidecar(
            capture: original.capture,
            transcript: SessionTranscript(
                startedAt: original.capture.captureStartedAt,
                endedAt: original.capture.captureEndedAt,
                audioPath: fixture.masterURL(recording).path,
                joinedText: "transcript survived",
                words: [],
                speakers: [],
                chunks: [],
                processingCoverage: .complete
            ),
            speakerEmbeddings: [],
            speakerProcessingStatus: .retryNeeded,
            persistedAt: original.persistedAt
        )
        try HarcDesktopClientFiles.replaceSidecar(
            failed,
            at: fixture.sidecarURL(recording)
        )
        let store = try await RecordingStore.inMemory()
        var attempts = 0

        let first = await HarcDesktopClientLocalRecovery.reconcile(
            try fixture.recoveryOutcome().localCandidates,
            store: store,
            currentModelID: "parakeet-test"
        ) { candidate in
            attempts += 1
            return HarcDesktopClientLocalTranscription(
                transcript: SessionTranscript(
                    startedAt: candidate.sidecar.capture.captureStartedAt,
                    endedAt: candidate.sidecar.capture.captureEndedAt,
                    audioPath: candidate.masterURL.path,
                    joinedText: "speaker pass repaired",
                    words: [],
                    speakers: [],
                    chunks: [],
                    processingCoverage: .complete
                ),
                speakerEmbeddings: []
            )
        }

        #expect(first.transcribed == 1)
        #expect(first.transcriptReused == 0)
        #expect(attempts == 1)
        let repaired = try fixture.readSidecar(recording)
        #expect(repaired.speakerProcessingStatus == .ready)
        #expect(repaired.transcript?.joinedText == "speaker pass repaired")

        let repeated = await HarcDesktopClientLocalRecovery.reconcile(
            try fixture.recoveryOutcome().localCandidates,
            store: store,
            currentModelID: "parakeet-test"
        ) { _ in
            attempts += 1
            throw StoreError.invalidData("repaired speaker pass must be reused")
        }
        #expect(repeated.transcriptReused == 1)
        #expect(attempts == 1)
    }

    @Test("overlapping recovery requests guarantee one follow-up pass")
    func coalescesOverlappingRequests() {
        var gate = HarcDesktopClientRecoveryRequestGate()

        let firstStarts = gate.request()
        let secondCoalesces = !gate.request()
        let thirdCoalesces = !gate.request()
        let followUpRequested = gate.finish()
        #expect(firstStarts)
        #expect(secondCoalesces)
        #expect(thirdCoalesces)
        #expect(followUpRequested)

        let followUpStarts = gate.request()
        let noThirdPass = !gate.finish()
        #expect(followUpStarts)
        #expect(noThirdPass)
        #expect(!gate.isRunning)
    }

    @Test("sidecar repairs a missing outbox and repeat runs are idempotent")
    func repairsMissingOutbox() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        try fixture.writeCapture(recording: recording, deviceID: fixture.deviceID)

        let first = try fixture.reconcile()
        #expect(first.mastersFound == 1)
        #expect(first.sidecarsFound == 1)
        #expect(first.outboxesRepaired == 1)
        #expect(first.retryRequested == 1)
        #expect(first.issues.isEmpty)
        #expect(try fixture.recoveryOutcome().localCandidates.count == 1)
        #expect(try fixture.store.recordingOutboxes().count == 1)

        let repeatRun = try fixture.reconcile()
        #expect(repeatRun.outboxesRepaired == 0)
        #expect(repeatRun.alreadyTracked == 1)
        #expect(repeatRun.retryRequested == 1)
        #expect(repeatRun.issues.isEmpty)
    }

    @Test("owned canonical WAV rebuilds a missing sidecar and outbox")
    func rebuildsOrphanedMaster() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
        let master = fixture.masterURL(recording)
        try fixture.makeWAV().write(to: master)

        let report = try fixture.reconcile()

        #expect(report.mastersFound == 1)
        #expect(report.sidecarsFound == 0)
        #expect(report.sidecarsRebuilt == 1)
        #expect(report.outboxesRepaired == 1)
        #expect(report.retryRequested == 1)
        #expect(report.issues.isEmpty)
        #expect(try fixture.recoveryOutcome().localCandidates.count == 1)
        let sidecar = try fixture.readSidecar(recording)
        #expect(sidecar.capture.finalizationReason == .recoveredDurablePrefix)
        #expect(sidecar.capture.producingDeviceID == fixture.deviceID)
    }

    @Test("bad metadata does not prevent another recording from being repaired")
    func isolatesInvalidSidecar() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let invalid = UUID(uuidString: "deadbeef-0000-4000-8000-000000000001")!
        try fixture.makeWAV().write(to: fixture.masterURL(invalid))
        try Data("not-json".utf8).write(to: fixture.sidecarURL(invalid))
        let recoverable = UUID(uuidString: "deadbeef-0000-4000-8000-000000000002")!
        try fixture.makeWAV().write(to: fixture.masterURL(recoverable))

        let report = try fixture.reconcile()

        #expect(report.mastersFound == 2)
        #expect(report.outboxesRepaired == 1)
        #expect(report.retryRequested == 1)
        #expect(report.issues.count == 1)
        #expect(report.issues[0].recording == "deadbeef")
        #expect(try fixture.store.recordingOutboxes().count == 1)
    }

    @Test("Host-only capture comparison survives persisted fractional dates and preserves conflicts")
    func hostOnlyCaptureDates() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(uuidString: "abababab-2222-4333-8444-555555555555")!
        try fixture.writeCapture(recording: recording, deviceID: fixture.deviceID,
            startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000.778443))
        let capture = try fixture.readSidecar(recording).capture
        _ = try fixture.store.persistFinalizedCapture(capture,
            masterFileURL: fixture.masterURL(recording))
        let stored = try #require(try fixture.store.recordingOutbox(for: capture.originRecordingID))
            .finalizedCapture.capture
        #expect(capture != stored) // Reproduces the cross-epoch floating-point drift.
        try HarcDesktopClientRecovery.validateHostOnlyCapture(capture, stored: stored,
            recordingUUID: recording, deviceID: fixture.deviceID)

        let sidecarBytes = try Data(contentsOf: fixture.sidecarURL(recording))
        var object = try #require(try JSONSerialization.jsonObject(with: sidecarBytes) as? [String: Any])
        var facts = try #require(object["capture"] as? [String: Any])
        facts["captureEndedAt"] = capture.captureEndedAt.timeIntervalSinceReferenceDate + 1
        object["capture"] = facts
        let conflict = try JSONDecoder().decode(HarcDesktopClientCaptureSidecar.self,
            from: JSONSerialization.data(withJSONObject: object)).capture
        do {
            try HarcDesktopClientRecovery.validateHostOnlyCapture(conflict, stored: stored,
                recordingUUID: recording, deviceID: fixture.deviceID)
            Issue.record("Changed capture facts must remain blocked")
        } catch {
            #expect(error.localizedDescription.contains("metadata conflicts"))
            #expect(!error.localizedDescription.contains("different Client identity"))
        }
        do {
            try HarcDesktopClientRecovery.validateHostOnlyCapture(capture, stored: stored,
                recordingUUID: UUID(), deviceID: fixture.deviceID)
            Issue.record("Filename mismatch must remain blocked")
        } catch {
            #expect(error.localizedDescription.contains("filename conflicts"))
        }
        do {
            try HarcDesktopClientRecovery.validateHostOnlyCapture(capture, stored: stored,
                recordingUUID: recording, deviceID: DeviceID(Data(repeating: 0x77, count: 32)))
            Issue.record("Foreign identity must remain blocked")
        } catch {
            #expect(error.localizedDescription.contains("different Client identity"))
        }
        #expect(try Data(contentsOf: fixture.sidecarURL(recording)) == sidecarBytes)
    }

    @Test("Activity renders completed inventory separately from pending delivery")
    @MainActor
    func rendersRecoveryActivity() throws {
        let bridge = HarcAppBridge(recordingState: RecordingState(), trayState: PostStopTrayState())
        bridge.clientRecoverSyncState = .completed(ClientRecoverSyncReport(
            completedAt: Date(timeIntervalSince1970: 1_800_000_000),
            mastersFound: 6, sidecarsFound: 8, sidecarsRebuilt: 0,
            outboxesRepaired: 0, alreadyTracked: 8, alreadyInLocalLibrary: 6,
            retryRequested: 2, alreadyOnHost: 6, securityBlocked: 0, issues: []))
        bridge.clientTransferStatusText = "Delivering audio or updates to Host. Unresolved sync problem: Recording 11111111: Host delivery could not be confirmed; Harc will retry."
        let view = NSHostingView(rootView: ActivityView(bridge: bridge,
            importState: MediaImportState(), onDismiss: {})
            .environmentObject(RecordingPostProcessingState())
            .environment(\.colorScheme, .light)
            .background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 520),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        defer { window.contentView = nil }
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 520)
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        #expect(png.count > 0)
        // The rendered diagnostic contains only this synthetic fixture.
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("harc-recovery-activity-\(UUID().uuidString).png")
        try png.write(to: output)
        print("Recovery Activity rendering: \(output.path)")
    }

    @Test("delivery failure history survives retries and resolves only the successful recording")
    func deliveryFailureHistory() {
        let first = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        let second = UUID(uuidString: "22222222-2222-4333-8444-555555555555")!
        var history = HarcDesktopDeliveryFailures()
        history.record(first, message: "Host could not confirm delivery")
        history.record(second, message: "Host internal error")
        #expect(history.summary?.contains("11111111") == true)
        history.resolve(second)
        #expect(history.summary?.contains("Host could not confirm delivery") == true)
        history.resolve(first)
        #expect(history.summary == nil)
    }

    @Test("foreign Client identity stays fail-closed")
    func blocksForeignIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let foreign = try DeviceID(Data(repeating: 0x77, count: 32))
        let recording = UUID(uuidString: "99999999-2222-4333-8444-555555555555")!
        try fixture.writeCapture(recording: recording, deviceID: foreign)

        let report = try fixture.reconcile()

        #expect(report.securityBlocked == 1)
        #expect(report.retryRequested == 0)
        #expect(report.issues.count == 1)
        #expect(report.issues[0].message.contains("different Client identity"))
        #expect(try fixture.store.recordingOutboxes().isEmpty)
    }

    @Test("conflicting metadata excludes an existing outbox from retry")
    func excludesConflictingExistingOutbox() throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let recording = UUID(uuidString: "88888888-2222-4333-8444-555555555555")!
        try fixture.writeCapture(recording: recording, deviceID: fixture.deviceID)
        _ = try fixture.reconcile()
        try FileManager.default.removeItem(at: fixture.sidecarURL(recording))
        let foreign = try DeviceID(Data(repeating: 0x66, count: 32))
        try fixture.writeCapture(recording: recording, deviceID: foreign)

        let outcome = try fixture.recoveryOutcome()

        let currentOrigin = OriginRecordingID(
            deviceID: fixture.deviceID,
            recordingUUID: recording
        )
        #expect(outcome.blockedOrigins.contains(currentOrigin))
        #expect(outcome.report.securityBlocked == 1)
        #expect(outcome.report.retryRequested == 0)
    }
}

private final class Fixture {
    let root: URL
    let captures: URL
    let deviceID: DeviceID
    var store: HarcTransferStore!

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "harc-client-recovery-\(UUID().uuidString)",
            isDirectory: true
        )
        captures = root.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captures,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        deviceID = try DeviceID(Data(repeating: 0x22, count: 32))
        store = try HarcTransferStore(
            rootDirectory: root,
            installationDeviceID: deviceID
        )
    }

    func cleanup() {
        // Release GRDB before unlinking its WAL-backed temporary directory.
        // Deleting an open SQLite vnode is an API violation on macOS and can
        // hide real storage failures behind noisy test-process diagnostics.
        store = nil
        try? FileManager.default.removeItem(at: root)
    }

    func reconcile() throws -> ClientRecoverSyncReport {
        try recoveryOutcome().report
    }

    func recoveryOutcome() throws -> HarcDesktopClientRecovery.Outcome {
        try HarcDesktopClientRecovery.reconcile(
            root: root,
            store: store,
            deviceID: deviceID
        )
    }

    func masterURL(_ recording: UUID) -> URL {
        captures.appendingPathComponent(
            "\(recording.uuidString.lowercased()).wav"
        )
    }

    func sidecarURL(_ recording: UUID) -> URL {
        captures.appendingPathComponent(
            "\(recording.uuidString.lowercased()).capture.json"
        )
    }

    func writeCapture(recording: UUID, deviceID: DeviceID,
        startedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        let master = masterURL(recording)
        try makeWAV().write(to: master)
        let prepared = try HarcDesktopClientFiles.inspectCanonicalWAV(master)
        let origin = OriginRecordingID(deviceID: deviceID, recordingUUID: recording)
        let capture = try FinalizedCapture(
            producingDeviceID: deviceID,
            originRecordingID: origin,
            captureStartedAt: startedAt,
            captureEndedAt: startedAt.addingTimeInterval(1),
            captureStartedMonotonicNanoseconds: 0,
            captureEndedMonotonicNanoseconds: 1_000_000_000,
            finalizationReason: .userStopped,
            totalCanonicalFrames: prepared.frames,
            totalCanonicalBytes: prepared.frames * 2,
            canonicalPCMSHA256: try CanonicalPCMHash(prepared.pcmSHA256),
            discontinuities: [try CaptureDiscontinuity(recordingID: origin,
                monotonicTimeNanoseconds: 1,
                wallTime: startedAt,
                reason: .interruptionBegan,
                affectedFrames: CanonicalFrameRange(startFrame: 0, endFrameExclusive: 0),
                canonicalizationPolicy: .annotateGapWithoutInsertedSilence)]
        )
        let sidecar = HarcDesktopClientCaptureSidecar(
            capture: capture,
            transcript: nil,
            speakerEmbeddings: nil,
            persistedAt: startedAt
        )
        try HarcDesktopClientFiles.writeSidecar(sidecar, to: sidecarURL(recording))
    }

    func readSidecar(_ recording: UUID) throws -> HarcDesktopClientCaptureSidecar {
        try JSONDecoder().decode(
            HarcDesktopClientCaptureSidecar.self,
            from: Data(contentsOf: sidecarURL(recording))
        )
    }

    func makeWAV() -> Data {
        let pcm = Data(repeating: 0x12, count: 32_000)
        var wav = Data("RIFF".utf8)
        appendLittleEndian(UInt32(pcm.count + 36), to: &wav)
        wav.append(Data("WAVEfmt ".utf8))
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav)
        appendLittleEndian(UInt32(16_000), to: &wav)
        appendLittleEndian(UInt32(32_000), to: &wav)
        appendLittleEndian(UInt16(2), to: &wav)
        appendLittleEndian(UInt16(16), to: &wav)
        wav.append(Data("data".utf8))
        appendLittleEndian(UInt32(pcm.count), to: &wav)
        wav.append(pcm)
        return wav
    }

    private func appendLittleEndian<T: FixedWidthInteger>(
        _ value: T,
        to data: inout Data
    ) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
}

@Suite("Desktop Client Stop")
@MainActor
struct HarcDesktopClientStopTests {
    @Test("a blocked finalizer leaves the saved audio playable and the next capture independent")
    func blockedFinalizerAllowsPlaybackAndNextCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = InstallationSigningIdentity(key: InstallationSigningKey(keychainSoftware: SoftwareP256SigningKey()))
        let outbox = try HarcTransferStore(rootDirectory: root, installationDeviceID: identity.deviceID)
        let database = root.appendingPathComponent("Library.sqlite")
        let library = try await RecordingStore.onDisk(url: database)
        let committer: any RecordingCommitter = try HarcDesktopClientRecordingCommitter(
            identity: identity, transferStore: outbox, root: root, localStore: library,
            currentModelID: "fixture", onAccepted: { _ in }
        )
        let (release, latch) = AsyncStream<Void>.makeStream()
        defer { latch.finish() }
        let finalizer = BlockedTranscription(release: release)
        let first = RecordingSession(mic: TestMic(frames: 32_000), systemAudio: NoSystemAudio(),
            transcriber: ChunkedTranscriber(client: finalizer, vadEnabled: false, livePreviewIntervalSeconds: 0))
        try await first.start(at: Date())
        var returned = false
        let stopping = Task {
            let outcome = try await committer.stopAndCommit(first)
            returned = true
            return outcome
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await finalizer.entered) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let blocked = await finalizer.entered
        #expect(blocked)
        let acceptanceDeadline = ContinuousClock.now + .seconds(2)
        while !returned && ContinuousClock.now < acceptanceDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let rows = try await library.fetchAll()
        #expect(returned, "Client Stop must return while transcript finalization is blocked")
        #expect(rows.count == 1, "the audio-only Library row must commit before the finalizer is released")
        guard returned, let row = rows.first else {
            latch.finish()
            _ = try await stopping.value
            return
        }
        #expect(row.transcriptText == nil)
        let player = TranscriptAudioPlayer()
        try await player.load(url: URL(fileURLWithPath: row.wavPath))
        await player.play()
        let playbackDeadline = ContinuousClock.now + .seconds(2)
        while await player.currentTime == 0 && ContinuousClock.now < playbackDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await player.currentTime > 0)
        #expect(await player.isPlaying)
        await player.pause()

        let second = RecordingSession(mic: TestMic(frames: 8_000), systemAudio: NoSystemAudio())
        try await second.start(at: Date())
        _ = try await committer.stopAndCommit(second)
        let both = try await library.fetchAll()
        #expect(both.count == 2)
        let next = try #require(both.first { $0.id != row.id })
        #expect(next.originID != row.originID)
        #expect(try AVAudioFile(forReading: URL(fileURLWithPath: next.wavPath)).length == 8_000)
        #expect(try AVAudioFile(forReading: URL(fileURLWithPath: row.wavPath)).length == 32_000)
        let firstID = try #require(row.id)
        try await library.updateNotes(id: firstID, markdown: "Keep these meeting notes")
        latch.finish()
        let enrichedDeadline = ContinuousClock.now + .seconds(5)
        while try await library.fetchByWavPath(row.wavPath)?.transcriptText == nil,
              ContinuousClock.now < enrichedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let reopenedStore = try await RecordingStore.onDisk(url: database)
        let enriched = try #require(try await reopenedStore.fetchByWavPath(row.wavPath))
        #expect(enriched.id == row.id)
        #expect(enriched.transcriptText?.contains("first recording") == true)
        let reopened = TranscriptDocument.load(recording: enriched)
        #expect(reopened.initialText == "first recording")
        #expect(enriched.notesMarkdown == "Keep these meeting notes")
        #expect(try String(contentsOf: reopened.txtURL, encoding: .utf8).contains("Keep these meeting notes"))
        #expect(try await library.fetchByWavPath(next.wavPath)?.transcriptText == nil)
        #expect(try outbox.recordingOutboxes().count == 2)
        _ = try await stopping.value
    }

    enum SpeakerRetryCase: CaseIterable, Sendable {
        case unedited, edited, interrupted
    }

    @Test("reopening after a speaker retry uses the recovered turns and preserves manual edits", arguments: SpeakerRetryCase.allCases)
    func reopensAfterSpeakerRetry(scenario: SpeakerRetryCase) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = UUID()
        try fixture.writeCapture(recording: id, deviceID: fixture.deviceID)
        let capture = try fixture.readSidecar(id).capture
        let master = fixture.masterURL(id)
        let first = SessionTranscript(
            startedAt: capture.captureStartedAt, endedAt: capture.captureEndedAt, audioPath: master.path,
            joinedText: "one two", words: [
                Word(text: "one", startMs: 0, endMs: 500), Word(text: "two", startMs: 500, endMs: 1_000)
            ], speakers: [], chunks: []
        )
        let failed = HarcDesktopClientCaptureSidecar(
            capture: capture, transcript: first, speakerEmbeddings: [], speakerProcessingStatus: .retryNeeded,
            localFinalization: .completed, persistedAt: capture.captureEndedAt
        )
        try HarcDesktopClientFiles.replaceSidecar(failed, at: fixture.sidecarURL(id))
        let database = fixture.root.appendingPathComponent("Library.sqlite")
        let store = try await RecordingStore.onDisk(url: database)
        let candidates = try fixture.recoveryOutcome().localCandidates
        let row = try await HarcDesktopClientLocalRecovery.reconcilePersistedCapture(
            try #require(candidates.first), store: store, currentModelID: "fixture"
        ).recording
        let rowID = try #require(row.id)
        try await store.updateNotes(id: rowID, markdown: "Preserve these notes")
        if scenario == .edited {
            _ = try TranscriptDocument.load(recording: row).save(editedText: "my correction")
            try await store.updateTranscriptText(id: rowID, text: "my correction")
        }
        let indexed = try #require(try await store.fetch(id: rowID)?.transcriptText)
        let embedder = HashedLexicalEmbedder()
        #expect(try await store.indexTranscript(recordingID: rowID, text: indexed, embedder: embedder) == 1)
        var recovered = first
        recovered.speakers = [SpeakerSegment(speaker: 0, startMs: 0, endMs: 500),
                              SpeakerSegment(speaker: 1, startMs: 500, endMs: 1_000)]
        let jsonURL = try #require(row.jsonPath.map { URL(fileURLWithPath: $0) })
        let savedJSON = try Data(contentsOf: jsonURL)
        var outcome = await HarcDesktopClientLocalRecovery.reconcile(candidates, store: store, currentModelID: "fixture") { _ in
            if scenario == .interrupted {
                try FileManager.default.removeItem(at: jsonURL)
                try FileManager.default.createDirectory(at: jsonURL, withIntermediateDirectories: false)
            }
            return HarcDesktopClientLocalTranscription(transcript: recovered, speakerEmbeddings: [])
        }
        if scenario == .interrupted {
            #expect(outcome.failed == 1)
            let interrupted = try fixture.readSidecar(id)
            #expect(interrupted.speakerProcessingStatus == .retryNeeded)
            #expect(interrupted.pendingSpeakerProjection != nil)
            try FileManager.default.removeItem(at: jsonURL)
            try savedJSON.write(to: jsonURL)
            outcome = await HarcDesktopClientLocalRecovery.reconcile(
                try fixture.recoveryOutcome().localCandidates, store: store, currentModelID: "fixture"
            ) { _ in
                Issue.record("repeat projection must reuse the durable speaker result")
                throw HarcDesktopClientError.finalizationIncomplete
            }
            #expect(outcome.transcriptReused == 1)
        } else {
            #expect(outcome.transcribed == 1)
        }
        #expect(outcome.failed == 0)
        let reopenedStore = try await RecordingStore.onDisk(url: database)
        let saved = try #require(try await reopenedStore.fetch(id: rowID))
        let reopened = TranscriptDocument.load(recording: saved)
        let passages = try await reopenedStore.semanticSearch(query: indexed, embedder: embedder)
        #expect(passages.map(\.text) == (scenario == .edited ? [indexed] : []))
        let expected = scenario == .edited ? "my correction" : "Speaker 1: one\n\nSpeaker 2: two"
        #expect(reopened.initialText == expected)
        #expect(saved.transcriptText == expected)
        #expect(try String(contentsOf: reopened.txtURL, encoding: .utf8).contains("Preserve these notes"))
        if scenario == .edited {
            #expect(try Data(contentsOf: jsonURL) == savedJSON)
            #expect(reopened.structuredTranscript?.manualEditAt != nil)
        } else {
            #expect(reopened.speakers == recovered.speakers)
        }
        let completed = try fixture.readSidecar(id)
        #expect(completed.speakerProcessingStatus == .ready)
        #expect(!completed.hasPendingLocalPublication)
        if scenario == .unedited {
            // Reverting a transcript after publication is an edit, even when
            // its text happens to match the failed speaker generation.
            let markdown = try String(contentsOf: reopened.txtURL, encoding: .utf8)
            let reverted = try #require(OKFMarkdown.replacingTranscript(in: markdown, with: "one two"))
            try Data(reverted.utf8).write(to: reopened.txtURL)
            _ = await HarcDesktopClientLocalRecovery.reconcile(candidates, store: reopenedStore, currentModelID: "fixture") { _ in
                Issue.record("stale inventory scheduled another speaker pass")
                throw HarcDesktopClientError.finalizationIncomplete
            }
            #expect(try String(contentsOf: reopened.txtURL, encoding: .utf8) == reverted)
        }
    }

    @Test("a persisted pending finalizer resumes once after failure and ignores stale inventory")
    func resumesPendingFinalization() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = UUID()
        try fixture.writeCapture(recording: id, deviceID: fixture.deviceID)
        let original = try fixture.readSidecar(id)
        let (stream, end) = AsyncStream<Void>.makeStream()
        end.finish()
        let prefs = ChunkedTranscriber(client: BlockedTranscription(release: stream), vadEnabled: false).finalizationPreferences
        let pending = HarcDesktopClientCaptureSidecar(capture: original.capture, transcript: nil,
            speakerEmbeddings: nil, localFinalization: .pending(prefs), persistedAt: original.persistedAt)
        try HarcDesktopClientFiles.replaceSidecar(pending, at: fixture.sidecarURL(id))
        let library = try await RecordingStore.inMemory()
        let candidates = try fixture.recoveryOutcome().localCandidates
        let failure = await HarcDesktopClientLocalRecovery.reconcile(candidates, store: library, currentModelID: "fixture") { _ in
            throw HarcDesktopClientError.finalizationIncomplete
        }
        #expect(failure.failed == 1)
        #expect(try fixture.readSidecar(id).pendingFinalization == prefs)
        let row = try #require(try await library.fetchAll().first)
        #expect(row.transcriptText == nil)
        let markdown = fixture.masterURL(id).deletingPathExtension().appendingPathExtension("md")
        try Data("my edit".utf8).write(to: markdown)
        try await library.updateTranscriptText(id: try #require(row.id), text: "my edit")
        let editedBytes = try Data(contentsOf: markdown)
        let recovered = await HarcDesktopClientLocalRecovery.reconcile(candidates, store: library, currentModelID: "fixture") { candidate in
            #expect(candidate.sidecar.pendingFinalization == prefs)
            return HarcDesktopClientLocalTranscription(transcript: SessionTranscript(
                startedAt: original.capture.captureStartedAt, endedAt: original.capture.captureEndedAt,
                audioPath: candidate.masterURL.path, joinedText: "recovered", words: [], speakers: [], chunks: []
            ), speakerEmbeddings: [])
        }
        #expect(recovered.transcribed == 1)
        let stale = await HarcDesktopClientLocalRecovery.reconcile(candidates, store: library, currentModelID: "fixture") { _ in
            Issue.record("stale inventory scheduled a completed finalization")
            throw HarcDesktopClientError.finalizationIncomplete
        }
        #expect(stale.failed == 0)
        #expect(stale.transcribed == 0)
        #expect(try fixture.readSidecar(id).pendingFinalization == nil)
        let finalRows = try await library.fetchAll()
        #expect(finalRows.count == 1)
        #expect(finalRows.first?.id == row.id)
        #expect(finalRows.first?.transcriptText == "my edit")
        #expect(try Data(contentsOf: markdown) == editedBytes)
        #expect(try fixture.readSidecar(id).transcript?.joinedText == "recovered")
    }

    @Test("failed Client acceptance retains the closed cache master")
    func failedAcceptanceRetainsAudio() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = InstallationSigningIdentity(key: InstallationSigningKey(keychainSoftware: SoftwareP256SigningKey()))
        let outbox = try HarcTransferStore(rootDirectory: root, installationDeviceID: identity.deviceID)
        let library = try await RecordingStore.inMemory()
        let committer = try HarcDesktopClientRecordingCommitter(identity: identity, transferStore: outbox,
            root: root, localStore: library, currentModelID: "fixture", onAccepted: { _ in Issue.record("accepted failed publication") })
        try Data().write(to: root.appendingPathComponent("Captures"))
        let session = RecordingSession(mic: TestMic(frames: 8_000), systemAudio: NoSystemAudio())
        let (urls, output) = AsyncStream<URL>.makeStream()
        try await session.start(at: Date(), prepareCapture: { output.yield($0); output.finish() })
        var iterator = urls.makeAsyncIterator()
        let source = try #require(await iterator.next())
        defer { try? FileManager.default.removeItem(at: source) }
        await #expect(throws: (any Error).self) { try await committer.stopAndCommit(session) }
        #expect(try AVAudioFile(forReading: source).length == 8_000)
        #expect(try outbox.recordingOutboxes().isEmpty)
        #expect(try await library.fetchAll().isEmpty)
    }

    private actor BlockedTranscription: TranscribingClient {
        let release: AsyncStream<Void>
        var entered = false
        init(release: AsyncStream<Void>) { self.release = release }
        func transcribe(audioPath: String, diarize: Bool, vad: Bool) async throws -> TranscribeResult {
            entered = true
            for await _ in release {}
            return TranscribeResult(text: "first recording", words: [], speakers: [], processingMs: 0)
        }
    }

    private struct TestMic: MicCaptureSource {
        let frames: AVAudioFrameCount
        func requestPermission() async throws {}
        func start() async throws -> AsyncStream<AVAudioPCMBuffer> {
            let (stream, sink) = AsyncStream<AVAudioPCMBuffer>.makeStream()
            let buffer = AVAudioPCMBuffer(pcmFormat: AudioMixer.targetFormat, frameCapacity: frames)!
            buffer.frameLength = frames
            buffer.floatChannelData![0].initialize(repeating: 0.1, count: Int(frames))
            sink.yield(buffer)
            sink.finish()
            return stream
        }
        func stop() async {}
    }

    private struct NoSystemAudio: SystemAudioCaptureSource {
        func requestPermission() async throws { throw AudioError.systemAudioPermissionDenied }
        func start() async throws -> AsyncStream<AVAudioPCMBuffer> { throw AudioError.systemAudioPermissionDenied }
        func stop() async {}
    }
}
