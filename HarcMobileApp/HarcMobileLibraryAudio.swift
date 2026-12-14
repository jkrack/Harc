import AVFAudio
import CryptoKit
import Foundation
import HarcClientStore
import HarcClientTransport
import HarcDomain
import HarcProtocol
import Observation

private struct HarcMobileCachedAudioManifest: Codable, Equatable, Sendable {
    let canonicalID: CanonicalRecordingID
    let revision: EntityRevision
    let totalByteLength: UInt64
    let contentSHA256: Data
}

struct HarcMobileAudioCachePaths: Sendable {
    let directory: URL
    let final: URL
    let partial: URL
    let manifest: URL

    init(cache: HarcLibraryCache, summary: LibraryRecordingSummary) throws {
        directory = cache.databaseURL.deletingLastPathComponent()
            .appendingPathComponent("Audio", isDirectory: true)
        let stem = "\(summary.canonicalID.description)-r\(summary.revision.rawValue)"
        final = directory.appendingPathComponent("\(stem).wav")
        partial = directory.appendingPathComponent("\(stem).wav.partial")
        manifest = directory.appendingPathComponent("\(stem).json")
        let manager = FileManager.default
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let attributes = FoundationClientStoreStorageAttributes()
        try attributes.applyAndVerify(
            .libraryCache,
            to: .directory(directory)
        )
    }

    func validatedCachedURL(
        summary: LibraryRecordingSummary
    ) throws -> URL? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: final.path),
              manager.fileExists(atPath: manifest.path) else { return nil }
        do {
            let stored = try JSONDecoder().decode(
                HarcMobileCachedAudioManifest.self,
                from: Data(contentsOf: manifest, options: .mappedIfSafe)
            )
            guard stored.canonicalID == summary.canonicalID,
                  stored.revision == summary.revision,
                  stored.contentSHA256.count == 32,
                  try Self.fileByteCount(final) == stored.totalByteLength,
                  try Self.sha256(final) == stored.contentSHA256 else {
                throw HarcMobileLibraryAudioError.invalidCachedAudio
            }
            return final
        } catch {
            try? manager.removeItem(at: final)
            try? manager.removeItem(at: manifest)
            return nil
        }
    }

    func boundedResumeOffset(summary: LibraryRecordingSummary) throws -> UInt64 {
        guard FileManager.default.fileExists(atPath: partial.path) else {
            return 0
        }
        let current = try Self.fileByteCount(partial)
        guard case .available = summary.canonicalAudio.availability,
              let frames = summary.canonicalAudio.totalFrames else {
            try FileManager.default.removeItem(at: partial)
            return 0
        }
        let pcm = frames.multipliedReportingOverflow(by: 2)
        let total = pcm.partialValue.addingReportingOverflow(44)
        guard !pcm.overflow, !total.overflow,
              current <= total.partialValue else {
            try FileManager.default.removeItem(at: partial)
            return 0
        }
        return current
    }

    func removeCachedFiles() throws {
        let manager = FileManager.default
        for url in [partial, final, manifest]
        where manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
    }

    private static func fileByteCount(_ url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(
            atPath: url.path
        )
        guard let number = attributes[.size] as? NSNumber else {
            throw HarcMobileLibraryAudioError.invalidCachedAudio
        }
        return number.uint64Value
    }

    private static func sha256(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1 * 1_024 * 1_024),
              !data.isEmpty {
            hasher.update(data: data)
        }
        return Data(hasher.finalize())
    }
}

