import AVFAudio
import Foundation
import Observation
import SwiftUI

enum HarcMobileAccessibilityID {
    static let root = "harc.mobile.root"
    static let startRecording = "harc.mobile.record.start"
    static let stopRecording = "harc.mobile.record.stop"
    static let recordingBanner = "harc.mobile.record.banner"
    static let recordingBannerStop = "harc.mobile.record.banner.stop"
    static let recordingAccessoryStop =
        "harc.mobile.record.accessory.stop"
    static let localRecordings = "harc.mobile.capture.localRecordings"
    static let hostHealth = "harc.mobile.host.health"
    static let setupAndSync = "harc.mobile.setup-and-sync"
    static let searchTab = "harc.mobile.search"
    static let libraryAttention = "harc.mobile.library.attention"
    static let openReviewSample = "harc.mobile.reviewSample.open"
    static let openReviewSampleToolbar =
        "harc.mobile.reviewSample.open.toolbar"
    static let reviewSampleRoot = "harc.mobile.reviewSample.root"
    static let reviewSampleAudio = "harc.mobile.reviewSample.audio"
    static let scanPairingCode = "harc.mobile.pairing.scan"
    static let pairingWordsMatch = "harc.mobile.pairing.wordsMatch"
    static let pairingWordsMismatch = "harc.mobile.pairing.wordsMismatch"
    static let exportDisclosure = "harc.mobile.export.disclosure"
    static let exportShare = "harc.mobile.export.share"
    static let privacy = "harc.mobile.privacy"
}

enum HarcMobileReviewSample {
    static let title = "Product Planning Sample"
    static let durationSeconds = 8
    static let startedAt = Date(timeIntervalSince1970: 1_756_704_600)
    static let transcript = """
    This bundled sample demonstrates how a completed recording appears in Harc. The transcript, summary, and tags are fixed review content; they were not captured from a person and are not uploaded anywhere.
    """
    static let summary = """
    The team reviewed a product plan, confirmed the next milestone, and recorded follow-up actions. This is read-only sample content for reviewers without access to a Harc Host.
    """
    static let tags = ["sample", "planning", "offline"]
    static let requiresHost = false
    static let containsUserData = false
    static let writesClientState = false
}

struct HarcMobileReviewSampleView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var audio = HarcMobileReviewSampleAudioController()

    var body: some View {
        List {
            Section {
                Label(
                    "Bundled, read-only sample",
                    systemImage: "checkmark.shield"
                )
                Text(
                    "This sample works offline. It contains no personal data. It stays separate from your Library and is never sent to a Mac."
                )
                .foregroundStyle(.primary)
                NavigationLink("Privacy & Data") {
                    HarcMobilePrivacyView()
                }
            }

            Section("Audio") {
                Button {
                    Task { await audio.playOrStop() }
                } label: {
                    switch audio.state {
                    case .idle:
                        Label("Play synthetic sample", systemImage: "play.fill")
                    case .playing:
                        Label("Stop synthetic sample", systemImage: "stop.fill")
                    case .failed:
                        Label("Retry synthetic sample", systemImage: "arrow.clockwise")
                    }
                }
                .accessibilityIdentifier(
                    HarcMobileAccessibilityID.reviewSampleAudio
                )
                Text(
                    "The eight-second tone is generated on this iPhone and is not a recording of a person."
                )
                .font(.footnote)
                .foregroundStyle(.primary)
                if case .failed(let message) = audio.state {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            Section("Status") {
                accessibleLabeledContent("Processing", value: "Ready")
                accessibleLabeledContent(
                    "Sample audio",
                    value: "Bundled sample"
                )
                accessibleLabeledContent(
                    "Source",
                    value: "Offline review content"
                )
            }

            Section("Summary") {
                Text(HarcMobileReviewSample.summary)
            }

            Section("Transcript") {
                Text(HarcMobileReviewSample.transcript)
                    .textSelection(.enabled)
            }

            Section("Metadata") {
                accessibleLabeledContent(
                    "Title",
                    value: HarcMobileReviewSample.title
                )
                accessibleLabeledContent(
                    "Tags",
                    value: HarcMobileReviewSample.tags.joined(separator: ", ")
                )
                accessibleLabeledContent(
                    "Started",
                    value: HarcMobileReviewSample.startedAt.formatted(
                        date: .abbreviated,
                        time: .shortened
                    )
                )
            }
        }
        .foregroundStyle(.primary)
        .navigationTitle("Review Sample")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier(HarcMobileAccessibilityID.reviewSampleRoot)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: { dismiss() }) {
                    Image(systemName: "xmark")
                }
                .accessibilityLabel("Close Review Sample")
            }
        }
        .onDisappear { audio.stop() }
    }

    private func accessibleLabeledContent(
        _ title: String,
        value: String
    ) -> some View {
        Text(title + ": " + value)
    }
}

