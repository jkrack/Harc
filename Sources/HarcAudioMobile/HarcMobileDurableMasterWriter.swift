import CryptoKit
import Darwin
import Foundation
import HarcDomain

public enum HarcMobileCaptureFinalizationReason: String, Codable, Sendable {
    case userStopped
    case systemEnded
    case recoveredDurablePrefix
    case storageExhausted
    case writerFailure
}

public struct HarcMobileFinalizedMaster: Codable, Equatable, Sendable {
    public let producingDeviceID: DeviceID
    public let originRecordingID: OriginRecordingID
    public let masterFileURL: URL
    public let captureStartedAt: Date
    public let captureEndedAt: Date
    public let captureStartedMonotonicNanoseconds: UInt64
    public let captureEndedMonotonicNanoseconds: UInt64
    public let finalizationReason: HarcMobileCaptureFinalizationReason
    public let totalCanonicalFrames: UInt64
    public let canonicalPCMSHA256: CanonicalPCMHash
    public let discontinuities: [CaptureDiscontinuity]

    public var totalCanonicalBytes: UInt64 { totalCanonicalFrames * 2 }

    public init(
        producingDeviceID: DeviceID,
        originRecordingID: OriginRecordingID,
        masterFileURL: URL,
        captureStartedAt: Date,
        captureEndedAt: Date,
        captureStartedMonotonicNanoseconds: UInt64,
        captureEndedMonotonicNanoseconds: UInt64,
        finalizationReason: HarcMobileCaptureFinalizationReason,
        totalCanonicalFrames: UInt64,
        canonicalPCMSHA256: CanonicalPCMHash,
        discontinuities: [CaptureDiscontinuity]
    ) throws {
        guard producingDeviceID == originRecordingID.deviceID,
              masterFileURL.isFileURL,
              captureEndedAt >= captureStartedAt,
              captureEndedMonotonicNanoseconds
                >= captureStartedMonotonicNanoseconds,
              totalCanonicalFrames > 0,
              totalCanonicalFrames <= UInt64(UInt32.max / 2),
              discontinuities.allSatisfy({
                  $0.recordingID == originRecordingID
                    && $0.affectedFrames.endFrameExclusive
                        <= totalCanonicalFrames
              }) else {
            throw HarcMobileCaptureStorageError.invalidCanonicalBytes
        }
        self.producingDeviceID = producingDeviceID
        self.originRecordingID = originRecordingID
        self.masterFileURL = masterFileURL.standardizedFileURL
        self.captureStartedAt = captureStartedAt
        self.captureEndedAt = captureEndedAt
        self.captureStartedMonotonicNanoseconds =
            captureStartedMonotonicNanoseconds
        self.captureEndedMonotonicNanoseconds =
            captureEndedMonotonicNanoseconds
        self.finalizationReason = finalizationReason
        self.totalCanonicalFrames = totalCanonicalFrames
        self.canonicalPCMSHA256 = canonicalPCMSHA256
        self.discontinuities = discontinuities
    }
}

private enum CaptureMetadataLimits {
    static let bytes = 1_048_576
    static let discontinuities = 4_096
    static let liveDiscontinuities = discontinuities - 2

    // The variable-length routes are already in the encoded checkpoint.
    // Reserve 1 KiB each for two route-free V1 repair markers and 2 KiB
    // for the fixed fields (including the escaped digest). Count the actual
    // encoded URL separately. Existing readers retain their full limits.
    static let repairOverhead = 4 * 1_024
}

private struct HarcMobileCaptureCheckpoint: Codable, Equatable, Sendable {
    static let version = 1

    let version: Int
    let producingDeviceID: DeviceID
    let originRecordingID: OriginRecordingID
    let captureStartedAt: Date
    let captureStartedMonotonicNanoseconds: UInt64
    let durableEndedAt: Date
    let durableEndedMonotonicNanoseconds: UInt64
    let durableCanonicalFrames: UInt64
    let discontinuities: [CaptureDiscontinuity]
}

/// Serial durable writer for Harc's canonical mobile master.
///
/// Callers own serialization. The active file is a validly shaped WAV with a
/// placeholder header and append-only canonical PCM. At most five seconds of
/// PCM may follow the durable checkpoint. Recovery truncates later bytes
/// before publishing a finalized master.
public final class HarcMobileDurableMasterWriter {
    public static let canonicalSampleRate: UInt32 = 16_000
    public static let checkpointFrames: UInt64 = 5 * 16_000
    private static let nanosecondsPerFrame = 1_000_000_000 / UInt64(canonicalSampleRate)
    private static let wavHeaderBytes: UInt64 = 44

