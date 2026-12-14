import Foundation
@preconcurrency import AVFoundation
@preconcurrency import AVFAudio

/// Yields fixed-duration slices of a growing WAV file.
/// The caller owns each temporary WAV until its consumer finishes.
/// @unchecked Sendable: ioLock protects the growing file and consumption
/// cursor. Final slices use an independent pinned file and positional reads.
public final class WAVChunker: @unchecked Sendable {
    public struct Chunk: Sendable {
        public let audioURL: URL
        public let startMs: Int
        public let endMs: Int
        // Failed coverage rounds outward so even a fractional last ms is
        // visible. Successful chunk timing retains its original precision.
        let coverageEndMs: Int
    }

    private var audioURL: URL
    private let chunkFrames: Int64
    /// Seconds of audio past the nominal boundary included in each chunk's
    /// slice. `consumedFrames` still advances by the nominal duration, so
    /// adjacent chunks share this much audio — both hear the boundary word
    /// whole, and the assembler stitches the duplicate away. Zero disables
    /// (hard cuts, the pre-stitching behavior).
    private let overlapFrames: Int64
    private var consumedFrames: AVAudioFramePosition = 0
    private let targetSampleRate: Double = 16000
    private let ioLock = NSLock()

    /// Cached data-chunk body offset (bytes from start of file to first PCM sample).
    /// Computed once by scanning the RIFF chunk list on first use.
    private var dataBodyOffset: Int? = nil

    public init(audioURL: URL, chunkDurationSeconds: Double = 60.0, overlapSeconds: Double = 0) {
        self.audioURL = audioURL
        // The UI supports 15–120 s chunks. Bound invalid or stale preferences
        // too, and allow small positive slices for tests and diagnostic tools.
        let duration = chunkDurationSeconds.isFinite && chunkDurationSeconds > 0 ? chunkDurationSeconds : 60
        let overlap = overlapSeconds.isFinite ? max(0, overlapSeconds) : 0
        self.chunkFrames = max(1, Int64(min(duration, 120) * 16_000))
        self.overlapFrames = Int64(min(overlap, 120) * 16_000)
    }

    /// The desktop Client has copied these same PCM frames to its protected
    /// master. Preserve the consumed-frame cursor, but rescan the RIFF layout.
    func useFinalizedAudio(at url: URL) {
        ioLock.lock()
        defer { ioLock.unlock() }
        audioURL = url
        dataBodyOffset = nil
    }

    /// Returns the next full chunk if at least `chunkDurationSeconds` worth of
    /// unseen audio has accumulated; otherwise nil.
    public func nextChunk() async throws -> Chunk? {
        try lockedNextChunk()
    }

    private func lockedNextChunk() throws -> Chunk? {
        ioLock.lock()
        defer { ioLock.unlock() }
        let currentLength = try readCurrentLength()
        // Wait for the overlap tail too: emitting the extended slice costs
        // `overlapSeconds` of extra latency per chunk and buys a boundary
        // word that both neighbors heard in full.
        guard currentLength - consumedFrames >= chunkFrames + overlapFrames else { return nil }

        let start = consumedFrames
        let nominalEnd = start + chunkFrames
        let chunk = try writeSlice(startFrame: start, endFrame: nominalEnd + overlapFrames)
        consumedFrames = nominalEnd
        return chunk
    }

    /// Write out whatever remains past `consumedFrames` as a final chunk.
    public func flush() async throws -> Chunk? {
        try lockedFlush()
    }

    private func lockedFlush() throws -> Chunk? {
        ioLock.lock()
        defer { ioLock.unlock() }
        let currentLength = try readCurrentLength()
        guard currentLength > consumedFrames else { return nil }

        let start = consumedFrames
        let end = currentLength
        let chunk = try writeSlice(startFrame: start, endFrame: end)
        consumedFrames = end
        return chunk
    }

    /// A closed recording has an authoritative RIFF data length. Retain the
    /// opened file across retries so a path replacement cannot change the
    /// bytes being sliced. The chunk pump must be joined before taking this
    /// snapshot. No live preview can advance its cursor.
    struct FinalSource: Sendable {
        let file: FileHandle
        let offset: Int
        let firstFrame: Int64
        let endFrame: Int64
    }

