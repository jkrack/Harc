import Foundation
import HarcAudioMobile
import HarcClientStore
import HarcClientTransport
import HarcDomain
import HarcIdentity
import HarcTransfer
import Observation
import UIKit

enum HarcMobileCaptureQualificationError: LocalizedError, Equatable {
    case duplicateStorageExhaustionArgument
    case missingStorageExhaustionValue
    case invalidStorageExhaustionValue(String)

    var errorDescription: String? {
        switch self {
        case .duplicateStorageExhaustionArgument:
            "The capture storage-exhaustion qualification argument was repeated."
        case .missingStorageExhaustionValue:
            "The capture storage-exhaustion qualification argument needs a byte value."
        case .invalidStorageExhaustionValue(let value):
            "The capture storage-exhaustion qualification byte value is invalid: \(value)."
        }
    }
}

enum HarcMobileUITestConfigurationError: LocalizedError, Equatable {
    case duplicateRootArgument
    case missingRootValue
    case invalidRootValue(String)
    case duplicateResetRootArgument
    case resetRootWithoutRootID
    case invalidLocalRecordingFixtureArguments

    var errorDescription: String? {
        switch self {
        case .duplicateRootArgument:
            "The UI-test root argument was repeated."
        case .missingRootValue:
            "The UI-test root argument needs a UUID value."
        case .invalidRootValue(let value):
            "The UI-test root UUID is invalid: \(value)."
        case .duplicateResetRootArgument:
            "The UI-test reset-root argument was repeated."
        case .resetRootWithoutRootID:
            "The UI-test reset-root argument requires a scoped root UUID."
        case .invalidLocalRecordingFixtureArguments:
            "The local recording fixture requires one recording flag and a freshly reset scoped root; fixture flags cannot repeat."
        }
    }
}

enum HarcMobileUITestConfiguration {
    static let rootArgument = "--harc-ui-test-root-id"
    static let resetRootArgument = "--harc-ui-test-reset-root"

    static func rootID(arguments: [String]) throws -> UUID? {
#if DEBUG
        let indices = arguments.indices.filter {
            arguments[$0] == rootArgument
        }
        guard indices.count <= 1 else {
            throw HarcMobileUITestConfigurationError.duplicateRootArgument
        }
        guard let index = indices.first else { return nil }
        let valueIndex = arguments.index(after: index)
        guard valueIndex < arguments.endIndex else {
            throw HarcMobileUITestConfigurationError.missingRootValue
        }
        let rawValue = arguments[valueIndex]
        guard let value = UUID(uuidString: rawValue),
              value.uuidString == rawValue.uppercased() else {
            throw HarcMobileUITestConfigurationError
                .invalidRootValue(rawValue)
        }
        return value
#else
        return nil
#endif
    }

    static func shouldResetRoot(
        arguments: [String],
        rootID: UUID?
    ) throws -> Bool {
#if DEBUG
        let count = arguments.count { $0 == resetRootArgument }
        guard count <= 1 else {
            throw HarcMobileUITestConfigurationError
                .duplicateResetRootArgument
        }
        guard count == 1 else { return false }
        guard rootID != nil else {
            throw HarcMobileUITestConfigurationError.resetRootWithoutRootID
        }
        return true
#else
        return false
#endif
    }
}

enum HarcMobileCaptureQualificationConfiguration {
    static let storageExhaustionArgument =
        "--harc-capture-storage-exhaustion-after-canonical-bytes"

    static func storageExhaustionAfterCanonicalBytes(
        arguments: [String]
    ) throws -> UInt64? {
#if DEBUG
        let indices = arguments.indices.filter {
            arguments[$0] == storageExhaustionArgument
        }
        guard indices.count <= 1 else {
            throw HarcMobileCaptureQualificationError
                .duplicateStorageExhaustionArgument
        }
        guard let index = indices.first else { return nil }
        let valueIndex = arguments.index(after: index)
        guard valueIndex < arguments.endIndex else {
            throw HarcMobileCaptureQualificationError
                .missingStorageExhaustionValue
        }
        let rawValue = arguments[valueIndex]
        guard let value = UInt64(rawValue),
              value >= HarcMobileDurableMasterWriter.checkpointFrames * 2,
              value.isMultiple(of: 2) else {
            throw HarcMobileCaptureQualificationError
                .invalidStorageExhaustionValue(rawValue)
        }
        return value
#else
        return nil
#endif
    }
}

@MainActor
@Observable
final class HarcMobileAppModel {
    let libraryActions = HarcMobileLibraryActionPresenter()