actor HarcMobileAudioDownloadSink {
    private let paths: HarcMobileAudioCachePaths
    private let summary: LibraryRecordingSummary
    private let attributes = FoundationClientStoreStorageAttributes()
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var descriptor: Harc_V1_AudioDownloadDescriptorV1?
    private var offset: UInt64

    nonisolated let resumeOffset: UInt64

    init(
        paths: HarcMobileAudioCachePaths,
        summary: LibraryRecordingSummary,
        resumeOffset: UInt64
    ) throws {
        self.paths = paths
        self.summary = summary
        self.resumeOffset = resumeOffset
        offset = resumeOffset
        let manager = FileManager.default
        if resumeOffset == 0 {
            if manager.fileExists(atPath: paths.partial.path) {
                try manager.removeItem(at: paths.partial)
            }
            guard manager.createFile(
                atPath: paths.partial.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw HarcMobileLibraryAudioError.cacheWriteFailed
            }
        }
        try attributes.applyAndVerify(
            .libraryCache,
            to: .sidecar(paths.partial)
        )
        let opened = try FileHandle(forUpdating: paths.partial)
        do {
            let actual = try opened.seekToEnd()
            guard actual == resumeOffset else {
                throw HarcMobileLibraryAudioError.invalidCachedAudio
            }
            if resumeOffset > 0 {
                try opened.seek(toOffset: 0)
                var retained: UInt64 = 0
                while retained < resumeOffset {
                    let count = min(
                        1 * 1_024 * 1_024,
                        Int(resumeOffset - retained)
                    )
                    guard let data = try opened.read(upToCount: count),
                          !data.isEmpty else {
                        throw HarcMobileLibraryAudioError.invalidCachedAudio
                    }
                    hasher.update(data: data)
                    retained += UInt64(data.count)
                }
                try opened.seek(toOffset: resumeOffset)
            }
            handle = opened
        } catch {
            try? opened.close()
            throw error
        }
    }

    deinit {
        try? handle?.close()
    }

    func consume(_ response: Harc_V1_GetAudioResponseV1) throws {
        try HarcMobileLibraryCoordinator.validateLibraryProtocol(
            response.hasProtocol,
            response.protocol
        )
        switch response.value {
        case .descriptor(let value):
            let contentHash = try value.contentSha256.validatedBytes(
                field: "getAudio.contentSHA256"
            )
            let pcmHash = try value.canonicalPcmSha256.validatedBytes(
                field: "getAudio.canonicalPCMSHA256"
            )
            guard descriptor == nil,
                  value.hasCanonicalRecordingID,
                  try value.canonicalRecordingID.domainValue()
                    == summary.canonicalID,
                  value.revision == summary.revision.rawValue,
                  value.representation == .audioRepresentationCanonicalWav,
                  value.contentType == "audio/wav",
                  value.totalByteLength >= resumeOffset,
                  value.hasContentSha256,
                  contentHash.count == 32,
                  value.hasCanonicalFormat,
                  try value.canonicalFormat.domainValue() == .harcV1,
                  value.hasCanonicalPcmSha256,
                  pcmHash == summary.canonicalAudio.pcmSHA256?.rawBytes,
                  value.totalCanonicalFrames
                    == summary.canonicalAudio.totalFrames else {
                throw HarcMobileLibraryAudioError.malformedStream
            }
            descriptor = value
        case .frame(let frame):
            guard descriptor != nil,
                  frame.byteOffset == offset,
                  !frame.data.isEmpty,
                  frame.data.count <= 4 * 1_024 * 1_024,
                  let descriptor,
                  offset <= descriptor.totalByteLength,
                  UInt64(frame.data.count)
                    <= descriptor.totalByteLength - offset,
                  let handle else {
                throw HarcMobileLibraryAudioError.malformedStream
            }
            try handle.write(contentsOf: frame.data)
            hasher.update(data: frame.data)
            offset += UInt64(frame.data.count)
        case nil:
            throw HarcMobileLibraryAudioError.malformedStream
        }
    }

    func finish() throws -> URL {
        guard let descriptor,
              offset == descriptor.totalByteLength,
              Data(hasher.finalize()) == descriptor.contentSha256.value,
              let handle else {
            throw HarcMobileLibraryAudioError.malformedStream
        }
        try handle.synchronize()
        try handle.close()
        self.handle = nil
        let manager = FileManager.default
        if manager.fileExists(atPath: paths.final.path) {
            try manager.removeItem(at: paths.final)
        }
        try manager.moveItem(at: paths.partial, to: paths.final)
        let manifest = HarcMobileCachedAudioManifest(
            canonicalID: summary.canonicalID,
            revision: summary.revision,
            totalByteLength: descriptor.totalByteLength,
            contentSHA256: descriptor.contentSha256.value
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: paths.manifest, options: .atomic)
        try attributes.applyAndVerify(
            .libraryCache,
            to: .sidecar(paths.final)
        )
        try attributes.applyAndVerify(
            .libraryCache,
            to: .sidecar(paths.manifest)
        )
        return paths.final
    }

    func discardUnverifiedPartial() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: paths.partial)
    }
}