    public let producingDeviceID: DeviceID
    public let originRecordingID: OriginRecordingID
    public let captureStartedAt: Date
    public let captureStartedMonotonicNanoseconds: UInt64

    private let locations: HarcMobileCaptureLocations
    private let attributes: any HarcMobileCaptureStorageAttributeApplying
    private let storageExhaustionAfterCanonicalBytesForTesting: UInt64?
    private let partialURL: URL
    private let checkpointURL: URL
    private let checkpointByteLimit: Int
    private var descriptor: Int32
    private var hasher = SHA256()
    private var totalFrames: UInt64 = 0
    private var durableFrames: UInt64 = 0
    /// Complete writes on the serial queue, including any uncheckpointed tail.
    public var acceptedCanonicalFrameCount: UInt64 { totalFrames }
    /// Read only on the writer's serial queue. Advances only after the audio,
    /// checkpoint file, attributes and containing directory have synchronized.
    public var durableCanonicalFrameCount: UInt64 { durableFrames }
    private var lastEndedAt: Date
    private var lastEndedMonotonicNanoseconds: UInt64
    private var discontinuities: [CaptureDiscontinuity] = []
    private var pendingInputGaps: [CaptureDiscontinuity] = []
    private var closed = false

    enum CheckpointStage: CaseIterable {
        case beforeAudioSync, beforePublication, afterPublication
    }
    var checkpointFaultForTesting: ((CheckpointStage, UInt64) throws -> Void)?

    public init(
        locations: HarcMobileCaptureLocations,
        producingDeviceID: DeviceID,
        recordingUUID: UUID = UUID(),
        captureStartedAt: Date = Date(),
        captureStartedMonotonicNanoseconds: UInt64,
        attributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes(),
        storageExhaustionAfterCanonicalBytesForTesting: UInt64? = nil
    ) throws {
        if let quota = storageExhaustionAfterCanonicalBytesForTesting {
            guard quota >= Self.checkpointFrames * 2,
                  quota.isMultiple(of: 2) else {
                throw HarcMobileCaptureStorageError.invalidCanonicalBytes
            }
        }
        self.locations = locations
        self.attributes = attributes
        self.storageExhaustionAfterCanonicalBytesForTesting =
            storageExhaustionAfterCanonicalBytesForTesting
        self.producingDeviceID = producingDeviceID
        originRecordingID = OriginRecordingID(
            deviceID: producingDeviceID,
            recordingUUID: recordingUUID
        )
        self.captureStartedAt = captureStartedAt
        self.captureStartedMonotonicNanoseconds =
            captureStartedMonotonicNanoseconds
        lastEndedAt = captureStartedAt
        lastEndedMonotonicNanoseconds = captureStartedMonotonicNanoseconds
        partialURL = locations.partialMasterURL(recordingUUID: recordingUUID)
        checkpointURL = locations.checkpointURL(recordingUUID: recordingUUID)
        let finalURL = locations.finalizedMasterURL(
            recordingUUID: recordingUUID
        ).standardizedFileURL
        let urlBytes = try JSONEncoder().encode(finalURL).count
        checkpointByteLimit = CaptureMetadataLimits.bytes
            - CaptureMetadataLimits.repairOverhead - urlBytes

        try locations.prepare(attributes: attributes)
        descriptor = try HarcMobileCaptureFileSystem.createExclusiveFile(
            partialURL
        )
        do {
            try HarcMobileCaptureFileSystem.writeAll(
                Data(repeating: 0, count: Int(Self.wavHeaderBytes)),
                to: descriptor
            )
            try attributes.applyAndVerify(.activeMaster, to: partialURL)
            try checkpoint(force: true)
        } catch {
            Darwin.close(descriptor)
            closed = true
            throw error
        }
    }

    deinit {
        if !closed { Darwin.close(descriptor) }
    }

