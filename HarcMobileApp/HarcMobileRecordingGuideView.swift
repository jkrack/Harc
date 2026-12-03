import HarcPresenceUI
import SwiftUI

/// No permission requests, capture actions, pairing or model warmup on appear.
struct HarcMobileRecordingGuideView: View {
    static func shouldOffer(
        isIdle: Bool, localRecordingCount: Int, recoveredCount: Int,
        hasListingError: Bool, hasRejectedMetadata: Bool
    ) -> Bool {
        isIdle && localRecordingCount == 0 && recoveredCount == 0
            && !hasListingError && !hasRejectedMetadata
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Make a short recording to learn the flow. Pairing a Mac is optional for capture.")
                    .font(.body)
                step("1. Record", symbol: "mic", text:
                    "On the Record tab, tap the record button and allow microphone access when asked. Speak a few sentences. Harc saves audio on this iPhone as you record.")
                step("2. Stop and review", symbol: "stop.circle", text:
                    "Tap Stop. Once the audio is saved, Harc opens the recording so you can play it back. You can find it again in Recent recording or Library.")
                step("3. Read and copy", symbol: "doc.on.doc", text:
                    "Open Transcript to see on-device text when speech recognition is available. Audio stays saved if transcription is still preparing or needs another try. Use Copy for Prompt when text is available; Harc asks before copying it to the clipboard.")
                step("Add your Mac later", symbol: "desktopcomputer", text:
                    "Open Setup & Sync to pair your Mac for its Library, summaries and further processing. Saved on this iPhone and saved on your Mac are shown separately. You can keep recording without a Mac connection.")
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { HarcTideBackground() }
        .navigationTitle("Recording guide")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("harc.mobile.firstCapture.guide")
    }

    private func step(_ title: String, symbol: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.headline)
            Text(text).font(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
