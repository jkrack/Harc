import CryptoKit
import Foundation
import HarcAudioMobile
import HarcCore
import HarcClientStore
import HarcClientTransport
import HarcDomain
import HarcIdentity
import HarcProtocol
import HarcTransfer
import Observation
import OSLog

struct HarcMobileLocalRecording: Identifiable, Equatable {
    enum TransferState: Equatable {
        case localOnly
        case transferring
        case retryNeeded
        case securityBlocked
        case committed
    }

    static let exportDisclosure =
        "Exporting hands this audio to the destination you choose. "
        + "That destination is outside your adopted Harc Host trust boundary. "
        + "Harc does not treat this export as synchronization."

    let id: UUID
    let originID: OriginRecordingID
    let startedAt: Date
    let duration: TimeInterval
    let masterFileURL: URL
    var canRetryDeniedUpload = false
    let transferState: TransferState
    let discontinuities: [CaptureDiscontinuity]
    let finalizationReason: CaptureFinalizationReason

    init(
        id: UUID,
        originID: OriginRecordingID,
        startedAt: Date,
        duration: TimeInterval,
        masterFileURL: URL,
        transferState: TransferState,
        discontinuities: [CaptureDiscontinuity],
        finalizationReason: CaptureFinalizationReason = .userStopped
    ) {
        self.id = id
        self.originID = originID
        self.startedAt = startedAt
        self.duration = duration
        self.masterFileURL = masterFileURL
        self.transferState = transferState
        self.discontinuities = discontinuities
        self.finalizationReason = finalizationReason
    }

    /// Reads device-owned masters independently of Host adoption, route, or cache.
    /// Transfer state is a badge, never a prerequisite for local playback.
    static func load(from store: HarcTransferStore) throws -> [Self] {
        try project(store.recordingOutboxes(), store: store)
    }

    static func project(_ outboxes: [StoredRecordingOutbox], store: HarcTransferStore? = nil) -> [Self] {
        outboxes.compactMap { outbox in
                guard outbox.finalizedCapture.masterFileState == .present,
                      FileManager.default.fileExists(
                        atPath: outbox.finalizedCapture.masterFileURL.path
                      ) else {
                    return nil
                }
                let capture = outbox.finalizedCapture.capture
                let transferState: HarcMobileLocalRecording.TransferState =
                    switch outbox.stateMachine.state {
                    case .localOnly:
                        .localOnly
                    case .failedRecoverable:
                        .retryNeeded
                    case .securityBlocked:
                        .securityBlocked
                    case .committed:
                        .committed
                    default:
                        .transferring
                    }
                var local = HarcMobileLocalRecording(
                    id: capture.originRecordingID.recordingUUID,
                    originID: capture.originRecordingID,
                    startedAt: capture.captureStartedAt,
                    duration: capture.captureEndedAt.timeIntervalSince(
                        capture.captureStartedAt
                    ),
                    masterFileURL:
                        outbox.finalizedCapture.masterFileURL,
                    transferState: transferState,
                    discontinuities: capture.discontinuities,
                    finalizationReason: capture.finalizationReason
                )
                if outbox.stateMachine.securityBlockReason == .authorizationDenied {
                    local.canRetryDeniedUpload = (try? store?.canRetryDeniedBackgroundUpload(for: local.originID)) == true
                }
                return local
            }
            .sorted { $0.startedAt > $1.startedAt }
    }
}

extension HarcMobileLocalRecording {
    /// Explicit user removal only after the exact durable receipt gate. Keep
    /// outbox, signed receipt, capture sidecar and immutable transfer provenance.
    static func removeVerifiedPlaybackCopy(_ recording: HarcMobileLocalRecording, store: HarcTransferStore) throws {
        guard let outbox = try store.recordingOutbox(for: recording.originID),
              outbox.stateMachine.state == .committed,
              outbox.integrityBlock == nil,
              outbox.finalizedCapture.masterFileURL == recording.masterFileURL,
              let receipt = try store.verifiedRecordingReceipt(for: recording.originID),
              receipt.canonicalPCMSHA256 == outbox.finalizedCapture.capture.canonicalPCMSHA256,
              receipt.totalCanonicalFrames == outbox.finalizedCapture.capture.totalCanonicalFrames,
              try store.requestCleanup(for: recording.originID).isEligible else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let url = recording.masterFileURL
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: url)
        try DurableFileIO.synchronizeDirectory(at: url.deletingLastPathComponent())
    }

}

