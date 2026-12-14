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

    @State private var previewCount: Int?

    public init(openWritingTools: (() -> Void)? = nil) {
        self.openWritingTools = openWritingTools
    }

    public var body: some View {
        Group {
            Section {
                Toggle(isOn: $prefs.diarize) {
                    SettingsControlLabel("Label different speakers", detail: "Group the transcript by voice.")
                }
                .settingsAnchor(.speakers)
                Toggle(isOn: $prefs.vadEnabled) {
                    SettingsControlLabel("Voice-activity detection", detail: "Skip silent regions during transcription. Turn off if speech is being clipped.")
                }
                .settingsAnchor(.vad)
            } header: {
                Text("Speech")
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
                    .settingsAnchor(.duration)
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
        .alert("Replace transcripts?", isPresented: Binding(
            get: { previewCount != nil },
            set: { if !$0 { previewCount = nil } }
        ), presenting: previewCount) { count in
            Button("Re-transcribe", role: .destructive) {
                if count == maintenance.reprocessBacklog { maintenance.startReprocess() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { count in
            let batch = min(count, LibraryMaintenanceStore.batchLimit)
            Text("Harc will process up to \(batch) of \(count) older recordings, newest first. New transcripts replace existing text, including corrections, and update the search index. Stopping leaves completed changes in place. Original audio stays intact.")
        }
    }

    /// Whole-library operations. Grouped here rather than under About because
    /// both are about transcript quality: one redoes transcripts with a better
    /// engine, the other makes existing ones findable.
    @ViewBuilder
    private var librarySection: some View {
        Section {
            Toggle("Blend meaning into search", isOn: $prefs.semanticSearchEnabled)
                .settingsAnchor(.semantic)
                .tint(Color.accentColor)

            LabeledContent {
                HStack(spacing: HarcSpacing.sm) {
                    Text(countText(maintenance.indexBacklog, current: "Up to date"))
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Button("Build index") { maintenance.startIndexing() }
                        .disabled(maintenance.job.isRunning || maintenance.checking || (maintenance.indexBacklog ?? 0) == 0)
                }
            } label: {
                Text("Search index")
            }
            .settingsAnchor(.index)
        } header: {
            Text("Library search")
        }
        Section {
            LabeledContent {
                HStack(spacing: HarcSpacing.sm) {
                    Text(countText(maintenance.reprocessBacklog, current: "All current"))
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                    Button("Re-transcribe…") { previewCount = maintenance.reprocessBacklog }
                        .disabled(maintenance.job.isRunning || maintenance.checking || (maintenance.reprocessBacklog ?? 0) == 0)
                }
            } label: {
                Text("Re-transcribe archive")
            }
            .settingsAnchor(.reprocess)
            if !maintenance.checking && (maintenance.indexBacklog == nil || maintenance.reprocessBacklog == nil) {
                Button("Check Library again") { Task { await maintenance.refreshBacklogs() } }
                    .disabled(maintenance.job.isRunning)
            }

            if maintenance.job.isRunning {
                maintenanceProgressRow
            } else if let outcome = maintenance.lastOutcome {
                Text(outcome)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Archive maintenance")
        } footer: {
            Text(privacyNotice + " Re-transcribing replaces transcript text and updates the search index.")
                .font(.harcLabel)
                .foregroundStyle(Color.secondary)
        }
    }

    private var privacyNotice: String {
        switch prefs.activeRuntimeRole {
        case .standalone: "Recordings are processed on this Mac."
        case .client: "These tools affect On This Mac. New Client recordings also go to your paired Host."
        case .host: "This Mac processes its Library, including recordings received from paired devices."
        }
    }

    private func countText(_ count: Int?, current: String) -> String {
        if maintenance.checking { return "Checking…" }
        guard let count else { return "Unavailable" }
        return count == 0 ? current : "\(count) waiting"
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
                Text("\(completed) of \(total)" + (maintenance.failedIndexCount > 0 ? " · \(maintenance.failedIndexCount) failed" : ""))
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