    enum Readiness: Equatable {
        case starting
        case ready(deviceID: DeviceID, recoveredRecordings: Int)
        case protectedDataUnavailable
        case keyLoss
        case failed(String)
    }

    private(set) var readiness: Readiness = .starting
    private(set) var bootstrapCompleted = false
    private(set) var rejectedCaptureMetadataFiles: [URL] = []
    private(set) var localTranscription: HarcMobileLocalTranscriptionCoordinator?
    private(set) var captureCoordinator: HarcMobileCaptureCoordinator?
    private(set) var pairingCoordinator: HarcMobilePairingCoordinator?
    private(set) var transferCoordinator: HarcMobileTransferCoordinator?
    private(set) var recordingEdits: HarcMobileRecordingEdits?
    private(set) var libraryCoordinator: HarcMobileLibraryCoordinator?
    private(set) var hostHealthCoordinator:
        HarcMobileHostHealthCoordinator?
    private var transferStore: HarcTransferStore?
    private var backgroundUploadClient:
        HarcBackgroundURLSessionUploadClientV1?
    private let protectedLibraryCache: HarcMobileProtectedLibraryCache

    init() {
        protectedLibraryCache = HarcMobileProtectedLibraryCache(
            protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable,
            isForeground: UIApplication.shared.applicationState != .background
        )
    }