enum HarcMobilePrivacyCopy {
    static let summary = """
    Harc needs no cloud account. Your iPhone tries your Mac directly first. With Harc Remote on, your Mac can register a route with Cloudflare even when you pair locally. If a direct connection fails, your iPhone can try that route automatically. Your recordings, transcripts and notes are encrypted end to end. Cloudflare and Harc’s developer cannot read them through the relay.
    """
    static let recording = """
    Harc uses the microphone when you start recording. Optional transcript previews run on this iPhone. Harc keeps the audio here until it verifies a signed receipt that confirms your Mac saved a copy.
    """
    static let permissions = """
    The camera scans a short-lived pairing code. Local Network access helps Harc find and connect to the Mac you approve.
    """
    static let export = """
    Harc syncs only with your paired Mac. If you export a recording through the iOS share sheet or paste text into another app, that destination’s privacy practices apply.
    """
    static let relayData = """
    Cloudflare sees IP addresses, timing and traffic size. To check access and prevent abuse, the relay stores route IDs, hashed access codes, session times and connection limits. Harc’s developer can see these records and link requests with the same random ID. Your Mac authorizes each paired device’s route for up to 366 days. Records can remain after expiry, sometimes indefinitely. Harc doesn’t use these details for advertising or tracking.
    """
    static let remoteControls = """
    On your Mac, open Harc Settings → Devices & Sync. Use Manage Devices to revoke access. Forgetting the Mac on iPhone only removes the local pairing. To disable Harc Remote, turn off “Reach my Host from other networks” and restart Harc. A paired iPhone can still try a saved route. Relay records may remain.
    """
}

struct HarcMobilePrivacyView: View {
    var body: some View {
        List {
            Section("Where are my recordings?") {
                Text("Recordings are saved on this iPhone first. If you pair a Mac, Harc can send a copy to that Mac. Use Export to share a recording with another app.")
            }
            Section("Harc's privacy model") {
                Text(HarcMobilePrivacyCopy.summary)
            }
            Section("Recording and processing") {
                Text(HarcMobilePrivacyCopy.recording)
            }
            Section("Permissions") {
                Text(HarcMobilePrivacyCopy.permissions)
            }
            Section("Export") {
                Text(HarcMobilePrivacyCopy.export)
            }
            Section("What the relay can see") {
                Text(HarcMobilePrivacyCopy.relayData)
                Text(HarcMobilePrivacyCopy.remoteControls)
                    .font(.footnote)
                    .foregroundStyle(.primary)
            }
            Section("Policy and support") {
                if let privacyPolicy = HarcMobilePublicLinks.privacyPolicy {
                    Link("Read the Privacy Policy", destination: privacyPolicy)
                }
            }
        }
        .foregroundStyle(.primary)
        .navigationTitle("Privacy & Data")
        .accessibilityIdentifier(HarcMobileAccessibilityID.privacy)
    }
}

@MainActor
@Observable
final class HarcMobileReviewSampleAudioController: NSObject {
    enum State: Equatable {
        case idle
        case playing
        case failed(String)
    }

