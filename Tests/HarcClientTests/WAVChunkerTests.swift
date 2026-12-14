import Testing
import Foundation
@preconcurrency import AVFoundation
@testable import HarcClient

@Suite("WAVChunker")
struct WAVChunkerTests {
    private func tempWAVPath() -> URL {
        URL(fileURLWithPath: "/tmp/harc-chunker-\(UUID().uuidString.prefix(8)).wav")
    }

    /// Writes `seconds` of 16 kHz mono 16-bit PCM sine at 440 Hz to `url`.
    /// Returns the AVAudioFile reference kept open so the caller can append more.
    private func openGrowingWAV(url: URL) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        return try AVAudioFile(forWriting: url, settings: settings)
    }

    private func appendSine(_ file: AVAudioFile, seconds: Double, freq: Double = 440) throws {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * 16000)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) {
            ch[i] = sinf(Float(2.0 * .pi * freq * Double(i) / 16000.0))
        }
        try file.write(from: buf)
    }

    @Test("closed catch-up preserves exact Int16 samples, overlap, a pinned source and the final frame")
    func exactFinalSlices() throws {
        let url = tempWAVPath()
        let parked = tempWAVPath()
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: parked)
        }
        let writer = try openGrowingWAV(url: url)
        try appendSine(writer, seconds: 8.2500625)
        writer.close()
        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 2, overlapSeconds: 0.5)
        let source = try chunker.openFinalSource()
        defer { try? source.file.close() }
        // Replacing the path must not redirect any of the reads.
        try FileManager.default.moveItem(at: url, to: parked)
        try Data("unrelated".utf8).write(to: url)
        func pcm(_ path: URL) throws -> Data {
            let file = try AVAudioFile(forReading: path, commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192))
            var result = Data()
            while result.count < Int(file.length) * 2 {
                try file.read(into: buffer)
                try #require(buffer.frameLength > 0)
                result.append(Data(bytes: try #require(buffer.int16ChannelData?[0]), count: Int(buffer.frameLength) * 2))
            }
            return result
        }
        let bytes = try pcm(parked)
        #expect(source.endFrame == 132_001)
        var cursor = source.firstFrame
        var lengths: [Int] = []
        while cursor < source.endFrame {
            let slice = try chunker.finalSlice(source, from: cursor, outputDirectory: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: slice.chunk.audioURL) }
            let samples = try pcm(slice.chunk.audioURL)
            let first = Int(cursor) * 2
            lengths.append(samples.count / 2)
            #expect(samples == bytes[first..<(first + samples.count)])
            try #require(slice.nextFrame > cursor)
            cursor = slice.nextFrame
        }
        #expect(lengths == [40_000, 40_000, 40_000, 36_001])
        #expect(cursor == source.endFrame)
    }

    @Test("chunker produces a 1 second chunk when audio has exceeded 1 s")
    func singleChunk() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try openGrowingWAV(url: url)
        try appendSine(file, seconds: 1.5)
        // Dropping the reference flushes the RIFF header.
        _ = file
        let _: AVAudioFile? = nil

        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 1.0)
        let chunk = try await chunker.nextChunk()
        #expect(chunk != nil, "expected a chunk")
        if let chunk {
            defer { try? FileManager.default.removeItem(at: chunk.audioURL) }
            #expect(chunk.startMs == 0)
            #expect(chunk.endMs == 1000)
            let readback = try AVAudioFile(forReading: chunk.audioURL)
            #expect(readback.length == 16000, "expected 16000 frames, got \(readback.length)")
        }
        let second = try await chunker.nextChunk()
        #expect(second == nil, "no second full chunk yet (only 0.5s remains)")
    }

    @Test("chunker yields multiple chunks as audio grows")
    func multipleChunks() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try openGrowingWAV(url: url)
        try appendSine(file, seconds: 3.2)
        _ = file

        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 1.0)
        var chunks: [WAVChunker.Chunk] = []
        while let c = try await chunker.nextChunk() {
            chunks.append(c)
        }
        #expect(chunks.count == 3)
        #expect(chunks[0].startMs == 0 && chunks[0].endMs == 1000)
        #expect(chunks[1].startMs == 1000 && chunks[1].endMs == 2000)
        #expect(chunks[2].startMs == 2000 && chunks[2].endMs == 3000)

        let tail = try await chunker.flush()
        #expect(tail != nil)
        if let tail {
            defer { try? FileManager.default.removeItem(at: tail.audioURL) }
            #expect(tail.startMs == 3000)
            // Remaining 0.2s = 3200 frames
            let readback = try AVAudioFile(forReading: tail.audioURL)
            #expect(readback.length == 3200, "expected tail 3200 frames, got \(readback.length)")
        }

        for c in chunks { try? FileManager.default.removeItem(at: c.audioURL) }
    }

    @Test("overlap extends the slice while consumption advances nominally")
    func overlapExtendsSlice() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try openGrowingWAV(url: url)
        try appendSine(file, seconds: 3.0)

        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 1.0, overlapSeconds: 0.5)
        let first = try await chunker.nextChunk()
        #expect(first?.startMs == 0)
        #expect(first?.endMs == 1500, "slice extends past the nominal boundary")
        if let first {
            let readback = try AVAudioFile(forReading: first.audioURL)
            #expect(readback.length == 24000)
            try? FileManager.default.removeItem(at: first.audioURL)
        }
        // Consumption advanced by the nominal second only: the next chunk
        // starts at the boundary and re-hears the overlap.
        let second = try await chunker.nextChunk()
        #expect(second?.startMs == 1000)
        #expect(second?.endMs == 2500)
        if let second { try? FileManager.default.removeItem(at: second.audioURL) }
        // 3.0s total, 2.0s consumed, next needs 1.5s → not yet.
        let third = try await chunker.nextChunk()
        #expect(third == nil)
        _ = file
    }

    @Test("previewWindow slices the tail without consuming anything")
    func previewWindowNonConsuming() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try openGrowingWAV(url: url)
        try appendSine(file, seconds: 3.0)

        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 1.0)
        // Anchored at 0 with a 2 s cap over 3 s of audio: the cap wins.
        let window = try await chunker.previewWindow(fromMs: 0, maxSeconds: 2.0)
        #expect(window != nil)
        if let window {
            defer { try? FileManager.default.removeItem(at: window.audioURL) }
            #expect(window.startMs == 1000)
            #expect(window.endMs == 3000)
            let readback = try AVAudioFile(forReading: window.audioURL)
            #expect(readback.length == 32000)
        }
        // Anchored past 0: the boundary wins over the cap.
        let anchored = try await chunker.previewWindow(fromMs: 1500, maxSeconds: 60.0)
        #expect(anchored?.startMs == 1500)
        #expect(anchored?.endMs == 3000)
        if let anchored { try? FileManager.default.removeItem(at: anchored.audioURL) }
        // The previews consumed nothing: the next chunk still starts at zero.
        let first = try await chunker.nextChunk()
        #expect(first?.startMs == 0)
        if let first { try? FileManager.default.removeItem(at: first.audioURL) }
        _ = file
    }

    @Test("previewWindow is nil until a second of new audio exists")
    func previewWindowTiny() async throws {
        let url = tempWAVPath()
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try openGrowingWAV(url: url)
        try appendSine(file, seconds: 1.5)

        let chunker = WAVChunker(audioURL: url, chunkDurationSeconds: 1.0)
        // Only 0.5 s exists past the anchor — not enough for a preview.
        let window = try await chunker.previewWindow(fromMs: 1000, maxSeconds: 60.0)
        #expect(window == nil)
        _ = file
    }
}