    func openFinalSource() throws -> FinalSource {
        try ioLock.withLock {
            let file = try FileHandle(forReadingFrom: audioURL)
            let layout = try Self.readLayout(file)
            let end = Int64(layout.bytes / 2)
            guard layout.bytes > 0, layout.bytes.isMultiple(of: 2),
                  end >= consumedFrames,
                  try file.seekToEnd() >= UInt64(layout.offset + layout.bytes) else {
                throw ClientError.chunkerFailed("Invalid final WAV extent")
            }
            return FinalSource(file: file, offset: layout.offset,
                               firstFrame: consumedFrames, endFrame: end)
        }
    }

    /// Use the same stride as live processing. A short final tail consumes
    /// the exact remaining frames with no zero padding.
    func finalSlice(
        _ source: FinalSource, from cursor: Int64, outputDirectory: URL
    ) throws -> (chunk: Chunk, nextFrame: Int64) {
        let end = min(cursor + chunkFrames + overlapFrames, source.endFrame)
        let chunk = try writeSlice(startFrame: cursor, endFrame: end,
                                   source: source, outputDirectory: outputDirectory)
        let next = end == source.endFrame ? end : cursor + chunkFrames
        return (chunk, next)
    }

    /// A slice from `fromMs` to the end of the audio, without consuming
    /// anything — `nextChunk`/`flush` see the same file position afterward.
    /// Feeds the live-preview pass: anchoring at the committed-chunk boundary
    /// (rather than "the last N seconds") means the preview text is always
    /// entirely new relative to committed text, so no timestamp trimming —
    /// which would have to reason about sub-word tokens — is ever needed.
    /// `maxSeconds` bounds the slice when chunk retries let the uncommitted
    /// span grow pathologically. Nil until a second of new audio exists.
    public func previewWindow(fromMs: Int, maxSeconds: Double) async throws -> Chunk? {
        try await previewWindow(fromMs: fromMs, maxSeconds: maxSeconds, newerThanMs: 0)
    }

    func previewWindow(fromMs: Int, maxSeconds: Double, newerThanMs: Int) async throws -> Chunk? {
        try ioLock.withLock {
            let currentLength = try readCurrentLength()
            guard currentLength / 16 > newerThanMs else { return nil }
            let fromFrame = AVAudioFramePosition(Double(fromMs) / 1000.0 * targetSampleRate)
            let maxFrames = AVAudioFramePosition(maxSeconds * targetSampleRate)
            let start = max(fromFrame, currentLength - maxFrames)
            guard currentLength - start >= AVAudioFramePosition(targetSampleRate) else { return nil }
            return try writeSlice(startFrame: start, endFrame: currentLength)
        }
    }

    // MARK: - Private helpers

    /// Returns the number of PCM frames currently in the source file.
    /// Re-reads the file each call so newly appended frames are visible.
    /// Works whether the writer is still open (header not finalised) or closed.
    private func readCurrentLength() throws -> AVAudioFramePosition {
        // Happy path: file is closed and header is finalised.
        if let af = try? AVAudioFile(forReading: audioURL), af.length > 0 {
            return af.length
        }

        // Writer is still open — header size fields are 0.
        // Derive frame count from on-disk file size and the data-chunk offset.
        let offset = try resolvedDataBodyOffset()
        let fileSize = try onDiskFileSize()
        let available = max(0, fileSize - offset)
        let bytesPerFrame = 2  // 16-bit mono
        return AVAudioFramePosition(available / bytesPerFrame)
    }