/// Background completions are already durable. An event arriving during a
/// pass needs one follow-up read, even if hundreds arrive together. Only
/// the final pass can admit foreground retries.
@MainActor
final class HarcMobileBackgroundReconciliation {
    private final class Pass {
        var task: Task<Void, Never>?
        var followup: Task<Void, Never>?
        var started = false
    }
    private var tail: Pass?

    @discardableResult
    func request(
        reconcile: @escaping @MainActor () async throws -> Void,
        completed: @escaping @MainActor (Result<Void, any Error>) -> Void
    ) -> Task<Void, Never> {
        // A queued read covers all events before it starts. A running read
        // gets one successor. Later events can never extend an earlier
        // caller's wait beyond that successor.
        if let tail, !tail.started, let queued = tail.task { return queued }
        let predecessor = tail?.task
        let pass = Pass()
        let task = Task {
            await predecessor?.value
            pass.started = true
            let result: Result<Void, any Error>
            do {
                try await reconcile()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            guard tail === pass else { return }
            tail = nil
            completed(result)
        }
        pass.task = task
        tail?.followup = task
        tail = pass
        if predecessor != nil { return task }
        return Task {
            await task.value
            await pass.followup?.value
        }
    }
}

@MainActor
@Observable
final class HarcMobileTransferCoordinator {
    private static let logger = Logger(
        subsystem: "com.harc.HarcMobile",
        category: "host-transfer"
    )

    enum State: Equatable {
        case idle
        case encoding(recordingUUID: UUID)
        case waitingForPairing(pending: Int)
        case connecting(recordingUUID: UUID)
        case uploading(recordingUUID: UUID)
        case backgroundScheduled(recordingUUID: UUID, taskCount: Int)
        case uploaded(recordingUUID: UUID)
        case codecQualificationRequired(recordingUUID: UUID)
        case retryNeeded(recordingUUID: UUID, message: String)
        case securityBlocked(recordingUUID: UUID, message: String)
    }

    /// Read-only presentation of the unchanged production qualification gate.
    var isCodecQualifiedForTransfers: Bool {
        HarcMobileLosslessReleaseGate.selected == .cafALAC
    }

    private(set) var state: State = .idle
    private(set) var pendingCount = 0
    private(set) var localRevision = UUID()
    private(set) var localRecordings: [HarcMobileLocalRecording] = [] {
        didSet { localRevision = UUID() }
    }
    private(set) var localRecordingsError: String?

    private let identity: InstallationSigningIdentity
    private let store: HarcTransferStore
    private let locations: HarcMobileCaptureLocations
    private let routeURL: URL
    private let backgroundUploadClient: HarcBackgroundURLSessionUploadClientV1
    private var queue: ArraySlice<HarcMobileFinalizedMaster> = []
    private let storage = HarcMobileStorageWorker(label: "com.harc.mobile.transfer-storage")
    private let capture = HarcMobileEncodingGate()
    private var inventoryTask: Task<Void, Never>?
    private var snapshotID = UUID()
    private var rowLoads: [OriginRecordingID: UUID] = [:]
    private var needsInventory = false
    private var needsRetry = false
    private var isCaptureActive = false
    private var queuedOrigins = Set<OriginRecordingID>()
    private var worker: Task<Void, Never>?
    private let backgroundReconciliation = HarcMobileBackgroundReconciliation()

    init(
        identity: InstallationSigningIdentity,
        store: HarcTransferStore,
        locations: HarcMobileCaptureLocations,
        routeURL: URL,
        backgroundUploadClient: HarcBackgroundURLSessionUploadClientV1,
        initialRecordings: [HarcMobileLocalRecording]
    ) {
        self.identity = identity
        self.store = store
        self.locations = locations
        self.routeURL = routeURL
        self.backgroundUploadClient = backgroundUploadClient
        localRecordings = initialRecordings
    }

