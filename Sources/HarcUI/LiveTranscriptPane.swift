import SwiftUI
import HarcPresenceUI

/// The transcript as it accumulates during a recording.
///
/// `AppDelegate` has always piped chunk results into
/// `RecordingState.livePreviewText` — the task that does it is even commented
/// "Pipe transcript updates into the UI" — but nothing read the property, so
/// the Library showed "No Item Selected" through a 45-minute meeting while a
/// complete transcript sat in memory a few feet away.
///
/// This is deliberately not a live caption feed. Chunks land roughly once a
/// minute, so the text arrives a paragraph at a time; the product's stance
/// that reliability beats latency is about not chasing word-by-word output,
/// not about hiding the work. Seeing paragraphs appear is what tells you the
/// recording is being transcribed rather than merely being recorded.
struct LiveTranscriptPane: View {
    @ObservedObject var recordingState: RecordingState
    // Sampled by the blob's own timeline; do not observe meters on the full
    // transcript pane or repaint long transcripts at the audio cadence.
    let audioLevel: () -> Double
    /// Seconds since the last chunk landed, from the bridge's transcript
    /// clock. Nil when nothing has landed yet.
    let lastUpdateAge: String?
    var sttReady: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var transcript: String {
        recordingState.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if transcript.isEmpty {
                waitingState
            } else {
                transcriptScroll
            }
        }
    }

    private var header: some View {
        HStack(spacing: HarcSpacing.sm) {
            HarcPresenceBlob(
                state: recordingState.isStopping ? .saving : .recording,
                size: .mini,
                showsSymbol: false,
                audioLevel: audioLevel
            )
            .accessibilityHidden(true)
            Text(recordingState.isStopping ? "Finishing…" : "Recording")
                .font(HarcTideStyle.title)
            // TimelineView rather than a Timer: the pane only exists while
            // recording, so its clock should start and stop with it.
            if recordingState.recordingStartedAt != nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(recordingState.elapsedText(at: context.date))
                        .font(HarcTideStyle.numeral.monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }
            Spacer()
            if !sttReady && !recordingState.isStopping {
                Text("Transcription pending").font(.harcCaption).foregroundStyle(.secondary)
            } else if let lastUpdateAge {
                Text(lastUpdateAge)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, HarcSpacing.xl)
        .padding(.vertical, HarcSpacing.md)
    }

    /// Before the first chunk there is genuinely nothing to show, and silence
    /// there reads as "transcription isn't running". Say what is happening and
    /// roughly when the first text will appear.
    private var waitingState: some View {
        VStack(spacing: HarcSpacing.md) {
            Spacer()
            HarcPresenceBlob(
                state: recordingState.isStopping ? .saving : .recording,
                size: .standard,
                audioLevel: audioLevel
            )
            .accessibilityHidden(true)
            Text(recordingState.isStopping ? "Finishing your recording" : (sttReady ? "Listening for speech" : "Recording audio"))
                .font(.harcTitle.weight(.semibold))
            Text(recordingState.isStopping
                ? "Completing audio and transcript processing. Your recording will appear in the Library when ready."
                : (sttReady
                    ? "Text appears in sections as speech is processed. Audio continues recording between updates."
                    : "Transcription will retry when speech processing is available."))
                .font(.harcBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var transcriptScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(transcript)
                    .font(.harcBody)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(HarcSpacing.xl)
                    .id(Self.bottomAnchor)
            }
            // Follow the text as it grows; the interesting end of a live
            // transcript is always the newest one.
            .onChange(of: recordingState.livePreviewText) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(Self.bottomAnchor, anchor: .bottom)
                }
            }
        }
    }

    private static let bottomAnchor = "harc.live.transcript.bottom"
}
