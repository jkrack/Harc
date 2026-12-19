import SwiftUI
import HarcPresenceUI
import AppKit
import HarcStore
import HarcModels
import HarcSummarize

/// Renders summary availability, progress, failures and generated content.
/// All state resolution lives in the pure `SummaryCardState.resolve(...)` helper;
/// this view's only job is to translate its observed environment into that
/// helper's primitive inputs and lay out each case.
public struct SummaryCardView: View {
    let recording: Recording
    let store: RecordingStore?
    let activeSummarizerID: String
    let hasTranscript: Bool
    let transcriptIsLoading: Bool
    let showActionItems: Bool
    let onOpenModels: () -> Void
    let onClearSummary: (Int64) -> Void

    // Only a recording's own Notes pane supplies a destination.
    @Environment(RecordingNotesEditor.self) private var notesEditor: RecordingNotesEditor?
    @State private var isStale = false

    private struct SummarySource: Equatable {
        let transcript: String?
        let wordCount: Int?
    }

    @EnvironmentObject private var queueStore: SummarizationQueueStore
    @EnvironmentObject private var modelStore: ModelManagerStore

    public init(
        recording: Recording,
        store: RecordingStore? = nil,
        activeSummarizerID: String,
        hasTranscript: Bool = true,
        transcriptIsLoading: Bool = false,
        showActionItems: Bool = true,
        onOpenModels: @escaping () -> Void,
        onClearSummary: @escaping (Int64) -> Void
    ) {
        self.recording = recording
        self.store = store
        self.activeSummarizerID = activeSummarizerID
        self.hasTranscript = hasTranscript
        self.transcriptIsLoading = transcriptIsLoading
        self.showActionItems = showActionItems
        self.onOpenModels = onOpenModels
        self.onClearSummary = onClearSummary
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            if case .summary = state, isStale {
                stalenessBanner
            }
            card
        }
        // Count long transcripts off the main actor, only when the source
        // changes. Draft edits and player ticks don't invalidate this task.
        .task(id: SummarySource(transcript: recording.transcriptText, wordCount: recording.summarySourceWordCount)) {
            let stale = await Self.checkStaleness(recording)
            guard !Task.isCancelled else { return }
            isStale = stale
        }
    }

    @concurrent
    private static func checkStaleness(_ recording: Recording) async -> Bool {
        SummaryCardState.isStale(recording: recording)
    }

    private var state: SummaryCardState {
        SummaryCardState.resolve(
            recording: recording,
            isInFlight: recording.id.map { queueStore.current == $0 } ?? false,
            isQueued: recording.id.map { queueStore.isQueued($0) && queueStore.current != $0 } ?? false,
            position: recording.id.flatMap { queueStore.position($0) },
            totalInFlight: queueStore.totalInFlight,
            isSummarizerInstalled: modelStore.state(of: activeSummarizerID).isInstalled,
            hasTranscript: hasTranscript,
            lastFailure: recording.id.flatMap { queueStore.lastFailures[$0] }
        )
    }

    @ViewBuilder private var card: some View {
        switch state {
        case .empty:
            emptyCard
        case .installRequired:
            installRequiredCard
        case .transcriptRequired:
            if transcriptIsLoading {
                ProgressView("Loading transcript…")
            } else {
                transcriptRequiredCard
            }
        case .queued(let position, let totalInFlight):
            queuedCard(position: position, totalInFlight: totalInFlight)
        case .inFlight:
            inFlightCard
        case .failed(let message):
            failedCard(message: message)
        case .skipped(let message):
            skippedCard(message: message)
        case .summary:
            summaryCard
        }
    }

    // MARK: - Cards

    private var emptyCard: some View {
        tintedContainer {
            HStack(spacing: HarcSpacing.md) {
                Image(systemName: "sparkles")
                    .foregroundStyle(HarcTideStyle.cyan)
                Text("No summary yet.")
                    .font(.harcBody)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button("Generate") { enqueueSelf() }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                    .controlSize(.small)
            }
        }
    }

    private var installRequiredCard: some View {
        Group {
            if let descriptor = ModelCatalog.descriptor(for: activeSummarizerID) {
                ModelRequirementView(
                    title: "Needs \(descriptor.displayName)",
                    description: "Generate summaries and action items from your meeting transcripts.",
                    actionTitle: "Open Models Settings",
                    action: onOpenModels
                )
            } else {
                tintedContainer {
                    Text("Active summarizer model is unknown.")
                        .font(.harcBody)
                        .foregroundStyle(Color.harc(.failure))
                }
            }
        }
    }

    private var transcriptRequiredCard: some View {
        tintedContainer {
            HStack(spacing: HarcSpacing.md) {
                Image(systemName: "text.badge.xmark")
                    .foregroundStyle(Color.harc(.attention))
                VStack(alignment: .leading, spacing: 2) {
                    Text("No transcript available")
                        .font(.harcBody)
                        .foregroundStyle(Color.primary)
                    Text("Summaries need transcript text. Re-transcribe this audio before generating a summary.")
                        .font(.harcLabel)
                        .foregroundStyle(Color.secondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func queuedCard(position: Int, totalInFlight: Int) -> some View {
        tintedContainer {
            HStack(spacing: HarcSpacing.md) {
                Image(systemName: "clock")
                    .foregroundStyle(Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Summarization queued")
                        .font(.harcBody)
                        .foregroundStyle(Color.primary)
                    Text("Queued · #\(position) of \(totalInFlight)")
                        .font(.harcLabel)
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
                Spacer()
                Button("Cancel") { cancelSelf() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private var inFlightCard: some View {
        tintedContainer {
            HStack(alignment: .top, spacing: HarcSpacing.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Summarizing with \(currentModelDisplay)…")
                        .font(.harcBody)
                        .foregroundStyle(Color.primary)
                    Text(liveThroughputText ?? currentModelResourceHint)
                        .font(.harcLabel)
                        .foregroundStyle(Color.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                Spacer()
                Button("Cancel") { cancelSelf() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func failedCard(message: String) -> some View {
        tintedContainer {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack(spacing: HarcSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.harc(.attention))
                    Text("Summarization failed")
                        .font(.harcBody)
                        .foregroundStyle(Color.primary)
                    Spacer()
                }
                Text(message)
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: HarcSpacing.sm) {
                    Button("Retry") { enqueueSelf() }
                        .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                        .controlSize(.small)
                    Button("Dismiss") { dismissFailureOnSelf() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    private func skippedCard(message: String) -> some View {
        tintedContainer {
            VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                HStack(spacing: HarcSpacing.sm) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(Color.harc(.attention))
                    Text("Summarization skipped")
                        .font(.harcBody)
                        .foregroundStyle(Color.primary)
                    Spacer()
                }
                Text(message)
                    .font(.harcLabel)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: HarcSpacing.sm) {
                    Button("Generate") { enqueueSelf() }
                        .buttonStyle(.borderedProminent)
                    .foregroundStyle(HarcTideStyle.onAccent)
                        .controlSize(.small)
                    Button("Dismiss") { dismissFailureOnSelf() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    private var summaryCard: some View {
        tintedContainer {
            VStack(alignment: .leading, spacing: HarcSpacing.md) {
                summaryHeader
                Divider()
                Text(markdown: recording.summaryMarkdown ?? "")
                    .font(.harcBody)
                    .lineSpacing(HarcSpacing.xs)
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if showActionItems, let items = parsedActionItems, !items.isEmpty {
                    actionItemsLabel
                    actionItemsList(items)
                } else if showActionItems, let raw = recording.actionItemsMarkdown?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                          !raw.isEmpty {
                    actionItemsLabel
                    if raw.lowercased() == "_none identified._" {
                        Text("No action items identified.")
                            .font(.harcLabel)
                            .italic()
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    } else {
                        // Parser couldn't extract structured items but the
                        // column has content — render the raw markdown so the
                        // user sees what the model produced rather than a
                        // silently-dropped section.
                        Text(markdown: raw)
                            .font(.harcBody)
                            .foregroundStyle(Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private var summaryHeader: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "sparkles")
                    .foregroundStyle(HarcTideStyle.cyan)
                Text("Harc summary")
                    .font(.harcLabel.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize()
                Spacer()
                Button(action: enqueueSelf) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Regenerate with the active summarizer")

                Menu {
                    Button("Copy summary") {
                        if let s = recording.summaryMarkdown { copyToPasteboard(s) }
                    }
                    Button("Copy action items") {
                        if let a = recording.actionItemsMarkdown { copyToPasteboard(a) }
                    }
                    Divider()
                    Button("Clear summary", role: .destructive) {
                        if let id = recording.id { onClearSummary(id) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

        }
        .help(summaryProvenance)
    }

    private var summaryProvenance: String {
        let model = "Generated with \(persistedTierDisplay)"
        guard let when = recording.summaryGeneratedAt else { return model }
        return "\(model) · \(RelativeTimeFormatter.relativeOrDated(when))"
    }


    private var actionItemsLabel: some View {
        Text("ACTION ITEMS")
            .font(.harcCaption)
            .foregroundStyle(Color.secondary)
    }

    private func actionItemsList(_ items: [RecordingNoteAction]) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                actionItemRow(item, index: index)
            }
        }
    }

    private func actionItemRow(_ item: RecordingNoteAction, index: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.sm) {
            if item.canAdd, notesEditor == nil {
                Text("•").foregroundStyle(.secondary)
            }
            Text(item.noteTask)
                .font(.harcBody)
                .strikethrough(item.done)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if item.canAdd, let notesEditor {
                Spacer(minLength: 0)
                AddActionButton(editor: notesEditor, item: item, index: index)
            }
        }
    }

    private struct AddActionButton: View {
        let editor: RecordingNotesEditor
        let item: RecordingNoteAction
        let index: Int

        var body: some View {
            let task = item.noteTask
            let copied = editor.tasks.contains(task)
            Button {
                editor.addTask(task, done: item.done)
            } label: {
                Image(systemName: copied ? "checkmark" : "plus")
                    .font(.harcLabel.weight(.semibold))
                    .foregroundStyle(copied ? Color.harc(.ready) : HarcTideStyle.cyan)
                    .frame(width: HarcSpacing.xl, height: HarcSpacing.xl)
                    .background(copied ? .clear : HarcTideStyle.selection,
                                in: RoundedRectangle(cornerRadius: HarcSpacing.xs))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(copied)
            .accessibilityLabel(copied ? "Added to notes, \(task)" : "Add to notes, \(task)")
            .accessibilityIdentifier("harc.notes.addAction.\(index)")
            .help(copied ? "Added to notes" : "Add to notes as a checklist item")
        }
    }

    private var stalenessBanner: some View {
        NativeStatusCallout(intent: .warning) {
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.harc(.attention))
                Text("Summary is based on an older transcript.")
                    .font(.harcLabel)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Regenerate") { enqueueSelf() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    // MARK: - Helpers

    @ViewBuilder
    private func tintedContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(HarcSpacing.md)
        .background(notesEditor == nil ? HarcTideStyle.cardFill : .clear,
                    in: RoundedRectangle(cornerRadius: HarcTideStyle.cardRadius))
    }

    private var parsedActionItems: [RecordingNoteAction]? {
        guard let body = recording.actionItemsMarkdown else { return nil }
        return RecordingNoteAction.parse(body)
    }

    private var persistedTierDisplay: String {
        guard let id = recording.summaryModelID,
              let d = ModelCatalog.descriptor(for: id) else {
            return recording.summaryModelID ?? "unknown"
        }
        return tierName(d.tier, fallback: d.displayName)
    }

    private var currentModelDisplay: String {
        guard let d = ModelCatalog.descriptor(for: activeSummarizerID) else {
            return activeSummarizerID
        }
        return "\(d.displayName) (\(d.id))"
    }

    /// Live on-device throughput while THIS recording's job is generating.
    /// Nil before the first snapshot (model load, prompt processing) — the
    /// static resource hint shows instead.
    private var liveThroughputText: String? {
        guard let id = recording.id, queueStore.current == id,
              let stats = queueStore.liveStats else { return nil }
        return "\(stats.generatedTokens) tokens · \(Int(stats.tokensPerSecond.rounded())) tok/s on-device"
    }

    private var currentModelResourceHint: String {
        guard let d = ModelCatalog.descriptor(for: activeSummarizerID) else {
            return "Model identity unavailable."
        }
        let size = ByteCountFormatter.string(fromByteCount: d.totalBytes, countStyle: .file)
        return "\(size) on disk · recommends \(d.recommendedRAMGB) GB RAM"
    }

    private func tierName(_ tier: ModelTier, fallback: String) -> String {
        switch tier {
        case .standard: return "Standard"
        case .quality:  return "Quality"
        case .pro:      return "Pro"
        case .max:      return "Max"
        case .ultra:    return "Ultra"
        case .singleton: return fallback
        }
    }

    private func enqueueSelf() {
        guard let id = recording.id else { return }
        Task {
            do {
                if let store {
                    try await store.requestSummaryJob(
                        recordingID: id,
                        modelID: activeSummarizerID,
                        reason: .manual
                    )
                    try await store.clearSummaryStatus(id: id)
                }
                await queueStore.queue.enqueue(id)
            } catch {
                try? await store?.updateSummaryStatus(
                    id: id,
                    kind: .failed,
                    message: error.localizedDescription
                )
            }
        }
    }

    private func cancelSelf() {
        guard let id = recording.id else { return }
        Task {
            try? await store?.cancelSummaryJob(recordingID: id)
            await queueStore.queue.cancel(id)
        }
    }

    private func dismissFailureOnSelf() {
        guard let id = recording.id else { return }
        queueStore.dismissFailure(id)
        Task { try? await recordingStoreClearSummaryStatus(id: id) }
    }

    private func recordingStoreClearSummaryStatus(id: Int64) async throws {
        guard let store else { return }
        try await store.clearSummaryStatus(id: id)
    }

    private func copyToPasteboard(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
    }
}

// Tiny helper so `Text(markdown:)` reads clearly at call site. Uses
// AttributedString rather than LocalizedStringKey because the input is
// model-generated content — LocalizedStringKey would reinterpret `%@`-style
// substrings as format specifiers and run the string through Bundle
// localization lookup. AttributedString.init(markdown:) parses inline
// markdown safely; the verbatim fallback covers any parse failure.
private extension Text {
    init(markdown: String) {
        if let attr = try? AttributedString(markdown: markdown) {
            self.init(attr)
        } else {
            self.init(verbatim: markdown)
        }
    }
}