    func bootstrap() async {
        guard !bootstrapCompleted else { return }
        bootstrapCompleted = true
        do {
            synchronizeLibraryCacheAvailability()
            guard UIApplication.shared.isProtectedDataAvailable else {
                readiness = .protectedDataUnavailable
                return
            }
            let processArguments = ProcessInfo.processInfo.arguments
            let qualificationStorageExhaustionBytes = try
                HarcMobileCaptureQualificationConfiguration
                    .storageExhaustionAfterCanonicalBytes(
                        arguments: processArguments
                    )
            let uiTestRootID = try HarcMobileUITestConfiguration.rootID(
                arguments: processArguments
            )
            let shouldResetUITestRoot = try HarcMobileUITestConfiguration
                .shouldResetRoot(
                    arguments: processArguments,
                    rootID: uiTestRootID
                )
#if DEBUG
            let localFixtureCount = processArguments.count { $0 == "--harc-ui-test-local-recording" }
            let exhaustedFixtureCount = processArguments.count { $0 == "--harc-ui-test-local-recording-storage-exhausted" }
            let longPlaybackFixtureCount = processArguments.count { $0 == "--harc-ui-test-long-playback-recording" }
            if localFixtureCount > 0 || exhaustedFixtureCount > 0 || longPlaybackFixtureCount > 0 {
                guard localFixtureCount == 1, exhaustedFixtureCount <= 1, longPlaybackFixtureCount <= 1,
                      uiTestRootID != nil, shouldResetUITestRoot else {
                    throw HarcMobileUITestConfigurationError.invalidLocalRecordingFixtureArguments
                }
            }
#endif
            let root = try Self.applicationRoot(
                uiTestRootID: uiTestRootID,
                resetUITestRoot: shouldResetUITestRoot
            )
            let clientLocations = try ClientStoreLocations(rootDirectory: root)
            let captureLocations = try HarcMobileCaptureLocations(
                applicationSupportRoot: root
            )
            let routeURL = root.appendingPathComponent("host-route.json")
            let hasPriorState = FileManager.default.fileExists(
                atPath: clientLocations.transferDatabase.path
            ) || FileManager.default.fileExists(atPath: routeURL.path)
            let hasCaptureState = try Self.hasCaptureState(captureLocations)
            let identityManager = InstallationIdentityManager(
                keyStore: KeychainSoftwareInstallationKeyStore(
                    service: Self.identityKeyService(
                        uiTestRootID: uiTestRootID
                    ),
                    account: "device-p256-signing-v1",
                    domain: .dataProtection
                )
            )
            let resolution = try await identityManager.resolve(
                evidence: InstallationIdentityEvidence(
                    hasPriorIdentityState: hasPriorState,
                    hasIdentityBoundCaptures: hasCaptureState
                )
            )
            guard case .available(let identity, _) = resolution else {
                readiness = .keyLoss
                return
            }
            let store = try HarcTransferStore(
                rootDirectory: root,
                installationDeviceID: identity.deviceID
            )
            // Identity resolution can suspend across an unlock or background
            // transition. Resample UIKit synchronously before opening SQLite.
            synchronizeLibraryCacheAvailability()
            let libraryCache = try protectedLibraryCache.makeCache(rootDirectory: root)
#if DEBUG
            // Metadata-only navigation fixture, restricted to a freshly reset,
            // explicitly scoped UI-test root. It never creates audio or adoption.
            if uiTestRootID != nil, shouldResetUITestRoot,
               processArguments.contains("--harc-ui-test-cached-library") {
                let start = Date(timeIntervalSince1970: 1_800_000_000)
                let summary = try LibraryRecordingSummary(
                    canonicalID: .random(), originID: identity.originRecordingID(),
                    revision: EntityRevision(1), startedAt: start,
                    endedAt: start.addingTimeInterval(10),
                    title: "Synthetic cached Library recording"
                )
                try libraryCache.replace(with: AnchoredLibrarySnapshot(
                    libraryID: .random(), anchor: ChangeCursor(1),
                    recordings: [summary], tombstones: []
                ))
            }
#endif
            try Self.protectTransferState(
                root: root,
                locations: clientLocations
            )
            try Self.rebaseRelocatedArtifactPaths(
                store: store,
                locations: captureLocations,
                currentRoot: root
            )
#if DEBUG
            // Real local WAV and durable sidecar, confined to a freshly reset test root.
            // No microphone, adoption, receipt, transcript, or network evidence is invented.
            if uiTestRootID != nil, shouldResetUITestRoot,
               processArguments.contains("--harc-ui-test-local-recording") {
                try Self.seedLocalRecordingForUITesting(
                    locations: captureLocations, deviceID: identity.deviceID,
                    storageExhausted: exhaustedFixtureCount == 1,
                    durationSeconds: longPlaybackFixtureCount == 1 ? 600 : 60
                )
            }
#endif
            localTranscription = HarcMobileLocalTranscriptionCoordinator(
                store: HarcMobileLocalTranscriptStore(
                    root: root.appendingPathComponent("LocalTranscripts", isDirectory: true)
                ),
                foreground: UIApplication.shared.applicationState == .active
            )
            let recovered = try prepareLocalCapture(
                store: store, locations: captureLocations,
                storageExhaustionAfterCanonicalBytesForTesting:
                    qualificationStorageExhaustionBytes
            )
            try Self.protectTransferState(
                root: root,
                locations: clientLocations
            )
            transferStore = store
            let backgroundEventRelay =
                HarcMobileBackgroundTransferEventRelay()
            let backgroundClient =
                HarcBackgroundURLSessionUploadClientV1.makeProduction(
                    store: store,
                    completionReporter: { _ in
#if DEBUG
                        print("[Harc host-transfer] background task ACK persisted")
#endif
                        await backgroundEventRelay.didFinish()
                    },
                    failureReporter: { failure in
#if DEBUG
                        print(
                            "[Harc host-transfer] background task "
                            + "\(failure.taskIdentifier) failed: "
                            + failure.errorDescription
                        )
#endif
                        await backgroundEventRelay.didFinish()
                    }
                )
            backgroundUploadClient = backgroundClient
            HarcMobileBackgroundSessionBridge.shared.attach(backgroundClient)
            let transfer = HarcMobileTransferCoordinator(
                identity: identity,
                store: store,
                locations: captureLocations,
                routeURL: routeURL,
                backgroundUploadClient: backgroundClient
            )
            transferCoordinator = transfer
            await backgroundEventRelay.attach(transfer)
            let library = HarcMobileLibraryCoordinator(
                identity: identity,
                transferStore: store,
                cache: libraryCache,
                routeURL: routeURL
            )
            libraryCoordinator = library
            let edits = HarcMobileRecordingEdits(files: HarcMobileRecordingEditFiles(
                root: root.appendingPathComponent("RecordingEdits", isDirectory: true)))
            recordingEdits = edits
            await edits.start(coordinator: library, foreground: protectedLibraryCache.isCacheAccessAvailable)
            let hostHealth = HarcMobileHostHealthCoordinator(
                identity: identity,
                store: store,
                routeURL: routeURL
            )
            hostHealthCoordinator = hostHealth
            pairingCoordinator = HarcMobilePairingCoordinator(
                identity: identity,
                store: store,
                routeURL: routeURL,
                hasActiveAdoption: try store.activeAdoption() != nil
            ) { [weak self] in
                self?.transferCoordinator?.retryPending()
                self?.libraryCoordinator?.refresh()
                let hasActiveAdoption =
                    (try? store.activeAdoption()) != nil
                Task {
                    await self?.hostHealthCoordinator?
                        .hostAdoptionDidChange(
                            hasActiveAdoption: hasActiveAdoption
                        )
                }
            }
            readiness = .ready(
                deviceID: identity.deviceID,
                recoveredRecordings: recovered.count
            )
            // Reconcile the durable background state before considering a
            // foreground retry. Reconciliation calls retryPending() after it
            // has repaired any terminal task state, preventing a stale queued
            // recording from racing ahead of a persisted security block.
            transfer.reconcileBackgroundUploads()
            library.setForeground(protectedLibraryCache.isCacheAccessAvailable)
            if protectedLibraryCache.isCacheAccessAvailable { hostHealth.startMonitoring() }
            let transcriptCandidates = (try? store.recordingOutboxes())?.map {
                HarcMobileTranscriptRequest(capture: $0.finalizedCapture.capture,
                    audioURL: $0.finalizedCapture.masterFileURL)
            } ?? []
            Task { [weak self] in
                await self?.localTranscription?.restore(transcriptCandidates)
                for master in recovered {
                    self?.transcribeLocalRecording(master.originRecordingID.recordingUUID)
                }
            }
        } catch ClientStoreError.protectedDataUnavailable {
            readiness = .protectedDataUnavailable
        } catch {
            readiness = .failed(error.localizedDescription)
        }
    }

