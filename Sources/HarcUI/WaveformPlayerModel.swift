import Foundation
import Combine

protocol WaveformAudioPlaying: Sendable {
    func load(url: URL) async throws
    func play() async
    func pause() async
    func seek(to seconds: Double) async
    var currentTime: Double { get async }
    var duration: Double { get async }
    var isPlaying: Bool { get async }
}

extension TranscriptAudioPlayer: WaveformAudioPlaying {}

enum WaveformAudioState: Equatable {
    case idle, loading, ready, unavailable, failed
}

@MainActor
public final class WaveformPlayerModel: ObservableObject {
    private static var sharedModels: [String: WaveformPlayerModel] = [:]
    static func shared(for url: URL?) -> WaveformPlayerModel {
        let key = url?.path ?? "-"
        if let existing = sharedModels[key] { return existing }
        let created = WaveformPlayerModel()
        if sharedModels.count > 16 { sharedModels.removeAll() }
        sharedModels[key] = created
        return created
    }

    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var audioState: WaveformAudioState = .idle

    private let makePlayer: @MainActor () -> any WaveformAudioPlaying
    private var player: (any WaveformAudioPlaying)?
    private var pollTimer: Timer?
    private var loadedURL: URL?
    private var generation = UUID()

    init(makePlayer: @escaping @MainActor () -> any WaveformAudioPlaying = { TranscriptAudioPlayer() }) {
        self.makePlayer = makePlayer
    }

    func isReady(for url: URL) -> Bool {
        audioState == .ready && loadedURL == url
    }

    func load(url: URL) async {
        guard !Task.isCancelled else { return }
        guard loadedURL != url || audioState != .ready else { return }
        let attempt = UUID()
        generation = attempt
        let previous = player
        player = nil
        loadedURL = nil
        stopPolling()
        isPlaying = false
        currentTime = 0
        duration = 0
        audioState = .loading
        await previous?.pause()

        // Each load owns its player. A cancelled, slow predecessor cannot
        // replace the audio or presentation of the newly selected recording.
        let candidate = makePlayer()
        do {
            try Task.checkCancellation()
            try await candidate.load(url: url)
            let length = await candidate.duration
            try Task.checkCancellation()
            guard generation == attempt else { await candidate.pause(); return }
            guard length.isFinite, length > 0 else {
                audioState = .unavailable
                return
            }
            player = candidate
            loadedURL = url
            duration = length
            audioState = .ready
        } catch {
            guard generation == attempt else { return }
            if Task.isCancelled || error is CancellationError {
                audioState = .idle
            } else if case AudioPlaybackError.fileMissing = error {
                audioState = .unavailable
            } else {
                audioState = .failed
            }
        }
    }

    func unload() async {
        generation = UUID()
        let previous = player
        player = nil
        loadedURL = nil
        stopPolling()
        isPlaying = false
        currentTime = 0
        duration = 0
        audioState = .idle
        await previous?.pause()
    }

    func toggle() async {
        if isPlaying { await pause() } else { await play() }
    }

    func play() async {
        guard audioState == .ready, let player else { return }
        let attempt = generation
        await player.play()
        let playing = await player.isPlaying
        guard generation == attempt else { await player.pause(); return }
        isPlaying = playing
        if playing { startPolling() }
    }

    func pause() async {
        let previous = player
        isPlaying = false
        stopPolling()
        await previous?.pause()
    }

    func seek(to seconds: Double, andPlay: Bool) async {
        guard audioState == .ready, let player else { return }
        let attempt = generation
        await player.seek(to: seconds)
        let time = await player.currentTime
        guard generation == attempt else { return }
        currentTime = time
        if andPlay { await play() }
    }

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                let attempt = self.generation
                let time = await player.currentTime
                let playing = await player.isPlaying
                guard self.generation == attempt else { return }
                self.currentTime = time
                if !playing && self.isPlaying {
                    self.isPlaying = false
                    self.stopPolling()
                }
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
