import SwiftUI
import HarcStore

/// Everything that shapes what the transcript says. These knobs used to be
/// split across three non-adjacent places — chunk duration and voice-activity
/// detection under Recording, diarization and vocabulary under Processing —
/// so tuning transcript quality meant hunting through unrelated sections.
public struct TranscriptionSettingsView: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @EnvironmentObject private var maintenance: LibraryMaintenanceStore
    private let openWritingTools: (() -> Void)?

    public init(openWritingTools: (() -> Void)? = nil) {
        self.openWritingTools = openWritingTools
    }

    public var body: some View {
        Group {
            Section {
                Toggle("Transcribe speakers (diarization)", isOn: $prefs.diarize)
                    .tint(Color.accentColor)
                Toggle("Voice-activity detection", isOn: $prefs.vadEnabled)
                    .tint(Color.accentColor)
            } header: {
                Text("Speech")
            } footer: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Speakers adds per-speaker segments to transcripts — worth keeping on for meetings, since it's what lets a downstream LLM tell participants apart.")
                    Text("Voice-activity detection skips silent regions before transcription. Faster and quieter on battery; disable if you suspect a word is being clipped.")
                }
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
            }

            Section {
                HStack {
                    Text("Chunk duration")
                    Spacer()
                    Text("\(Int(prefs.chunkDurationSeconds)) s")
                        .font(.harcCaption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }
                Slider(value: $prefs.chunkDurationSeconds, in: 15...120, step: 15)
            } header: {
                Text("Background processing")
            } footer: {
                Text("How often the transcriber processes a slice while recording continues. Shorter slices finish sooner after you stop; longer slices give the model more context per pass.")
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
            }

            if let openWritingTools {
                Section {
                    Button("Manage Vocabulary", action: openWritingTools)
                }
            }

            librarySection
        }
        .task { await maintenance.refreshBacklogs() }
    }

    /// Whole-library operations. Grouped here rather than under About because
    /// both are about transcript quality: one redoes transcripts with a better
    /// engine, the other makes existing ones findable.
    @ViewBuilder
    private var librarySection: some View {
        Section {
            Toggle("Blend meaning into search", isOn: $prefs.semanticSearchEnabled)
                .tint(Color.accentColor)

            LabeledContent {
                HStack(spacing: HarcSpacing.sm) {
                    Text(maintenance.indexBacklog == 0
                         ? "Up to date"
                         : "\(maintenance.indexBacklog) waiting")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Button("Build index") { maintenance.startIndexing() }
                        .disabled(maintenance.job.isRunning || maintenance.indexBacklog == 0)
                }
            } label: {
                Text("Search index")
            }

            LabeledContent {
                HStack(spacing: HarcSpacing.sm) {
                    Text(maintenance.reprocessBacklog == 0
                         ? "All current"
                         : "\(maintenance.reprocessBacklog) older")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Button("Re-transcribe") { maintenance.startReprocess() }
                        .disabled(maintenance.job.isRunning || maintenance.reprocessBacklog == 0)
                }
            } label: {
                Text("Re-transcribe archive")
            }

            if maintenance.job.isRunning {
                maintenanceProgressRow
            } else if let outcome = maintenance.lastOutcome {
                Text(outcome)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Library")
        } footer: {
            Text("Your audio never left this Mac, so a better speech model can be applied to everything you have already recorded — not only to what you record next. Re-transcribing replaces transcript text and rebuilds that recording's search index.")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
        }
    }

    @ViewBuilder
    private var maintenanceProgressRow: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            switch maintenance.job {
            case .reprocessing(let progress):
                ProgressView(value: progress.fraction) {
                    Text(progress.currentTitle.map { "Re-transcribing \($0)" } ?? "Re-transcribing…")
                        .font(.harcCaption)
                }
                Text("\(progress.completed) of \(progress.total)"
                     + (progress.failed > 0 ? " · \(progress.failed) failed" : ""))
                    .font(.harcCaption.monospacedDigit())
                    .foregroundStyle(.secondary)
            case .indexing(let completed, let total):
                ProgressView(value: total > 0 ? Double(completed) / Double(total) : 0) {
                    Text("Indexing transcripts…").font(.harcCaption)
                }
                Text("\(completed) of \(total)")
                    .font(.harcCaption.monospacedDigit())
                    .foregroundStyle(.secondary)
            case .idle:
                EmptyView()
            }
            HStack {
                Spacer()
                Button("Stop") { maintenance.cancel() }
                    .font(.harcCaption)
            }
        }
    }
}