    func retryAfterProtectedDataBecomesAvailable() async {
        // The SwiftUI notification task may run after a later lock. The
        // synchronous lifetime observer owns availability; never replay an
        // old unlock event into it from this suspended task.
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        guard readiness == .protectedDataUnavailable else {
            libraryCoordinator?.setForeground(protectedLibraryCache.isCacheAccessAvailable)
            return
        }
        bootstrapCompleted = false
        readiness = .starting
        await bootstrap()
    }

    private func synchronizeLibraryCacheAvailability() {
        let available = UIApplication.shared.isProtectedDataAvailable
        if UIApplication.shared.applicationState == .active {
            protectedLibraryCache.resumeForForeground(protectedDataAvailable: available)
        } else {
            protectedLibraryCache.updateProtectedDataAvailability(available)
        }
    }

    func applicationDidBecomeActive() {
        guard UIApplication.shared.applicationState == .active else { return }
        let available = UIApplication.shared.isProtectedDataAvailable
        protectedLibraryCache.resumeForForeground(protectedDataAvailable: available)
        localTranscription?.setForeground(available)
        transferCoordinator?.refreshLocalRecordings()
        transferCoordinator?.reconcileBackgroundUploads()
        libraryCoordinator?.setForeground(available)
        recordingEdits?.setForeground(available)
        if available { hostHealthCoordinator?.startMonitoring() }
        if available, readiness == .protectedDataUnavailable {
            Task { await retryAfterProtectedDataBecomesAvailable() }
        }
    }

    func applicationWillResignActive() {
        protectedLibraryCache.suspendForBackground()
        libraryCoordinator?.setForeground(false)
        recordingEdits?.setForeground(false)
        localTranscription?.setForeground(false)
        hostHealthCoordinator?.stopMonitoring()
    }

    func protectedDataWillBecomeUnavailable() {
        protectedLibraryCache.protectedDataWillBecomeUnavailable()
        libraryCoordinator?.setForeground(false)
        recordingEdits?.setForeground(false)
    }

    /// A Library swipe can arrive while protected drafts are still restoring.
    /// Finish that restoration before accepting the pin intent so the action
    /// never appears to succeed while silently dropping the user's change.
    func setRecordingPinned(
        _ value: Bool,
        for reference: HarcMobileRecordingReference
    ) async -> Bool {
        guard let edits = recordingEdits,
              let library = libraryCoordinator else { return false }
        if !edits.isReady {
            await edits.start(
                coordinator: library,
                foreground: protectedLibraryCache.isCacheAccessAvailable
            )
        }
        return edits.setPinned(value, for: reference)
    }

    private static func rebaseRelocatedArtifactPaths(
        store: HarcTransferStore,
        locations: HarcMobileCaptureLocations,
        currentRoot: URL
    ) throws {
        let currentRoot = currentRoot.standardizedFileURL
        var staleRoots = Set<URL>()
        for outbox in try store.recordingOutboxes() {
            let stored = outbox.finalizedCapture.masterFileURL
                .standardizedFileURL
            let current = locations.finalizedMasterURL(
                recordingUUID: outbox.finalizedCapture.capture
                    .originRecordingID.recordingUUID
            ).standardizedFileURL
            guard stored != current,
                  !FileManager.default.fileExists(atPath: stored.path),
                  FileManager.default.fileExists(atPath: current.path)
            else { continue }
            let staleRoot = stored
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .standardizedFileURL
            staleRoots.insert(staleRoot)
        }
        for staleRoot in staleRoots where staleRoot != currentRoot {
            try store.rebaseLocalArtifactPaths(
                from: staleRoot,
                to: currentRoot
            )
        }
    }