    /// A failed write can already have published earlier slices of this
    /// buffer. Recover its durable prefix instead of retrying the append.
    public func appendCanonicalPCM(
        _ bytes: Data,
        endedAt: Date,
        endedMonotonicNanoseconds: UInt64
    ) throws {
        guard !closed else {
            throw HarcMobileCaptureStorageError.writerClosed
        }
        guard !bytes.isEmpty,
              bytes.count.isMultiple(of: 2),
              endedAt >= lastEndedAt,
              endedMonotonicNanoseconds >= lastEndedMonotonicNanoseconds else {
            throw HarcMobileCaptureStorageError.invalidCanonicalBytes
        }
        let addedFrames = UInt64(bytes.count / 2)
        let newFrames = totalFrames.addingReportingOverflow(addedFrames)
        guard !newFrames.overflow,
              newFrames.partialValue <= UInt64((UInt32.max - 36) / 2) else {
            throw HarcMobileCaptureStorageError.invalidCanonicalBytes
        }
        do {
            var remaining = bytes
            while !remaining.isEmpty {
                // Bound the write itself. Even a short write or a crash before
                // publication cannot leave more than one interval at risk.
                let room = Self.checkpointFrames - (totalFrames - durableFrames)
                var count = min(room, UInt64(remaining.count / 2))
                if let quota = storageExhaustionAfterCanonicalBytesForTesting {
                    count = min(count, quota / 2 - totalFrames)
                    guard count > 0 else {
                        throw HarcMobileCaptureStorageError.posix(
                            operation: "captureQualificationQuota", code: ENOSPC
                        )
                    }
                }
                let slice = remaining.prefix(Int(count * 2))
                try HarcMobileCaptureFileSystem.writeAll(slice, to: descriptor)
                hasher.update(data: slice)
                totalFrames += count
                remaining = remaining.dropFirst(slice.count)

                // Anchor each cut to the supplied end, never to I/O time.
                // Queued buffers can drain faster than their PCM duration.
                let tailFrames = UInt64(remaining.count / 2)
                let tailNanos = tailFrames * Self.nanosecondsPerFrame
                let tailSeconds = Double(tailFrames) / Double(Self.canonicalSampleRate)
                lastEndedAt = max(lastEndedAt, endedAt.addingTimeInterval(-tailSeconds))
                lastEndedMonotonicNanoseconds = endedMonotonicNanoseconds - min(
                    tailNanos, endedMonotonicNanoseconds - lastEndedMonotonicNanoseconds
                )
                if totalFrames - durableFrames == Self.checkpointFrames || inputGapReached {
                    try checkpoint(force: false)
                }
            }
        } catch {
            // The descriptor can contain a partial sample, or a whole slice
            // whose checkpoint failed. Only prefix repair is safe from here.
            Darwin.close(descriptor)
            closed = true
            throw error
        }
    }

