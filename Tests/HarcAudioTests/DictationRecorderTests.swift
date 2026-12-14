import Foundation
@preconcurrency import AVFoundation
import Testing
@testable import HarcAudio

struct DictationRecorderTests {
    private actor Mic: MicCaptureSource {
        private var continuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
        private(set) var stops = 0
        func requestPermission() async throws {}

        func start() async throws -> AsyncStream<AVAudioPCMBuffer> {
            let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
            self.continuation = continuation
            return stream
        }

        func stop() async {
            stops += 1
            // The last accepted batch can still be queued when Stop returns.
            for i in 0..<128 {
                let pcm = AVAudioPCMBuffer(pcmFormat: AudioMixer.targetFormat, frameCapacity: 128)!
                pcm.frameLength = 128
                pcm.floatChannelData![0].initialize(repeating: i == 127 ? 0.5 : 0, count: 128)
                continuation?.yield(pcm)
            }
            continuation?.finish()
        }
    }

    @Test("Normal Stop drains the last accepted dictation buffer")
    func endOfStream() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let mic = Mic()
        let recorder = MicDictationRecorder(mic: mic, destination: url)
        try await recorder.start()
        let result = try await recorder.stop()
        let file = try AVAudioFile(forReading: result)
        #expect(file.length == 128 * 128)
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 128 * 128)!
        try file.read(into: pcm)
        #expect(pcm.frameLength == 128 * 128)
        if pcm.frameLength == 128 * 128 {
            #expect(pcm.floatChannelData![0][128 * 128 - 1] > 0.45)
        }
        #expect(await mic.stops == 1)
    }

    @Test("A full disk cannot deliver a partial dictation")
    func writerFailure() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let mic = Mic()
        let recorder = MicDictationRecorder(mic: mic, destination: url) { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try await recorder.start()
        do {
            _ = try await recorder.stop()
            Issue.record("Returned incomplete audio")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        await recorder.cancel()
        #expect(await mic.stops == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