    /// Writes `[startFrame, endFrame)` from the source file into a fresh temp WAV.
    /// Uses raw FileHandle I/O so it works even when the source writer is still open.
    private func writeSlice(
        startFrame: AVAudioFramePosition, endFrame: AVAudioFramePosition,
        source: FinalSource? = nil, outputDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> Chunk {
        let outURL = outputDirectory.appendingPathComponent("harc-chunk-\(UUID()).wav")

        let readOffset = try (source?.offset ?? resolvedDataBodyOffset()) + Int(startFrame) * 2
        let handle = try source?.file ?? FileHandle(forReadingFrom: audioURL)
        defer { if source == nil { try? handle.close() } }

        // Harc's canonical WAV is signed little-endian Int16, mono, 16 kHz.
        // Preserve its exact bytes instead of requantizing through Float32.
        // This scratch buffer is constant size even for a long import.
        let capacity: AVAudioFrameCount = 32_768
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: targetSampleRate,
                                         channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let samples = buffer.int16ChannelData?[0] else {
            throw ClientError.chunkerFailed("Cannot allocate slice buffer")
        }
        do {
            let output = try AVAudioFile(forWriting: outURL, settings: format.settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
            defer { output.close() }
            var offset = readOffset
            var remaining = Int(endFrame - startFrame)
            while remaining > 0 {
                try Task.checkCancellation()
                let count = min(remaining, Int(capacity))
                var read = 0
                while read < count * 2 {
                    let result = pread(handle.fileDescriptor, UnsafeMutableRawPointer(samples).advanced(by: read),
                                       count * 2 - read, off_t(offset + read))
                    if result < 0, errno == EINTR { continue }
                    guard result > 0 else { throw ClientError.chunkerFailed("Incomplete audio slice") }
                    read += result
                }
                buffer.frameLength = AVAudioFrameCount(count)
                try output.write(from: buffer)
                offset += read
                remaining -= count
            }
        } catch {
            try? FileManager.default.removeItem(at: outURL)
            if error is CancellationError || error is ClientError { throw error }
            throw ClientError.chunkerFailed("Cannot create temporary audio slice")
        }

        return Chunk(audioURL: outURL, startMs: Int(startFrame / 16), endMs: Int(endFrame / 16),
                     coverageEndMs: Int((endFrame + 15) / 16))
    }

    /// Returns the byte offset of the first PCM sample in the source WAV.
    /// Scans the RIFF chunk list once and caches the result.
    private func resolvedDataBodyOffset() throws -> Int {
        if let cached = dataBodyOffset { return cached }
        let file = try FileHandle(forReadingFrom: audioURL)
        defer { try? file.close() }
        let offset = try Self.readLayout(file).offset
        dataBodyOffset = offset
        return offset
    }

    /// Reads up to 8 KB of the file header and walks the RIFF chunk list to
    /// find the `data` chunk.  Returns the byte offset of the first PCM sample
    /// (i.e. after the 8-byte chunk header).
    private static func readLayout(_ file: FileHandle) throws -> (offset: Int, bytes: Int) {
        guard let header = try file.read(upToCount: 8192), header.count >= 12,
              header.prefix(4) == Data("RIFF".utf8), header[8..<12] == Data("WAVE".utf8) else {
            throw ClientError.chunkerFailed("Invalid WAV header")
        }
        var offset = 12  // skip 'RIFF'(4) + size(4) + 'WAVE'(4)
        while offset + 8 <= header.count {
            guard let chunkId = String(bytes: header[offset..<offset + 4], encoding: .ascii) else { break }
            let chunkSize = header.withUnsafeBytes { bytes in
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
            }
            if chunkId == "data" {
                return (offset + 8, Int(chunkSize))
            }
            // RIFF payloads are padded to an even byte boundary. The size
            // field excludes that padding, so the next header may be only
            // two-byte aligned even in a valid WAV.
            let nextOffset = offset + 8 + Int(chunkSize) + Int(chunkSize & 1)
            if nextOffset <= offset { break }  // guard against zero/corrupt sizes
            offset = nextOffset
        }
        throw ClientError.chunkerFailed("no 'data' chunk found in WAV header")
    }

    private func onDiskFileSize() throws -> Int {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: audioURL.path)
            return (attrs[.size] as? Int) ?? 0
        } catch {
            throw ClientError.chunkerFailed("file size: \(error.localizedDescription)")
        }
    }
}