    func setCaptureActive(_ active: Bool) {
        guard active != isCaptureActive else { return }
        isCaptureActive = active
        capture.setActive(active)
        if !active { startWorkerIfNeeded() }
    }

    func enqueue(_ master: HarcMobileFinalizedMaster, row: HarcMobileLocalRecording?) {
        replaceLocalRecording(row, for: master.originRecordingID)
        guard queuedOrigins.insert(master.originRecordingID).inserted else {
            return
        }
        queue.append(master)
        pendingCount = max(pendingCount, queue.count)
        startWorkerIfNeeded()
    }

    private func replaceLocalRecording(_ row: HarcMobileLocalRecording?, for origin: OriginRecordingID) {
        rowLoads[origin] = nil
        if let index = localRecordings.firstIndex(where: { $0.originID == origin }) {
            guard localRecordings[index] != row else { return }
            if let row { localRecordings[index] = row } else { localRecordings.remove(at: index) }
        } else if let row {
            let index = localRecordings.firstIndex { $0.startedAt < row.startedAt } ?? localRecordings.endIndex
            localRecordings.insert(row, at: index)
        }
    }

    func retryPending() {
        needsRetry = true
        refreshLocalRecordings()
    }

    private struct Inventory: Sendable {
        let changedRows: [HarcMobileLocalRecording]?
        let candidates: [HarcMobileFinalizedMaster]
        let paired: Bool
    }

    nonisolated private static func inventory(
        store: HarcTransferStore, routeURL: URL, retry: Bool, previous: [HarcMobileLocalRecording]
    ) throws -> Inventory {
        let snapshot = try store.recordingOutboxes()
        let rows = HarcMobileLocalRecording.project(snapshot, store: store)
        let changedRows = rows == previous ? nil : rows
        guard retry else { return Inventory(changedRows: changedRows, candidates: [], paired: false) }
        let paired = try store.activeAdoption() != nil
        let background = try store.activeBackgroundUploadIDs()
        let deferred = try store.deferredBackgroundUploadIDs()
        let hasRelay = (try? HarcMobileHostRouteStore.load(from: routeURL).relay) != nil
        // This pass schedules candidates only. Re-read current authority,
        // persisted intent and integrity immediately before each attempt.
        let candidates = try snapshot.compactMap { item -> HarcMobileFinalizedMaster? in
            guard item.stateMachine.state != .committed, item.stateMachine.state != .securityBlocked,
                  item.integrityBlock == nil, item.finalizedCapture.masterFileState == .present,
                  item.uploadID.map(deferred.contains) != true,
                  !shouldDeferToBackgroundUpload(uploadID: item.uploadID,
                      backgroundManagedUploadIDs: background, hasRelayRoute: hasRelay) else { return nil }
            return try master(from: item.finalizedCapture)
        }
        return Inventory(changedRows: changedRows, candidates: candidates, paired: paired)
    }

    private func apply(_ inventory: Inventory, retry: Bool) {
        if let rows = inventory.changedRows {
            snapshotID = UUID()
            localRecordings = rows
        }
        localRecordingsError = nil
        guard retry else { return }
        pendingCount = inventory.candidates.count
        guard inventory.paired else {
            if pendingCount > 0 { state = .waitingForPairing(pending: pendingCount) }
            return
        }
        for master in inventory.candidates where queuedOrigins.insert(master.originRecordingID).inserted {
            queue.append(master)
        }
        startWorkerIfNeeded()
    }

    func retry(recordingUUID: UUID) {
        let origin = OriginRecordingID(
            deviceID: identity.deviceID,
            recordingUUID: recordingUUID
        )
        do {
            if let outbox = try store.recordingOutbox(for: origin), outbox.stateMachine.state == .securityBlocked {
                let master = try Self.master(from: outbox.finalizedCapture)
                guard try store.resumeSecurityBlockedBackgroundUpload(for: origin, requiringFreshGrant: true),
                      let resumed = try store.recordingOutbox(for: origin) else {
                    refreshLocalRecordings()
                    return
                }
                enqueue(master, row: HarcMobileLocalRecording.project([resumed], store: store).first)
            } else {
                retryPending()
            }
        } catch {
            state = .securityBlocked(
                recordingUUID: recordingUUID,
                message: Self.diagnosticMessage(error)
            )
            refreshLocalRecordings()
        }
    }