    private static func applicationRoot(
        uiTestRootID: UUID?,
        resetUITestRoot: Bool
    ) throws -> URL {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let root: URL
        if let uiTestRootID {
            root = base
                .appendingPathComponent("HarcMobileUITests", isDirectory: true)
                .appendingPathComponent(
                    uiTestRootID.uuidString,
                    isDirectory: true
                )
        } else {
            root = base.appendingPathComponent(
                "HarcMobile",
                isDirectory: true
            )
        }
        if resetUITestRoot {
            guard uiTestRootID != nil else {
                throw HarcMobileUITestConfigurationError
                    .resetRootWithoutRootID
            }
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return root
    }

    private static func identityKeyService(uiTestRootID: UUID?) -> String {
        guard let uiTestRootID else {
            return "com.harc.Harc.mobile.installation-identity"
        }
        return "com.harc.Harc.mobile.installation-identity.ui-test.\(uiTestRootID.uuidString)"
    }

    private static func hasCaptureState(
        _ locations: HarcMobileCaptureLocations
    ) throws -> Bool {
        for directory in [locations.active, locations.finalized]
        where FileManager.default.fileExists(atPath: directory.path) {
            if try !FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            ).isEmpty {
                return true
            }
        }
        return false
    }

    private static func protectTransferState(
        root: URL,
        locations: ClientStoreLocations
    ) throws {
        let attributes = FoundationHarcMobileCaptureStorageAttributes()
        try attributes.applyAndVerify(.transferArtifact, to: root)
        let database = locations.transferDatabase
        for url in [
            database,
            URL(fileURLWithPath: database.path + "-wal"),
            URL(fileURLWithPath: database.path + "-shm"),
        ] where FileManager.default.fileExists(atPath: url.path) {
            try attributes.applyAndVerify(.transferArtifact, to: url)
        }
    }

#if DEBUG
    private static func seedLocalRecordingForUITesting(
        locations: HarcMobileCaptureLocations,
        deviceID: DeviceID,
        storageExhausted: Bool,
        durationSeconds: Int
    ) throws {
        let start = Date.now.addingTimeInterval(-Double(durationSeconds))
        let writer = try HarcMobileDurableMasterWriter(
            locations: locations, producingDeviceID: deviceID,
            captureStartedAt: start, captureStartedMonotonicNanoseconds: 1_000
        )
        // Canonical audio is signed 16-bit little-endian mono PCM at 16 kHz.
        // Alternate audible tone and silence so the real extracted envelope is visible.
        // Reuse the same one-second buffers so a longer playback fixture does
        // not multiply main-thread tone generation or allocate a full long WAV.
        var tone = Data(capacity: 32_000)
        for frame in 0..<16_000 {
            var sample = Int16(sin(2 * Double.pi * 440 * Double(frame) / 16_000) * 4_000).littleEndian
            withUnsafeBytes(of: &sample) { tone.append(contentsOf: $0) }
        }
        let silence = Data(repeating: 0, count: 32_000)
        for second in 0..<durationSeconds {
            try writer.appendCanonicalPCM(
                second.isMultiple(of: 2) ? tone : silence,
                endedAt: start.addingTimeInterval(Double(second + 1)),
                endedMonotonicNanoseconds: 1_000 + UInt64(second + 1) * 1_000_000_000
            )
        }
        _ = try writer.finalize(reason: storageExhausted ? .storageExhausted : .userStopped)
        // This optional finalization reason is synthetic UI coverage, not a disk-full drill.
        // Normal startup recovery validates the real bytes and registers the outbox.
    }
#endif