@Suite("WAVChunker RIFF alignment")
struct WAVChunkerAlignmentTests {
    @Test("odd metadata payloads and two-byte-aligned sizes preserve PCM", arguments: [1, 2, 3])
    func paddedMetadata(size: Int) async throws {
        var data = Data("RIFF".utf8)
        func u32(_ value: UInt32) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var v = value.littleEndian; withUnsafeBytes(of: &v) { data.append(contentsOf: $0) } }
        u32(0); data.append(contentsOf: "WAVEJUNK".utf8); u32(UInt32(size))
        data.append(Data(repeating: 0x41, count: size))
        if size % 2 != 0 { data.append(0) }
        data.append(contentsOf: "fmt ".utf8); u32(16)
        u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        let pcm = Data((0..<32000).map { UInt8($0 % 251) })
        data.append(contentsOf: "data".utf8); u32(UInt32(pcm.count)); data.append(pcm)
        var length = UInt32(data.count - 8).littleEndian
        withUnsafeBytes(of: &length) { data.replaceSubrange(4..<8, with: $0) }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("harc-riff-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: source) }
        try data.write(to: source)
        let chunk = try #require(await WAVChunker(audioURL: source).flush())
        defer { try? FileManager.default.removeItem(at: chunk.audioURL) }
        let output = try AVAudioFile(forReading: chunk.audioURL)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 16000))
        try output.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        #expect(buffer.frameLength == 16000)
        var maxError: Float = 0
        pcm.withUnsafeBytes { bytes in
            for i in 0..<16000 {
                let value = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                maxError = max(maxError, abs(samples[i] - Float(value) / 32768))
            }
        }
        // AVAudioFile scales Int16 to Float32 with denominator 32768.
        #expect(maxError == 0)
        #expect(chunk.startMs == 0)
        #expect(chunk.endMs == 1000)
    }
}