    func removeVerifiedLocalCopy(_ recording: HarcMobileLocalRecording) throws {
        do {
            try HarcMobileLocalRecording.removeVerifiedPlaybackCopy(recording, store: store)
            replaceLocalRecording(nil, for: recording.originID)
        } catch {
            // Even a directory synchronization failure can follow an unlink.
            refreshLocalRecording(recording.originID)
            throw error
        }
    }

    func refreshLocalRecordings() {
        needsInventory = true
        guard inventoryTask == nil else { return }
        inventoryTask = Task { [weak self] in
            guard let self else { return }
            defer { inventoryTask = nil }
            while needsInventory {
                let retry = needsRetry
                let revision = localRevision
                needsInventory = false
                needsRetry = false
                do {
                    let inventory = try await storage.perform { [store, routeURL, localRecordings] in
                        try Self.inventory(store: store, routeURL: routeURL, retry: retry, previous: localRecordings)
                    }
                    // A newly registered master or transfer completion wins
                    // over an older full scan. Retry intent survives coalescing.
                    guard revision == localRevision else {
                        needsInventory = true
                        needsRetry = needsRetry || retry
                        continue
                    }
                    apply(inventory, retry: retry)
                } catch {
                    localRecordingsError = error.localizedDescription
                    if retry {
                        state = .retryNeeded(recordingUUID: UUID(), message: error.localizedDescription)
                    }
                }
            }
        }
    }

