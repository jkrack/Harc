import AVFAudio
import Foundation

@MainActor
extension HarcMobilePlaybackSession {
    /// Serialize blocking audio-session calls off the main actor, including
    /// iOS 26 where the async AVAudioSession APIs are unavailable.
    private static let queue = DispatchQueue(label: "com.harc.mobile.playback-session",
                                             qos: .userInitiated)

    static let shared = HarcMobilePlaybackSession(
        activate: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    do {
                        let session = AVAudioSession.sharedInstance()
                        try session.setCategory(.playback, mode: .spokenAudio)
                        try session.setActive(true)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        },
        deactivate: {
            queue.async {
                try? AVAudioSession.sharedInstance().setActive(
                    false, options: .notifyOthersOnDeactivation
                )
            }
        }
    )

    /// AVAudioPlayer implicitly activates the session when preparing its
    /// output queue. Construct and prime the player in the same serial queue
    /// as explicit activation. Only the main actor uses it after handoff.
    static func preparePlayer(
        _ make: @escaping @Sendable () throws -> AVAudioPlayer
    ) async throws -> AVAudioPlayer {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let player = try make()
                    guard player.prepareToPlay() else { throw PreparationError.unavailable }
                    continuation.resume(returning: player)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private enum PreparationError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Couldn’t prepare audio for playback." }
    }

    /// beginCapture() rejects later requests and queues any final teardown.
    /// Drain it before changing the category or starting the microphone.
    static func waitForPlaybackTeardown() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}