    /// A gap can be known before its pre-gap PCM leaves the converter.
    /// Keep the marker out of shorter prefixes and include it atomically in
    /// the first checkpoint that reaches its boundary.
    public func stageBufferOverrun(
        afterBufferedFrames buffered: UInt64, at wallTime: Date, monotonic: UInt64
    ) throws {
        guard !closed else { throw HarcMobileCaptureStorageError.writerClosed }
        let (boundary, overflow) = totalFrames.addingReportingOverflow(buffered)
        guard discontinuities.count + pendingInputGaps.count
                < CaptureMetadataLimits.liveDiscontinuities else {
            throw HarcMobileCaptureStorageError.metadataCapacityExceeded
        }
        guard !overflow,
              boundary >= (pendingInputGaps.last?.affectedFrames.startFrame ?? totalFrames) else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint("buffer overrun")
        }
        pendingInputGaps.append(try CaptureDiscontinuity(
            recordingID: originRecordingID, monotonicTimeNanoseconds: monotonic,
            wallTime: wallTime, reason: .bufferOverrun,
            affectedFrames: CanonicalFrameRange(startFrame: boundary, endFrameExclusive: boundary),
            canonicalizationPolicy: .annotateGapWithoutInsertedSilence
        ))
    }

    private var inputGapReached: Bool {
        guard let first = pendingInputGaps.first else { return false }
        return first.affectedFrames.startFrame <= totalFrames
    }

    private func includeReachedInputGaps() throws {
        while inputGapReached {
            try includeDiscontinuity(pendingInputGaps[0])
            pendingInputGaps.removeFirst()
        }
    }

    public func recordDiscontinuity(
        _ discontinuity: CaptureDiscontinuity
    ) throws {
        guard !closed else { throw HarcMobileCaptureStorageError.writerClosed }
        try includeReachedInputGaps()
        guard pendingInputGaps.isEmpty else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint("undrained input")
        }
        try includeDiscontinuity(discontinuity)
        try checkpoint(force: true)
    }

    private func includeDiscontinuity(_ discontinuity: CaptureDiscontinuity) throws {
        guard discontinuities.count < CaptureMetadataLimits.liveDiscontinuities else {
            throw HarcMobileCaptureStorageError.metadataCapacityExceeded
        }
        guard discontinuity.recordingID == originRecordingID,
              discontinuity.affectedFrames.endFrameExclusive <= totalFrames,
              discontinuities.last.map({
                  ($0.monotonicTimeNanoseconds, $0.wallTime)
                    <= (discontinuity.monotonicTimeNanoseconds, discontinuity.wallTime)
              }) ?? true else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(
                "discontinuity"
            )
        }
        discontinuities.append(discontinuity)
        // Neither a split nor a recovery marker can precede the route or
        // interruption event already included in this checkpoint.
        lastEndedAt = max(lastEndedAt, discontinuity.wallTime)
        lastEndedMonotonicNanoseconds = max(
            lastEndedMonotonicNanoseconds, discontinuity.monotonicTimeNanoseconds
        )
    }

    public func checkpointNow() throws {
        try checkpoint(force: true)
    }

    /// Removes a recording that never received a canonical frame. This is the
    /// only in-process discard path; nonempty durable prefixes always remain
    /// recoverable.
    @discardableResult
    public func abandonIfEmpty() throws -> Bool {
        guard !closed else {
            throw HarcMobileCaptureStorageError.writerClosed
        }
        guard totalFrames == 0 else { return false }
        guard Darwin.close(descriptor) == 0 else {
            throw HarcMobileCaptureFileSystem.posix("close", errno)
        }
        closed = true
        for url in [partialURL, checkpointURL]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        try HarcMobileCaptureFileSystem.synchronizeDirectory(locations.active)
        return true
    }

    public func finalize(
        reason: HarcMobileCaptureFinalizationReason
    ) throws -> HarcMobileFinalizedMaster {
        guard !closed else {
            throw HarcMobileCaptureStorageError.writerClosed
        }
        guard totalFrames > 0 else {
            throw HarcMobileCaptureStorageError.invalidCanonicalBytes
        }
        guard (pendingInputGaps.last?.affectedFrames.startFrame ?? 0) <= totalFrames else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint("undrained input")
        }
        try checkpoint(force: true)
        let hash = try CanonicalPCMHash(Data(hasher.finalize()))
        try Self.writeWAVHeader(totalFrames: totalFrames, to: descriptor)
        try HarcMobileCaptureFileSystem.synchronize(descriptor)
        try HarcMobileCaptureFileSystem.validateRegularFile(
            descriptor,
            expectedURL: partialURL
        )
        guard Darwin.close(descriptor) == 0 else {
            throw HarcMobileCaptureFileSystem.posix("close", errno)
        }
        closed = true

        let finalURL = locations.finalizedMasterURL(
            recordingUUID: originRecordingID.recordingUUID
        )
        try HarcMobileCaptureFileSystem.renameExclusive(
            from: partialURL,
            to: finalURL
        )
        try attributes.applyAndVerify(.transferArtifact, to: finalURL)
        let result = try HarcMobileFinalizedMaster(
            producingDeviceID: producingDeviceID,
            originRecordingID: originRecordingID,
            masterFileURL: finalURL,
            captureStartedAt: captureStartedAt,
            captureEndedAt: lastEndedAt,
            captureStartedMonotonicNanoseconds:
                captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds:
                lastEndedMonotonicNanoseconds,
            finalizationReason: reason,
            totalCanonicalFrames: totalFrames,
            canonicalPCMSHA256: hash,
            discontinuities: discontinuities
        )
        try Self.persistFinalizedMetadata(
            result,
            locations: locations,
            attributes: attributes
        )
        try FileManager.default.removeItem(at: checkpointURL)
        try HarcMobileCaptureFileSystem.synchronizeDirectory(locations.active)
        return result
    }

    private func checkpoint(force: Bool) throws {
        guard !closed else { throw HarcMobileCaptureStorageError.writerClosed }
        guard force || totalFrames > durableFrames else { return }
        try includeReachedInputGaps()
        try checkpointFaultForTesting?(.beforeAudioSync, totalFrames)
        try HarcMobileCaptureFileSystem.synchronize(descriptor)
        let checkpoint = HarcMobileCaptureCheckpoint(
            version: Self.checkpointVersion,
            producingDeviceID: producingDeviceID,
            originRecordingID: originRecordingID,
            captureStartedAt: captureStartedAt,
            captureStartedMonotonicNanoseconds:
                captureStartedMonotonicNanoseconds,
            durableEndedAt: lastEndedAt,
            durableEndedMonotonicNanoseconds:
                lastEndedMonotonicNanoseconds,
            durableCanonicalFrames: totalFrames,
            discontinuities: discontinuities
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(checkpoint)
        guard data.count <= checkpointByteLimit else {
            throw HarcMobileCaptureStorageError.metadataCapacityExceeded
        }
        try checkpointFaultForTesting?(.beforePublication, totalFrames)
        try HarcMobileCaptureFileSystem.atomicWrite(data, to: checkpointURL)
        try checkpointFaultForTesting?(.afterPublication, totalFrames)
        try attributes.applyAndVerify(.transferArtifact, to: checkpointURL)
        try HarcMobileCaptureFileSystem.synchronizeDirectory(locations.active)
        durableFrames = totalFrames
    }

    private static var checkpointVersion: Int {
        HarcMobileCaptureCheckpoint.version
    }

    fileprivate static func persistFinalizedMetadata(
        _ result: HarcMobileFinalizedMaster,
        locations: HarcMobileCaptureLocations,
        attributes: any HarcMobileCaptureStorageAttributeApplying
    ) throws {
        let metadataURL = locations.finalized
            .appendingPathComponent(
                "\(result.originRecordingID.recordingUUID.uuidString.lowercased()).capture.json"
            )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(result)
        guard result.discontinuities.count <= CaptureMetadataLimits.discontinuities,
              data.count <= CaptureMetadataLimits.bytes else {
            throw HarcMobileCaptureStorageError.metadataCapacityExceeded
        }
        try HarcMobileCaptureFileSystem.atomicWrite(data, to: metadataURL)
        try attributes.applyAndVerify(.transferArtifact, to: metadataURL)
        try HarcMobileCaptureFileSystem.synchronizeDirectory(locations.finalized)
    }

    fileprivate static func writeWAVHeader(
        totalFrames: UInt64,
        to descriptor: Int32
    ) throws {
        try HarcMobileCaptureFileSystem.pwriteAll(
            wavHeader(totalFrames: totalFrames), to: descriptor, offset: 0
        )
    }

    fileprivate static func wavHeader(totalFrames: UInt64) throws -> Data {
        let pcmBytes = totalFrames * 2
        guard pcmBytes <= UInt64(UInt32.max - 36) else {
            throw HarcMobileCaptureStorageError.invalidCanonicalBytes
        }
        var bytes = Data()
        bytes.append(Data("RIFF".utf8))
        bytes.appendLittleEndian(UInt32(pcmBytes + 36))
        bytes.append(Data("WAVEfmt ".utf8))
        bytes.appendLittleEndian(UInt32(16))
        bytes.appendLittleEndian(UInt16(1))
        bytes.appendLittleEndian(UInt16(1))
        bytes.appendLittleEndian(Self.canonicalSampleRate)
        bytes.appendLittleEndian(Self.canonicalSampleRate * 2)
        bytes.appendLittleEndian(UInt16(2))
        bytes.appendLittleEndian(UInt16(16))
        bytes.append(Data("data".utf8))
        bytes.appendLittleEndian(UInt32(pcmBytes))
        precondition(bytes.count == Int(Self.wavHeaderBytes))
        return bytes
    }

    func simulateProcessTerminationForTesting() throws {
        guard !closed else { return }
        guard Darwin.close(descriptor) == 0 else {
            throw HarcMobileCaptureFileSystem.posix("close", errno)
        }
        closed = true
    }

    /// Closes a failed live writer and publishes only the last synchronized
    /// checkpoint. Bytes accepted after that checkpoint are truncated by the
    /// same repair path used after jetsam or process termination, so a partial
    /// write can never become an apparently valid tail.
    public func recoverDurablePrefixAfterFailure(
        reason: HarcMobileCaptureFinalizationReason
    ) throws -> HarcMobileFinalizedMaster? {
        if !closed {
            guard Darwin.close(descriptor) == 0 else {
                throw HarcMobileCaptureFileSystem.posix("close", errno)
            }
            closed = true
        }
        return try HarcMobileCaptureRecovery.recover(
            checkpointURL: checkpointURL,
            locations: locations,
            attributes: attributes,
            finalizationReason: reason,
            precedingDiscontinuityReason: .writerFailure
        )
    }
}