@Observable
@MainActor
final class HarcMobileRecordingAudioController: NSObject {
    enum State: Equatable {
        case idle
        case downloading
        case playing
        case paused
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var envelope: [Float] = []
    private var envelopeTask: Task<Void, Never>?
    private let coordinator: HarcMobileLibraryCoordinator
    private(set) var summary: LibraryRecordingSummary
    private var player: AVAudioPlayer?
    #if os(iOS)
    private var sessionOwner: UUID?
    #endif
    private var playbackGeneration: UInt64 = 0

    private var cueTime: TimeInterval = 0
    var currentTime: TimeInterval { player?.currentTime ?? cueTime }
    var duration: TimeInterval {
        player?.duration ?? Double(summary.canonicalAudio.totalFrames ?? 0) / 16_000
    }
    var canSeek: Bool { player != nil }

    /// Refresh a future download descriptor without disturbing active or paused audio.
    @discardableResult
    func updateSummaryIfIdle(_ new: LibraryRecordingSummary) -> Bool {
        guard Self.canUpdateSummary(current: summary, new: new, state: state,
                                    hasPlayer: player != nil) else { return false }
        envelopeTask?.cancel()
        envelopeTask = nil
        envelope = []
        summary = new
        return true
    }

    static func canUpdateSummary(
        current: LibraryRecordingSummary,
        new: LibraryRecordingSummary,
        state: State,
        hasPlayer: Bool
    ) -> Bool {
        guard !hasPlayer, current.canonicalID == new.canonicalID,
              current.originID == new.originID,
              new.revision.rawValue > current.revision.rawValue else { return false }
        switch state {
        case .idle, .failed: return true
        case .downloading, .playing, .paused: return false
        }
    }

    func seek(to time: TimeInterval) {
        guard time.isFinite else { return }
        cueTime = min(duration, max(0, time))
        player?.currentTime = cueTime
    }

    init(
        coordinator: HarcMobileLibraryCoordinator,
        summary: LibraryRecordingSummary
    ) {
        self.coordinator = coordinator
        self.summary = summary
    }