    @discardableResult
    func prepareLocalCapture(
        store: HarcTransferStore,
        locations: HarcMobileCaptureLocations,
        storageExhaustionAfterCanonicalBytesForTesting: UInt64? = nil,
        attributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes()
    ) throws -> [HarcMobileFinalizedMaster] {
        let report = try Self.recoverCapturesReport(
            store: store, locations: locations, attributes: attributes
        )
        rejectedCaptureMetadataFiles = report.rejectedMetadataFiles
        transferStore = store
        captureCoordinator = HarcMobileCaptureCoordinator(
            producingDeviceID: store.installationDeviceID,
            locations: locations,
            storageExhaustionAfterCanonicalBytesForTesting:
                storageExhaustionAfterCanonicalBytesForTesting,
            onCaptureActivityChanged: { [weak self] active in
                self?.localTranscription?.setCaptureActive(active)
            }
        ) { [weak self] master in
            guard let self, let store = self.transferStore else {
                throw CocoaError(.fileNoSuchFile)
            }
            let capture = try Self.finalizedCapture(master)
            _ = try store.persistFinalizedCapture(
                capture,
                masterFileURL: master.masterFileURL
            )
            self.transferCoordinator?.enqueue(master)
            self.localTranscription?.enqueue(HarcMobileTranscriptRequest(
                capture: capture, audioURL: master.masterFileURL
            ))
        }
        return report.masters
    }

    func transcribeLocalRecording(_ id: UUID) {
        guard let outbox = try? transferStore?.recordingOutboxes().first(where: {
            $0.finalizedCapture.capture.originRecordingID.recordingUUID == id
        }), outbox.finalizedCapture.masterFileState == .present else { return }
        localTranscription?.enqueue(HarcMobileTranscriptRequest(
            capture: outbox.finalizedCapture.capture,
            audioURL: outbox.finalizedCapture.masterFileURL
        ))
    }

    static func recoverCaptures(
        store: HarcTransferStore,
        locations: HarcMobileCaptureLocations,
        attributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes()
    ) throws -> [HarcMobileFinalizedMaster] {
        try recoverCapturesReport(store: store, locations: locations, attributes: attributes).masters
    }

    private static func recoverCapturesReport(
        store: HarcTransferStore,
        locations: HarcMobileCaptureLocations,
        attributes: any HarcMobileCaptureStorageAttributeApplying
    ) throws -> HarcMobileFinalizedMasterRecovery {
        let prefixes = try HarcMobileCaptureRecovery.recoverDurablePrefixes(
            locations: locations, attributes: attributes
        )
        for master in prefixes {
            _ = try store.persistFinalizedCapture(
                try finalizedCapture(master), masterFileURL: master.masterFileURL
            )
        }
        let known = Set(try store.recordingOutboxes().map {
            $0.finalizedCapture.capture.originRecordingID
        })
        let finalized = try HarcMobileCaptureRecovery.recoverUnregisteredFinalizedMasters(
            locations: locations, producingDeviceID: store.installationDeviceID,
            registeredOrigins: known,
            validateMaster: { _ = try finalizedCapture($0) },
            attributes: attributes
        )
        for master in finalized.masters {
            _ = try store.persistFinalizedCapture(
                try finalizedCapture(master), masterFileURL: master.masterFileURL
            )
        }
        return HarcMobileFinalizedMasterRecovery(
            masters: prefixes + finalized.masters,
            rejectedMetadataFiles: finalized.rejectedMetadataFiles
        )
    }

    static func finalizedCapture(
        _ master: HarcMobileFinalizedMaster
    ) throws -> FinalizedCapture {
        let reason: CaptureFinalizationReason = switch master.finalizationReason {
        case .userStopped: .userStopped
        case .systemEnded: .systemEnded
        case .recoveredDurablePrefix: .recoveredDurablePrefix
        case .storageExhausted: .storageExhausted
        case .writerFailure: .writerFailure
        }
        return try FinalizedCapture(
            producingDeviceID: master.producingDeviceID,
            originRecordingID: master.originRecordingID,
            captureStartedAt: master.captureStartedAt,
            captureEndedAt: master.captureEndedAt,
            captureStartedMonotonicNanoseconds:
                master.captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds:
                master.captureEndedMonotonicNanoseconds,
            finalizationReason: reason,
            totalCanonicalFrames: master.totalCanonicalFrames,
            totalCanonicalBytes: master.totalCanonicalBytes,
            canonicalPCMSHA256: master.canonicalPCMSHA256,
            discontinuities: master.discontinuities
        )
    }
}

private actor HarcMobileBackgroundTransferEventRelay {
    private weak var coordinator: HarcMobileTransferCoordinator?

    func attach(_ coordinator: HarcMobileTransferCoordinator) {
        self.coordinator = coordinator
    }

    func didFinish() async {
        await coordinator?.reconcileBackgroundUploads()
    }
}