public struct HarcMobileFinalizedMasterRecovery: Equatable, Sendable {
    public let masters: [HarcMobileFinalizedMaster]
    /// Artifacts are excluded from admission and preserved in place for repair.
    public let rejectedMetadataFiles: [URL]

    public init(masters: [HarcMobileFinalizedMaster], rejectedMetadataFiles: [URL]) {
        self.masters = masters
        self.rejectedMetadataFiles = rejectedMetadataFiles
    }
}

public enum HarcMobileCaptureRecovery {
    /// Reconnects finalized, protected masters to the durable outbox after a
    /// process/SQLite failure between filesystem finalization and store insert.
    /// Known origins are skipped: committed cleanup must never resurrect audio,
    /// and ordinary launch must not rehash every previously registered master.
    public static func recoverUnregisteredFinalizedMasters(
        locations: HarcMobileCaptureLocations,
        producingDeviceID: DeviceID,
        registeredOrigins: Set<OriginRecordingID>,
        validateMaster: (HarcMobileFinalizedMaster) throws -> Void = { _ in },
        attributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes()
    ) throws -> HarcMobileFinalizedMasterRecovery {
        // Directory setup/enumeration failures remain fatal. Individual orphan
        // failures must not disable healthy local audio or a fresh capture.
        try locations.prepare(attributes: attributes)
        let metadataFiles = try FileManager.default.contentsOfDirectory(
            at: locations.finalized, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.lastPathComponent.hasSuffix(".capture.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var masters: [HarcMobileFinalizedMaster] = []
        var rejected: [URL] = []
        for metadataURL in metadataFiles {
            do {
                if let master = try recoverFinalizedMaster(
                    metadataURL: metadataURL, locations: locations,
                    producingDeviceID: producingDeviceID,
                    registeredOrigins: registeredOrigins, attributes: attributes
                ) {
                    // The app's transfer-domain admission rules belong inside
                    // this artifact boundary, before durable outbox insertion.
                    try validateMaster(master)
                    masters.append(master)
                }
            } catch {
                // Logical quarantine only: leave every rejected byte in place.
                rejected.append(metadataURL)
            }
        }
        return HarcMobileFinalizedMasterRecovery(
            masters: masters, rejectedMetadataFiles: rejected
        )
    }

    private static func recoverFinalizedMaster(
        metadataURL: URL,
        locations: HarcMobileCaptureLocations,
        producingDeviceID: DeviceID,
        registeredOrigins: Set<OriginRecordingID>,
        attributes: any HarcMobileCaptureStorageAttributeApplying
    ) throws -> HarcMobileFinalizedMaster? {
        let name = metadataURL.lastPathComponent
        guard let uuid = UUID(uuidString: String(name.dropLast(".capture.json".count))),
              name == uuid.uuidString.lowercased() + ".capture.json" else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(name)
        }
        let origin = OriginRecordingID(deviceID: producingDeviceID, recordingUUID: uuid)
        guard !registeredOrigins.contains(origin) else { return nil }
        let descriptor = try HarcMobileCaptureFileSystem.openExistingRegularFile(
            metadataURL, flags: O_RDONLY
        )
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_size > 0, info.st_size <= CaptureMetadataLimits.bytes else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(name)
        }
        let data = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            .read(upToCount: CaptureMetadataLimits.bytes + 1) ?? Data()
        guard data.count == Int(info.st_size) else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(name)
        }
        try HarcMobileCaptureFileSystem.validateRegularFile(descriptor, expectedURL: metadataURL)
        let decoded = try JSONDecoder().decode(HarcMobileFinalizedMaster.self, from: data)
        let currentURL = locations.finalizedMasterURL(recordingUUID: uuid)
        guard decoded.originRecordingID == origin,
              decoded.producingDeviceID == producingDeviceID,
              decoded.masterFileURL.isFileURL,
              decoded.masterFileURL.lastPathComponent == currentURL.lastPathComponent,
              decoded.discontinuities.count <= CaptureMetadataLimits.discontinuities else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(name)
        }
        // Re-run construction invariants; synthesized Codable decoding does
        // not call this initializer. Derive the path from the current safe
        // container, never from the persisted absolute URL after an update.
        let master = try HarcMobileFinalizedMaster(
            producingDeviceID: decoded.producingDeviceID,
            originRecordingID: decoded.originRecordingID,
            masterFileURL: currentURL,
            captureStartedAt: decoded.captureStartedAt,
            captureEndedAt: decoded.captureEndedAt,
            captureStartedMonotonicNanoseconds: decoded.captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds: decoded.captureEndedMonotonicNanoseconds,
            finalizationReason: decoded.finalizationReason,
            totalCanonicalFrames: decoded.totalCanonicalFrames,
            canonicalPCMSHA256: decoded.canonicalPCMSHA256,
            discontinuities: decoded.discontinuities
        )
        let hash = try canonicalHash(
            at: currentURL, expectedLength: 44 + master.totalCanonicalBytes,
            expectedHeader: HarcMobileDurableMasterWriter.wavHeader(totalFrames: master.totalCanonicalFrames)
        )
        guard hash == master.canonicalPCMSHA256 else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(name)
        }
        try attributes.applyAndVerify(.transferArtifact, to: currentURL)
        try attributes.applyAndVerify(.transferArtifact, to: metadataURL)
        return master
    }

    public static func recoverDurablePrefixes(
        locations: HarcMobileCaptureLocations,
        attributes: any HarcMobileCaptureStorageAttributeApplying =
            FoundationHarcMobileCaptureStorageAttributes()
    ) throws -> [HarcMobileFinalizedMaster] {
        try locations.prepare(attributes: attributes)
        let checkpoints = try FileManager.default.contentsOfDirectory(
            at: locations.active,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter { $0.lastPathComponent.hasSuffix(".capture.json") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try checkpoints.compactMap {
            try recover(
                checkpointURL: $0,
                locations: locations,
                attributes: attributes
            )
        }
    }

    fileprivate static func recover(
        checkpointURL: URL,
        locations: HarcMobileCaptureLocations,
        attributes: any HarcMobileCaptureStorageAttributeApplying,
        finalizationReason: HarcMobileCaptureFinalizationReason =
            .recoveredDurablePrefix,
        precedingDiscontinuityReason: CaptureDiscontinuityReason? = nil
    ) throws -> HarcMobileFinalizedMaster? {
        let data = try Data(contentsOf: checkpointURL)
        guard data.count <= CaptureMetadataLimits.bytes else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(
                checkpointURL.lastPathComponent
            )
        }
        let checkpoint = try JSONDecoder().decode(
            HarcMobileCaptureCheckpoint.self,
            from: data
        )
        guard checkpoint.version == HarcMobileCaptureCheckpoint.version,
              checkpoint.originRecordingID.deviceID
                == checkpoint.producingDeviceID,
              checkpoint.discontinuities.count <= CaptureMetadataLimits.discontinuities else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(
                checkpointURL.lastPathComponent
            )
        }
        let partial = locations.partialMasterURL(
            recordingUUID: checkpoint.originRecordingID.recordingUUID
        )
        let final = locations.finalizedMasterURL(
            recordingUUID: checkpoint.originRecordingID.recordingUUID
        )
        if checkpoint.durableCanonicalFrames == 0 {
            if FileManager.default.fileExists(atPath: partial.path) {
                let descriptor = try HarcMobileCaptureFileSystem
                    .openExistingRegularFile(partial, flags: O_RDONLY)
                Darwin.close(descriptor)
                try FileManager.default.removeItem(at: partial)
            }
            try FileManager.default.removeItem(at: checkpointURL)
            try HarcMobileCaptureFileSystem.synchronizeDirectory(
                locations.active
            )
            return nil
        }
        let expectedLength = 44 + checkpoint.durableCanonicalFrames * 2
        if FileManager.default.fileExists(atPath: partial.path) {
            let descriptor = try HarcMobileCaptureFileSystem.openExistingRegularFile(
                partial,
                flags: O_RDWR
            )
            var descriptorOpen = true
            defer { if descriptorOpen { Darwin.close(descriptor) } }
            var information = stat()
            guard fstat(descriptor, &information) == 0,
                  information.st_size >= off_t(expectedLength),
                  ftruncate(descriptor, off_t(expectedLength)) == 0 else {
                throw HarcMobileCaptureStorageError.corruptCheckpoint(
                    partial.lastPathComponent
                )
            }
            try HarcMobileDurableMasterWriter.writeWAVHeader(
                totalFrames: checkpoint.durableCanonicalFrames,
                to: descriptor
            )
            try HarcMobileCaptureFileSystem.synchronize(descriptor)
            guard Darwin.close(descriptor) == 0 else {
                throw HarcMobileCaptureFileSystem.posix("close", errno)
            }
            descriptorOpen = false
            try HarcMobileCaptureFileSystem.renameExclusive(
                from: partial,
                to: final
            )
        }
        let hash = try canonicalHash(
            at: final,
            expectedLength: expectedLength
        )
        try attributes.applyAndVerify(.transferArtifact, to: final)
        var repairedDiscontinuities = checkpoint.discontinuities
        if let precedingDiscontinuityReason {
            repairedDiscontinuities.append(try CaptureDiscontinuity(
                recordingID: checkpoint.originRecordingID,
                monotonicTimeNanoseconds:
                    checkpoint.durableEndedMonotonicNanoseconds,
                wallTime: checkpoint.durableEndedAt,
                reason: precedingDiscontinuityReason,
                affectedFrames: CanonicalFrameRange(
                    startFrame: checkpoint.durableCanonicalFrames,
                    endFrameExclusive: checkpoint.durableCanonicalFrames
                ),
                canonicalizationPolicy:
                    .annotateGapWithoutInsertedSilence
            ))
        }
        let recovery = try CaptureDiscontinuity(
            recordingID: checkpoint.originRecordingID,
            monotonicTimeNanoseconds:
                checkpoint.durableEndedMonotonicNanoseconds,
            wallTime: checkpoint.durableEndedAt,
            reason: .recovery,
            affectedFrames: CanonicalFrameRange(
                startFrame: checkpoint.durableCanonicalFrames,
                endFrameExclusive: checkpoint.durableCanonicalFrames
            ),
            canonicalizationPolicy: .annotateGapWithoutInsertedSilence
        )
        let result = try HarcMobileFinalizedMaster(
            producingDeviceID: checkpoint.producingDeviceID,
            originRecordingID: checkpoint.originRecordingID,
            masterFileURL: final,
            captureStartedAt: checkpoint.captureStartedAt,
            captureEndedAt: checkpoint.durableEndedAt,
            captureStartedMonotonicNanoseconds:
                checkpoint.captureStartedMonotonicNanoseconds,
            captureEndedMonotonicNanoseconds:
                checkpoint.durableEndedMonotonicNanoseconds,
            finalizationReason: finalizationReason,
            totalCanonicalFrames: checkpoint.durableCanonicalFrames,
            canonicalPCMSHA256: hash,
            discontinuities: repairedDiscontinuities + [recovery]
        )
        try HarcMobileDurableMasterWriter.persistFinalizedMetadata(
            result,
            locations: locations,
            attributes: attributes
        )
        try FileManager.default.removeItem(at: checkpointURL)
        try HarcMobileCaptureFileSystem.synchronizeDirectory(locations.active)
        return result
    }

    private static func canonicalHash(
        at url: URL,
        expectedLength: UInt64,
        expectedHeader: Data? = nil
    ) throws -> CanonicalPCMHash {
        let descriptor = try HarcMobileCaptureFileSystem.openExistingRegularFile(
            url,
            flags: O_RDONLY
        )
        defer { Darwin.close(descriptor) }
        var information = stat()
        guard fstat(descriptor, &information) == 0,
              UInt64(information.st_size) == expectedLength,
              lseek(descriptor, 44, SEEK_SET) == 44 else {
            throw HarcMobileCaptureStorageError.corruptCheckpoint(
                url.lastPathComponent
            )
        }
        if let expectedHeader {
            var header = [UInt8](repeating: 0, count: 44)
            guard pread(descriptor, &header, 44, 0) == 44,
                  Data(header) == expectedHeader else {
                throw HarcMobileCaptureStorageError.corruptCheckpoint(url.lastPathComponent)
            }
        }
        var hasher = SHA256()
        var remaining = Int(expectedLength - 44)
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, remaining))
        while remaining > 0 {
            let wanted = min(buffer.count, remaining)
            let count = Darwin.read(descriptor, &buffer, wanted)
            if count > 0 {
                hasher.update(data: Data(buffer[0 ..< count]))
                remaining -= count
            } else if count < 0, errno == EINTR {
                continue
            } else {
                throw HarcMobileCaptureFileSystem.posix("read", errno)
            }
        }
        return try CanonicalPCMHash(Data(hasher.finalize()))
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