    func playOrPause() async {
        guard state != .downloading else { return }
        if let player {
            let generation = playbackGeneration
            if player.isPlaying {
                player.pause()
                state = .paused
            } else {
                do {
                    #if os(iOS)
                    state = .downloading
                    try await HarcMobilePlaybackSession.shared.reactivate(sessionOwner)
                    guard generation == playbackGeneration else { return }
                    #endif
                    guard player.play() else { throw HarcMobileLibraryAudioError.playbackFailed }
                    state = .playing
                    #if os(iOS)
                    HarcMobileHaptics.emit(.playbackStarted)
                    #endif
                } catch {
                    guard generation == playbackGeneration else { return }
                    stopAndRelease()
                    state = .failed(Self.playbackFailureMessage(for: error))
                }
            }
            return
        }
        playbackGeneration &+= 1
        let generation = playbackGeneration
        #if os(iOS)
        let captureGeneration = HarcMobilePlaybackSession.shared.captureGeneration
        #endif
        state = .downloading
        do {
            let url = try await coordinator.downloadCanonicalAudio(
                summary: summary
            )
            guard generation == playbackGeneration else { return }
            #if os(iOS)
            guard captureGeneration == HarcMobilePlaybackSession.shared.captureGeneration else {
                if generation == playbackGeneration { stopAndRelease() }
                return
            }
            sessionOwner = try await HarcMobilePlaybackSession.shared.acquire(
                isCurrent: { generation == self.playbackGeneration }
            ) {
                [weak self] in self?.stopAndRelease()
            }
            let player = try await HarcMobilePlaybackSession.preparePlayer {
                try AVAudioPlayer(contentsOf: url)
            }
            guard generation == playbackGeneration else { return }
            try Task.checkCancellation()
            #else
            let player = try AVAudioPlayer(contentsOf: url)
            player.prepareToPlay()
            #endif
            player.delegate = self
            self.player = player
            player.currentTime = cueTime < player.duration ? cueTime : 0
            cueTime = 0
            guard player.play() else {
                throw HarcMobileLibraryAudioError.playbackFailed
            }
            self.player = player
            state = .playing
            #if os(iOS)
            HarcMobileHaptics.emit(.playbackStarted)
            #endif
            envelopeTask?.cancel()
            envelopeTask = Task { [weak self] in
                let worker = Task.detached(priority: .utility) {
                    (try? Self.readEnvelope(url: url)) ?? []
                }
                let samples = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, let self,
                      generation == playbackGeneration else { return }
                envelope = samples
            }
        } catch {
            guard generation == playbackGeneration else { return }
            player?.stop()
            player = nil
            releaseSession()
            try? await coordinator.releaseDownloadedAudio(summary: summary)
            state = .failed(Self.playbackFailureMessage(for: error))
        }
    }

    static func playbackFailureMessage(for error: any Error) -> String {
        HarcTransportErrorDiagnostic.describe(error).userFacingMessage
    }

    func stopAndRelease() {
        envelopeTask?.cancel()
        envelopeTask = nil
        envelope = []
        playbackGeneration &+= 1
        player?.stop()
        player = nil
        releaseSession()
        state = .idle
        let releasedSummary = summary
        Task {
            try? await coordinator.releaseDownloadedAudio(summary: releasedSummary)
        }
    }

    /// Bounded-memory display data derived only from verified downloaded audio.
    nonisolated static func readEnvelope(url: URL) throws -> [Float] {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)
        else { return [] }
        let binCount = min(320, Int(file.length))
        var peaks = [Float](repeating: 0, count: binCount)
        var position: AVAudioFramePosition = 0
        while position < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            for frame in 0..<Int(buffer.frameLength) {
                let bin = min(binCount - 1, Int(Double(position + Int64(frame)) / Double(file.length) * Double(binCount)))
                let value = abs(channel[frame])
                if value.isFinite { peaks[bin] = max(peaks[bin], min(1, value)) }
            }
            position += Int64(buffer.frameLength)
        }
        return peaks
    }
    private func releaseSession() {
        #if os(iOS)
        guard let owner = sessionOwner else { return }
        sessionOwner = nil
        HarcMobilePlaybackSession.shared.release(owner)
        #endif
    }

}

extension HarcMobileRecordingAudioController: @preconcurrency AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(
        _ player: AVAudioPlayer,
        successfully flag: Bool
    ) {
        guard self.player === player else { return }
        envelopeTask?.cancel()
        envelopeTask = nil
        self.player = nil
        releaseSession()
        state = flag ? .idle : .failed("Playback ended unexpectedly.")
        let releasedSummary = summary
        Task {
            try? await coordinator.releaseDownloadedAudio(summary: releasedSummary)
        }
    }
}

enum HarcMobileLibraryAudioError: LocalizedError {
    case downloadsDisabled
    case invalidCachedAudio
    case cacheWriteFailed
    case malformedStream
    case playbackFailed

    var errorDescription: String? {
        switch self {
        case .downloadsDisabled:
            "Host audio download is disabled for this Mac."
        case .invalidCachedAudio:
            "The protected audio cache is invalid."
        case .cacheWriteFailed:
            "Harc could not create its protected audio cache."
        case .malformedStream:
            "The Host returned an invalid canonical audio stream."
        case .playbackFailed:
            "Harc could not start audio playback."
        }
    }
}
