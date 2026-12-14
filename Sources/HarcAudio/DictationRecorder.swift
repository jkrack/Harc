import Foundation
@preconcurrency import AVFoundation
@preconcurrency import AVFAudio

/// Minimal mic-only recorder for dictation. Captures the microphone to a
/// temporary 16 kHz mono WAV and emits a live level (0…1) per buffer. Unlike
/// `RecordingSession` it does not touch system audio, chunked transcription,
/// or the durable destination hierarchy — dictation clips are short and
/// disposable.
public protocol DictationRecording: Sendable {
    /// Live capture level in 0…1 (normalized RMS), one value per mic buffer.
    /// Finishes when capture stops.
    nonisolated var levels: AsyncStream<Float> { get }
    /// Begin capture. Throws on mic-permission denial / engine failure.
    func start() async throws
    /// Stop capture and return the finished WAV file URL.
    func stop() async throws -> URL
    /// Stop capture and discard the file.
    func cancel() async
    /// The growing capture WAV while recording — the streaming-preview
    /// pass reads windows out of it (#97). Nil when unsupported or idle.
    func currentAudioURL() async -> URL?
}

public extension DictationRecording {
    func currentAudioURL() async -> URL? { nil }
}

import Synchronization

public actor MicDictationRecorder: DictationRecording {
    private let mic: any MicCaptureSource
    private let destination: URL
    private let write: @Sendable (AudioFileWriter, AVAudioPCMBuffer) throws -> Void
    private nonisolated let integrityFailed = Atomic(false)
    public nonisolated let levels: AsyncStream<Float>
    nonisolated private let levelsContinuation: AsyncStream<Float>.Continuation

    private var pumpTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    private var started = false

    public init(mic: any MicCaptureSource = MicCapture()) {
        self.init(mic: mic, destination: Self.newCacheURL())
    }

    init(
        mic: any MicCaptureSource, destination: URL,
        write: @escaping @Sendable (AudioFileWriter, AVAudioPCMBuffer) throws -> Void = { try $0.write($1) }
    ) {
        self.mic = mic
        self.destination = destination
        self.write = write
        (levels, levelsContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(2))
    }

    public func start() async throws {
        guard !started else { throw AudioError.audioEngineFailed("dictation already started") }
        started = true
        try await mic.requestPermission()
        try Task.checkCancellation()
        await mic.setIntegrityHandler { [weak self] _ in
            self?.integrityFailed.store(true, ordering: .relaxed)
        }
        try Task.checkCancellation()
        let writer = try AudioFileWriter(url: destination)
        let stream: AsyncStream<AVAudioPCMBuffer>
        do {
            stream = try await mic.start()
            try Task.checkCancellation()
        } catch {
            await stopSource()
            try? writer.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        // Transfer both mutable components to one consumer. No concurrent
        // close from the actor while draining (or aborting) the writer.
        pumpTask = Task.detached { [weak self, levelsContinuation, write,
                                    carrier = DictationStreamCarrier(stream: stream)] in
            defer { levelsContinuation.finish() }
            let mixer = AudioMixer()
            do {
                for await buffer in carrier.stream {
                    let mono = try mixer.processMic(buffer)
                    try write(writer, mono)
                    levelsContinuation.yield(Self.level(mono))
                }
                try writer.close()
            } catch {
                try? writer.close()
                await self?.stopSource()
                throw error
            }
        }
    }

    public func currentAudioURL() async -> URL? {
        pumpTask == nil ? nil : destination
    }

    public func stop() async throws -> URL {
        guard let pump = pumpTask else {
            throw AudioError.audioEngineFailed("dictation stop called before start")
        }
        pumpTask = nil
        // MicCaptureSource.stop finishes the stream. Normal Stop must drain
        // every accepted buffer before finalizing the WAV, never cancel it.
        await stopSource()
        do {
            try await pump.value
            guard !integrityFailed.load(ordering: .relaxed) else {
                throw AudioError.audioEngineFailed("Dictation audio was interrupted. Please try again.")
            }
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public func cancel() async {
        guard let pump = pumpTask else { return }
        pumpTask = nil
        pump.cancel()
        await stopSource()
        _ = await pump.result
        try? FileManager.default.removeItem(at: destination)
    }

    private func stopSource() async {
        if let stopTask {
            await stopTask.value
            return
        }
        let task = Task { [mic] in await mic.stop() }
        stopTask = task
        await task.value
    }

    static func newCacheURL() -> URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Harc/dictation", isDirectory: true)
        return dir.appendingPathComponent(UUID().uuidString + ".wav")
    }

    /// Normalized 0…1 level from a mono Float32 buffer (RMS mapped from −60…0 dBFS).
    static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0, let d = buffer.floatChannelData?[0] else { return 0 }
        var sum: Float = 0
        for i in 0..<n { sum += d[i] * d[i] }
        let rms = sqrtf(sum / Float(n))
        let db = rms > 0 ? 20 * log10f(rms) : -60
        let clamped = max(-60, min(0, db))
        return (clamped + 60) / 60
    }
}

/// Sendable envelope for an `AsyncStream<AVAudioPCMBuffer>` — the stream is safe
/// to hand across tasks; the compiler only flags it because the element type
/// isn't `Sendable`.
private struct DictationStreamCarrier: @unchecked Sendable {
    let stream: AsyncStream<AVAudioPCMBuffer>
}