    private(set) var state: State = .idle
    private var player: AVAudioPlayer?
    private var sessionOwner: UUID?
    private var playbackGeneration: UInt64 = 0
    private var isStarting = false

    func playOrStop() async {
        guard !isStarting else { return }
        if player?.isPlaying == true {
            stop()
            return
        }
        isStarting = true
        defer { isStarting = false }
        let generation = playbackGeneration
        do {
            sessionOwner = try await HarcMobilePlaybackSession.shared.acquire(
                isCurrent: { generation == self.playbackGeneration }
            ) {
                [weak self] in self?.stop()
            }
            let player = try await HarcMobilePlaybackSession.preparePlayer {
                try AVAudioPlayer(data: HarcMobileReviewSampleAudio.makeWAV())
            }
            guard generation == playbackGeneration else { return }
            try Task.checkCancellation()
            player.delegate = self
            self.player = player
            guard player.play() else {
                throw HarcMobileReviewSampleAudioError.startFailed
            }
            self.player = player
            state = .playing
        } catch {
            guard generation == playbackGeneration else { return }
            stop()
            state = .failed(error.localizedDescription)
        }
    }

    func stop() {
        playbackGeneration &+= 1
        player?.stop()
        player = nil
        state = .idle
        releaseSession()
    }

    private func releaseSession() {
        guard let owner = sessionOwner else { return }
        sessionOwner = nil
        HarcMobilePlaybackSession.shared.release(owner)
    }

}

extension HarcMobileReviewSampleAudioController:
    @preconcurrency AVAudioPlayerDelegate
{
    func audioPlayerDidFinishPlaying(
        _ player: AVAudioPlayer,
        successfully flag: Bool
    ) {
        guard self.player === player else { return }
        self.player = nil
        state = flag
            ? .idle
            : .failed("The synthetic review sample ended unexpectedly.")
        releaseSession()
    }
}

enum HarcMobileReviewSampleAudio {
    static let sampleRate: UInt32 = 16_000
    static let channels: UInt16 = 1
    static let bitsPerSample: UInt16 = 16

    static func makeWAV() -> Data {
        let frameCount = Int(sampleRate)
            * HarcMobileReviewSample.durationSeconds
        let dataByteCount = UInt32(frameCount * MemoryLayout<Int16>.size)
        var data = Data(capacity: 44 + Int(dataByteCount))
        data.appendASCII("RIFF")
        data.appendLittleEndian(UInt32(36) + dataByteCount)
        data.appendASCII("WAVE")
        data.appendASCII("fmt ")
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(channels)
        data.appendLittleEndian(sampleRate)
        let byteRate = sampleRate * UInt32(channels)
            * UInt32(bitsPerSample / 8)
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(channels * (bitsPerSample / 8))
        data.appendLittleEndian(bitsPerSample)
        data.appendASCII("data")
        data.appendLittleEndian(dataByteCount)

        for frame in 0..<frameCount {
            let seconds = Double(frame) / Double(sampleRate)
            let phrase = Int(seconds / 0.8)
            let withinPhrase = seconds.truncatingRemainder(dividingBy: 0.8)
            let envelope = min(1, withinPhrase * 12)
                * min(1, (0.8 - withinPhrase) * 10)
            let baseFrequency = 185.0 + Double(phrase % 5) * 23.0
            let carrier = sin(2 * .pi * baseFrequency * seconds)
            let overtone = 0.28 * sin(
                2 * .pi * baseFrequency * 2.01 * seconds
            )
            let value = (carrier + overtone) * envelope * 7_500
            var sample = Int16(clamping: Int(value.rounded())).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }
}

private extension Data {
    mutating func appendASCII(_ value: String) {
        append(value.data(using: .ascii) ?? Data())
    }

    mutating func appendLittleEndian(_ value: UInt16) {
        var encoded = value.littleEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var encoded = value.littleEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }
}

private enum HarcMobileReviewSampleAudioError: LocalizedError {
    case startFailed

    var errorDescription: String? {
        "Harc could not start the synthetic review sample."
    }
}
