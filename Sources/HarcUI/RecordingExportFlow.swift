import AppKit
import HarcExport
import HarcStore
import SwiftUI
import UniformTypeIdentifiers

enum RecordingExportOption: String, CaseIterable, Identifiable {
    case markdown
    case docx
    case prompt
    case srt
    case vtt

    var id: String { rawValue }

    var format: ExportFormat {
        switch self {
        case .markdown: return .markdown
        case .docx: return .docx
        case .prompt: return .prompt
        case .srt: return .srt
        case .vtt: return .vtt
        }
    }

    var title: String {
        switch self {
        case .markdown: return "Markdown"
        case .docx: return "DOCX"
        case .prompt: return "LLM Prompt"
        case .srt: return "SRT Subtitles"
        case .vtt: return "WebVTT Subtitles"
        }
    }

    var description: String {
        switch self {
        case .markdown:
            return "Clean transcript Markdown for sharing and long-term storage."
        case .docx:
            return "Word document with transcript content and optional summary sections."
        case .prompt:
            return "Markdown with front matter tuned for pasting into an LLM."
        case .srt:
            return "Timed subtitles from the stored word timings, for video editors and players."
        case .vtt:
            return "Web-native timed subtitles, for browsers and HTML5 players."
        }
    }

    var iconName: String {
        switch self {
        case .markdown: return "doc.plaintext"
        case .docx: return "doc.richtext"
        case .prompt: return "sparkles"
        case .srt: return "captions.bubble"
        case .vtt: return "captions.bubble.fill"
        }
    }
}

/// Capture the requested row and its text in one value. An open editor only
/// supplies a draft for its own row. Other rows are loaded off the main actor.
struct RecordingExportSelection: Identifiable, Sendable {
    struct Editor: Sendable {
        let recordingID: Int64
        let text: String
    }

    let id = UUID()
    let recording: Recording
    let transcript: String

    func clipboardText(asPrompt: Bool, includeSummary: Bool, notesDraft: Editor?) -> String? {
        let hasTranscript = !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard asPrompt else { return hasTranscript ? transcript : nil }
        // An empty draft explicitly clears saved notes, even during autosave.
        let notes: String?
        if let notesDraft, notesDraft.recordingID == recording.id {
            notes = notesDraft.text
        } else {
            notes = recording.notesMarkdown
        }
        guard hasTranscript || notes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        else { return nil }
        return ExportService.promptString(for: recording, includeSummary: includeSummary,
                                          visibleTranscript: transcript, notesMarkdown: notes)
    }

    static func resolve(_ requested: Recording, store: RecordingStore, editor: Editor?) async -> Self? {
        guard let id = requested.id, let current = try? await store.fetch(id: id),
              !Task.isCancelled, current.deletedAt == nil, current.canonicalID == requested.canonicalID,
              current.wavPath == requested.wavPath else { return nil }
        if let editor, editor.recordingID == id {
            return Self(recording: current, transcript: editor.text)
        }
        let text = await Task.detached(priority: .userInitiated) {
            TranscriptDocument.load(recording: current).initialText
        }.value
        return Self(recording: current, transcript: text)
    }
}

struct RecordingExportDraft: Equatable {
    var option: RecordingExportOption
    var includeSummary: Bool

    init(option: RecordingExportOption = .markdown, includeSummary: Bool = true) {
        self.option = option
        self.includeSummary = includeSummary
    }

    var format: ExportFormat { option.format }

    func defaultURL(for recording: Recording) -> URL {
        ExportService.defaultDestination(for: recording, format: format)
    }

    func defaultFilename(for recording: Recording) -> String {
        defaultURL(for: recording).lastPathComponent
    }

    var contentType: UTType? {
        UTType(filenameExtension: format.filenameExtension)
    }
}

struct RecordingExportSheet: View {
    let recording: Recording
    let visibleTranscript: String?
    @Binding var draft: RecordingExportDraft
    let onCancel: () -> Void
    let onExported: () -> Void

    @State private var exportError: String?
    @State private var isExporting = false

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.lg) {
            header
            ScrollView { formatPicker }
                .frame(minHeight: 150, idealHeight: 320, maxHeight: 380)
            options
            destinationPreview
            Text("This copy can go outside Harc’s private Library and any paired Mac. Choose a folder you trust.")
                .font(.harcCaption)
                .fixedSize(horizontal: false, vertical: true)
            if let exportError {
                InlineExportError(message: exportError)
            }
            footer
        }
        .padding(HarcSpacing.xl)
        .frame(width: 520)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            Text("Export Recording")
                .font(.harcTitle.weight(.semibold))
            Text(recording.displayTitle)
                .font(.harcLabel)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var formatPicker: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            Text("Format")
                .font(.harcTitle)
            ForEach(RecordingExportOption.allCases) { option in
                Button {
                    draft.option = option
                    exportError = nil
                } label: {
                    HStack(alignment: .top, spacing: HarcSpacing.md) {
                        Image(systemName: option.iconName)
                            .frame(width: 20)
                            .foregroundStyle(draft.option == option ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                            HStack {
                                Text(option.title)
                                    .font(.harcLabel.weight(.semibold))
                                Spacer()
                                Text(".\(option.format.filenameExtension)")
                                    .font(.harcCaption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(option.description)
                                .font(.harcCaption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(HarcSpacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(formatBackground(for: option))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            // Subtitles are pure timed transcript — a summary toggle that
            // silently does nothing would be a lie in a checkbox.
            if draft.option != .srt && draft.option != .vtt {
                Toggle("Include summary and action items when available", isOn: $draft.includeSummary)
                Text(summaryOptionDescription)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Subtitles use the original timed words. Document exports include later corrections.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var destinationPreview: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            Text("Filename")
                .font(.harcTitle)
            HStack(spacing: HarcSpacing.sm) {
                Image(systemName: "doc")
                    .foregroundStyle(.secondary)
                Text(draft.defaultFilename(for: recording))
                    .font(.harcBody.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(HarcSpacing.md)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var footer: some View {
        HStack {
            Button("Cancel", role: .cancel, action: onCancel)
            Spacer()
            Button {
                runExport()
            } label: {
                if isExporting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Choose Destination…", systemImage: "square.and.arrow.up")
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(isExporting)
        }
    }

    private var summaryOptionDescription: String {
        if hasSummaryContent {
            return "The selected export can include this recording's summary and action items."
        }
        return "This recording does not have a generated summary yet, so the export will contain the transcript."
    }

    private var hasSummaryContent: Bool {
        !(recording.summaryMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(recording.actionItemsMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private func formatBackground(for option: RecordingExportOption) -> some ShapeStyle {
        draft.option == option ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)
    }

    private func runExport() {
        let panel = NSSavePanel()
        let defaultURL = draft.defaultURL(for: recording)
        panel.directoryURL = defaultURL.deletingLastPathComponent()
        panel.nameFieldStringValue = defaultURL.lastPathComponent
        if let contentType = draft.contentType {
            panel.allowedContentTypes = [contentType]
        } else {
            panel.allowedContentTypes = []
        }
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            isExporting = true
            do {
                try ExportService.write(
                    recording: recording,
                    format: draft.format,
                    to: url,
                    includeSummary: draft.includeSummary,
                    visibleTranscript: visibleTranscript
                )
                exportError = nil
                isExporting = false
                onExported()
            } catch {
                isExporting = false
                exportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

private struct InlineExportError: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: HarcSpacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.harc(.failure))
            Text(message)
                .font(.harcBody)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(HarcSpacing.md)
        .background(Color.harc(.failure).opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