    func refreshLocalRecording(_ origin: OriginRecordingID) {
        let request = UUID()
        rowLoads[origin] = request
        Task { [weak self, storage, store] in
            guard self?.rowLoads[origin] == request else { return }
            let snapshot = self?.snapshotID
            do {
                let row = try await storage.perform {
                    try store.recordingOutbox(for: origin).flatMap { HarcMobileLocalRecording.project([$0], store: store).first }
                }
                guard let self, rowLoads[origin] == request else { return }
                if snapshot != snapshotID {
                    // A newer snapshot won the race. Confirm only this row.
                    refreshLocalRecording(origin)
                    return
                }
                replaceLocalRecording(row, for: origin)
            } catch {
                guard let self, rowLoads[origin] == request else { return }
                rowLoads[origin] = nil
                localRecordingsError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func reconcileBackgroundUploads() -> Task<Void, Never> {
        backgroundReconciliation.request(
            reconcile: { [backgroundUploadClient] in
                let result = try await backgroundUploadClient
                    .reconcileAfterRelaunch()
#if DEBUG
                let reconciliation = result.storeReconciliation
                print(
                    "[Harc host-transfer] background reconciliation "
                    + "matched=\(reconciliation.matchedTasks.count) "
                    + "rescheduled=\(result.newlyScheduledTasks.count) "
                    + "refresh=\(result.batchesRequiringCapabilityRefresh.count)"
                )
#endif
            },
            completed: { [weak self] result in
                guard let self else { return }
                guard case .failure(let error) = result else {
                    retryPending()
                    return
                }
                // The wake owns the next pass after all its responses drain.
                if error as? HarcBackgroundURLSessionUploadError == .inventorySuperseded { return }
                refreshLocalRecordings()
                state = .retryNeeded(
                    recordingUUID: UUID(),
                    message: Self.diagnosticMessage(error)
                )
            }
        )
    }

    /// A background URLSession capability is intentionally minted for the
    /// Host's LAN-only `.local` endpoint. When the adoption also has an
    /// encrypted relay route, keep the recording eligible for a foreground
    /// retry: the connector may discover that only the relay is reachable.
    /// `scheduleInBackground` remains idempotent when the direct route wins.
    nonisolated static func shouldDeferToBackgroundUpload(
        uploadID: UploadID?,
        backgroundManagedUploadIDs: Set<UploadID>,
        hasRelayRoute: Bool
    ) -> Bool {
        guard !hasRelayRoute, let uploadID else { return false }
        return backgroundManagedUploadIDs.contains(uploadID)
    }

    private func startWorkerIfNeeded() {
        guard !isCaptureActive, worker == nil, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drainQueue()
        }
    }

    private func drainQueue() async {
        var restart = false
        defer {
            worker = nil
            if queue.isEmpty { queue = [] }
            if restart { startWorkerIfNeeded() }
        }
        do {
            try await HarcMobileTransferWorkQueue.drain(
                identity: { $0.originRecordingID },
                next: { self.isCaptureActive ? nil : self.queue.popFirst() },
                shouldAttempt: { master in
                    try await self.storage.perform { [store = self.store] in
                        try HarcMobileUploadPreparation.canAttempt(origin: master.originRecordingID, store: store)
                    }
                },
                process: { master in
                    Self.logger.info("Starting Host transfer retry")
#if DEBUG
                    let recordingID = master.originRecordingID.recordingUUID.uuidString
                    print("[Harc host-transfer] starting \(recordingID)")
#endif
                    let outcome = try await transfer(master)
                    queuedOrigins.remove(master.originRecordingID)
                    switch outcome {
                    case .committed:
                        pendingCount = max(0, pendingCount - 1)
                        state = .uploaded(
                            recordingUUID: master.originRecordingID.recordingUUID
                        )
                    case .backgroundScheduled(let taskCount):
                        state = .backgroundScheduled(
                            recordingUUID: master.originRecordingID.recordingUUID,
                            taskCount: taskCount
                        )
                    }
                    refreshLocalRecording(master.originRecordingID)
                },
                skipped: { master in
                    self.queuedOrigins.remove(master.originRecordingID)
                    self.pendingCount = max(self.queue.count, max(0, self.pendingCount - 1))
                    self.refreshLocalRecording(master.originRecordingID)
                },
                failed: { master, error in
                    if error is HarcMobileEncodingGate.Paused {
                        self.queue.append(master)
                        throw error
                    }
                    try self.handleTransferFailure(error, master: master)
                }
            )
        } catch HarcMobileEncodingGate.Paused.captureActive {
            // Chunk files remain protected and exact retries revalidate them.
            // If capture ended while the encoder was returning, restart now.
            restart = true
        } catch {
            // Global pairing/codec stops already rendered their visible state.
            // Leave remaining queue entries for a later explicit retry/wake.
        }
    }

    private func handleTransferFailure(
        _ error: any Error, master: HarcMobileFinalizedMaster
    ) throws {
        Self.logger.error("Host transfer failed")
        queuedOrigins.remove(master.originRecordingID)
        try HarcMobileTransferFailureAdapter.handle(
            error, origin: master.originRecordingID, store: store,
            report: { presentation in
                switch presentation {
                case .cancelled:
                    break
                case .waitingForPairing:
                    pendingCount = max(pendingCount, queue.count + 1)
                    state = .waitingForPairing(pending: pendingCount)
                case .codecQualificationRequired:
                    pendingCount = max(pendingCount, queue.count + 1)
                    state = .codecQualificationRequired(recordingUUID: master.originRecordingID.recordingUUID)
                case .securityBlocked(let message):
                    pendingCount = max(pendingCount, queue.count + 1)
                    state = .securityBlocked(recordingUUID: master.originRecordingID.recordingUUID, message: message)
                case .retryNeeded(let message):
                    state = .retryNeeded(recordingUUID: master.originRecordingID.recordingUUID, message: message)
                }
                refreshLocalRecording(master.originRecordingID)
            },
            persistenceFailure: { _ in
                Self.logger.error("Could not persist pairing-repair security stop")
            }
        )
    }

    private enum TransferOutcome {
        case committed
        case backgroundScheduled(taskCount: Int)
    }

    private func transfer(
        _ master: HarcMobileFinalizedMaster
    ) async throws -> TransferOutcome {
        state = .encoding(
            recordingUUID: master.originRecordingID.recordingUUID
        )
        guard HarcMobileLosslessReleaseGate.selected == .cafALAC else {
            throw HarcMobileTransferError.codecNotQualified
        }
        let locations = locations
        let gate = capture
        try gate.check()
        let artifacts: [HarcMobileEncodedChunkArtifact] = try await HarcMobileUploadPreparation.artifacts(
            origin: master.originRecordingID, store: store, storage: storage,
            encode: {
                try await self.storage.perform {
                    try gate.check()
                    return try HarcMobileALACChunkEncoder().encode(
                        master, locations: locations, beforeChunk: { try gate.check() }
                    )
                }
            }
        ) ?? []
        try gate.check()
        Self.logger.info("Host transfer artifacts are ready; opening the adopted Host session")
#if DEBUG
        print("[Harc host-transfer] artifacts ready; opening Host session")
#endif

        state = .connecting(
            recordingUUID: master.originRecordingID.recordingUUID
        )
        let opened: HarcMobileOpenedHostConnection
        do {
            opened = try await HarcMobileHostSessionConnector.open(
                identity: identity,
                store: store,
                routeURL: routeURL
            )
            Self.logger.info("Opened the adopted Host session")
#if DEBUG
            print("[Harc host-transfer] Host session opened")
#endif
        } catch HarcMobileHostSessionConnectorError.notPaired {
            throw HarcMobileTransferError.notPaired
        }
        let connection = opened.connection
        do {
            let plan = try HarcMobileUploadPreparation.plan(
                origin: master.originRecordingID, store: store,
                currentTrustTuple: AdoptedTrustTuple(
                    libraryID: opened.adoption.hostTrust.libraryID,
                    hostAuthorityID: opened.adoption.hostTrust.hostAuthorityID
                ),
                freshProfile: { try Self.frozenProfile(negotiated: opened.negotiated) },
                freshChunks: {
                    try artifacts.map { artifact in
                        let descriptor = try LogicalChunkDescriptor(
                            originRecordingID: master.originRecordingID,
                            chunkID: Self.chunkID(
                                origin: master.originRecordingID,
                                index: artifact.chunkIndex
                            ),
                            chunkIndex: artifact.chunkIndex,
                            canonicalStartFrame: artifact.canonicalStartFrame,
                            canonicalFrameCount: artifact.canonicalFrameCount,
                            encoding: .cafALAC,
                            encodedByteLength: artifact.encodedByteLength,
                            encodedSHA256: try EncodedChunkSHA256(
                                artifact.encodedSHA256
                            ),
                            canonicalDecodedByteLength:
                                artifact.canonicalDecodedByteLength,
                            canonicalDecodedSHA256: try CanonicalPCMHash(
                                artifact.canonicalDecodedSHA256
                            )
                        )
                        return try HarcForegroundEncodedChunk(
                            descriptor: descriptor,
                            encodedFileURL: artifact.encodedFileURL
                        )
                    }
                }
            )
            guard plan.frozenProfile.encoding == .cafALAC,
                  plan.frozenProfile.purpose == .production else {
                throw HarcForegroundRecordingOutboxError.securityBindingMismatch(field: "productionUploadProfile")
            }
            state = .uploading(
                recordingUUID: master.originRecordingID.recordingUUID
            )
            let uploader = HarcForegroundRecordingOutboxCoordinator(
                store: store,
                transport: connection,
                diagnosticSink: { event in
#if DEBUG
                    print("[Harc host-transfer] stage=\(event.stage.rawValue)")
#endif
                }
            )
            if opened.path == .encryptedRelay {
                Self.logger.info(
                    "Uploading through the end-to-end encrypted relay session"
                )
                _ = try await uploader.drive(
                    plan,
                    openedSession: opened.session,
                    deviceSigner: identity
                )
                try await connection.shutdownGracefully()
                return .committed
            }
            let result = try await uploader.scheduleInBackground(
                plan,
                openedSession: opened.session,
                deviceSigner: identity,
                batchPreparer: HarcMobileBackgroundBatchPreparer(
                    locations: locations
                ),
                scheduler: backgroundUploadClient
            )
            try await connection.shutdownGracefully()
            switch result {
            case .committed:
                return .committed
            case .scheduled(let identities):
                return .backgroundScheduled(taskCount: identities.count)
            }
        } catch {
            await connection.shutdownImmediately()
            throw error
        }
    }

    private static func frozenProfile(
        negotiated: HarcValidatedNegotiatedCapabilitiesV1
    ) throws -> FrozenUploadProfile {
        let protocolVersion = try TransferProtocolVersion(
            minor: negotiated.protocolVersion.minor
        )
        let capabilities = try negotiated.selectedFeatureIDs
            .map(TransferCapabilityID.init)
            .sorted()
        let negotiatedDigest = try NegotiatedCapabilitiesSHA256(
            negotiated.exactSHA256
        )
        let provisional = try FrozenUploadProfile(
            protocolVersion: protocolVersion,
            encoding: negotiated.encoding,
            requiredCapabilities: capabilities,
            negotiatedCapabilitiesSHA256: negotiatedDigest,
            profileSHA256: try UploadProfileSHA256(
                Data(repeating: 0, count: 32)
            ),
            purpose: .production
        )
        let exact = try HarcExactProtobufPayload(
            serializingOnce: Harc_V1_UploadProfileV1(provisional)
        )
        return try FrozenUploadProfile(
            protocolVersion: protocolVersion,
            encoding: negotiated.encoding,
            requiredCapabilities: capabilities,
            negotiatedCapabilitiesSHA256: negotiatedDigest,
            profileSHA256: try UploadProfileSHA256(
                HarcSignedEnvelopeV1.payloadDigest(exact.exactBytes)
            ),
            purpose: .production
        )
    }

    private static func chunkID(
        origin: OriginRecordingID,
        index: UInt32
    ) -> ChunkID {
        var input = Data("harc-mobile-chunk-id-v1".utf8)
        input.append(origin.deviceID.rawBytes)
        input.append(Data(origin.recordingUUID.uuidString.lowercased().utf8))
        var bigEndianIndex = index.bigEndian
        withUnsafeBytes(of: &bigEndianIndex) { input.append(contentsOf: $0) }
        var bytes = Array(SHA256.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let uuid = bytes.withUnsafeBufferPointer { buffer in
            UUID(uuidString: NSUUID(uuidBytes: buffer.baseAddress!).uuidString)!
        }
        return ChunkID(uuid)
    }

    private static func diagnosticMessage(_ error: any Error) -> String {
        HarcMobileTransferFailureAdapter.diagnosticMessage(error)
    }

    nonisolated private static func master(
        from stored: StoredFinalizedCapture
    ) throws -> HarcMobileFinalizedMaster {
        let capture = stored.capture
        let reason: HarcMobileCaptureFinalizationReason =
            switch capture.finalizationReason {
            case .userStopped: .userStopped
            case .systemEnded: .systemEnded
            case .recoveredDurablePrefix: .recoveredDurablePrefix
            case .storageExhausted: .storageExhausted
            case .writerFailure: .writerFailure
            }
        return try HarcMobileFinalizedMaster(
            producingDeviceID: capture.producingDeviceID,
            originRecordingID: capture.originRecordingID,
            masterFileURL: stored.masterFileURL,
            captureStartedAt: capture.captureStartedAt,
            captureEndedAt: capture.captureEndedAt,
            captureStartedMonotonicNanoseconds:
                capture.captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds:
                capture.captureEndedMonotonicNanoseconds,
            finalizationReason: reason,
            totalCanonicalFrames: capture.totalCanonicalFrames,
            canonicalPCMSHA256: capture.canonicalPCMSHA256,
            discontinuities: capture.discontinuities
        )
    }
}

/// CAF/ALAC selection for the physical delivery candidate. Qualification evidence
/// must identify this exact build before it is distributed as a qualified release.
enum HarcMobileLosslessReleaseGate {
    #if HARC_MOBILE_QUALIFIED_CAF_ALAC
    static let selected: LosslessEncodingConfiguration? = .cafALAC
    #else
    static let selected: LosslessEncodingConfiguration? = nil
    #endif
}
