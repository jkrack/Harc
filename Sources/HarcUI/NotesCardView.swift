import SwiftUI
import HarcPresenceUI

/// A window-local snapshot for Copy for Prompt. Keystrokes do not need to
/// invalidate the whole Library while the recording's autosave is pending.
@MainActor
final class RecordingNotesDraft {
    var pending: RecordingExportSelection.Editor?
}

/// Editable free-form notes card, shared by the recording and session
/// detail panes. Autosaves on pause (~1.5s after the last keystroke) and
/// flushes on disappear, mirroring the transcript editor's contract: what's
/// on screen is what's saved.
///
/// Agents append to the same field through harc-mcp, so an external edit
/// can land while the card is visible — the draft refreshes only when the
/// user hasn't diverged from the last loaded value (same guard the session
/// title uses).
struct NotesCardView: View {
    /// Identity of the row the notes belong to — the draft reloads when
    /// this changes.
    let itemID: Int64
    /// Current persisted value, from the observing parent.
    let notes: String?
    var title = "Notes"
    var expandsEditor = false
    var isActive = true
    var summary: SummaryCardView? = nil
    var promptDraft: RecordingNotesDraft? = nil
    let onSave: (String?) async throws -> Void

    @State private var draft = ""
    @State private var lastLoaded: String?
    @State private var saveError: String?
    @State private var dirty = false
    @State private var autosaveTask: Task<Void, Never>? = nil
    @FocusState private var focused: Bool

    @State private var editor = RecordingNotesEditor()

    var body: some View {
        Group {
            if expandsEditor {
                recordingWorkspace
            } else {
                VStack(alignment: .leading, spacing: HarcSpacing.sm) {
                    HStack {
                        Text(title)
                            .font(.harcCaption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        status
                    }
                    noteText
                }
                .padding(HarcSpacing.md)
                .background(HarcTideStyle.cardFill, in: RoundedRectangle(cornerRadius: HarcTideStyle.cardRadius))
            }
        }
        .background {
            if isActive {
                Button("Save notes now") { flush() }
                    .keyboardShortcut("s", modifiers: [.command])
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .task(id: itemID) {
            draft = notes ?? ""
            lastLoaded = notes
            dirty = false
            saveError = nil
        }
        .onChange(of: notes) { _, newValue in
            // External change (agent append, other window). Refresh only if
            // the user hasn't typed past the last loaded state.
            if !dirty {
                draft = newValue ?? ""
                dirty = false
            }
            lastLoaded = newValue
        }
        .onChange(of: draft) { _, _ in
            // Reverting before the delay expires must also replace the pending
            // save. An earlier write may already have reached the database.
            guard dirty || draft != (lastLoaded ?? "") else { return }
            dirty = true
            scheduleAutosave()
        }
        .onChange(of: isActive) { _, active in
            if !active {
                focused = false
                flush()
            }
        }
        .onDisappear { flush() }
    }

    /// Change the layout around a single AppKit editor. Recreating the editor
    /// on resize or when hiding the summary would discard selection and undo.
    private var recordingWorkspace: some View {
        GeometryReader { geometry in
            let size = geometry.size
            // token-exempt: minimum usable widths for the tools and summary controls.
            let sideBySide = size.width >= 600
            let layout = sideBySide
                ? AnyLayout(HStackLayout(alignment: .top, spacing: HarcSpacing.md))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: HarcSpacing.md))
            let splitHeight = max(0, size.height - HarcSpacing.md)
            // token-exempt: keep the insertion point and summary accessible even
            // below the expanded waveform in the smallest Library window.
            let editorHeight = summary == nil || sideBySide ? size.height : max(112, splitHeight * 0.55)
            ScrollView {
                layout {
                    writingPane
                        .frame(height: editorHeight)
                    if let summary {
                        ScrollView {
                            summary.environment(editor)
                        }
                        .accessibilityIdentifier("harc.notes.reference")
                        .frame(width: sideBySide ? max(260, size.width * 0.39) : size.width, // token-exempt: summary controls and text width.
                               height: sideBySide ? size.height : max(112, splitHeight - editorHeight))
                        .background(HarcTideStyle.cardFill)
                        .clipShape(RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius))
                        .overlay(cardBorder)
                    }
                }
            }
            .accessibilityIdentifier("harc.notes.workspace")
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var writingPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: HarcSpacing.sm) {
                RecordingNotesToolbar(editor: editor)
                Spacer(minLength: 0)
                status
            }
            .padding(.horizontal, HarcSpacing.md)
            .padding(.vertical, HarcSpacing.sm)
            Divider()
            noteText
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(HarcTideStyle.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius))
        .overlay(cardBorder)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius)
            .strokeBorder(HarcTideStyle.cardBorder)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private var status: some View {
        if let saveError {
            Label(saveError, systemImage: "exclamationmark.triangle.fill")
                .font(.harcCaption)
                .foregroundStyle(Color.harc(.attention))
                .lineLimit(2)
                .help(saveError)
            Button("Retry") { flush() }
                .controlSize(.small)
                .accessibilityLabel("Retry saving notes")
        } else if dirty {
            Text("Editing…")
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .fixedSize()
        } else {
            Text("Saved")
                .font(.harcCaption)
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityIdentifier("harc.notes.saved")
        }
    }

    private var noteText: some View {
        Group {
            if expandsEditor {
                TranscriptDetailEditor(notes: Binding(get: { draft }, set: { value in
                    draft = value
                    promptDraft?.pending = .init(recordingID: itemID, text: value)
                }), editor: editor)
            } else {
                TextEditor(text: $draft)
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("harc.notes.editor")
            }
        }
        .font(.harcBody)
        .frame(minHeight: 40, maxHeight: expandsEditor ? .infinity : 140)
        .overlay(alignment: .topLeading) {
            if draft.isEmpty {
                Text("Add context, links, or follow-ups.")
                    .font(.harcBody)
                    .foregroundStyle(.tertiary)
                    .padding(.top, expandsEditor ? HarcSpacing.md : HarcSpacing.sm)
                    .padding(.leading, expandsEditor ? 14 : 5) // token-exempt: match native editor insets.
                    .allowsHitTesting(false)
            }
        }
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { [text = draft] in
            try? await Task.sleep(for: autosaveDelay)
            guard !Task.isCancelled else { return }
            await save(text: text)
        }
    }

    private var autosaveDelay: Duration {
        #if DEBUG
        // Let isolated UI tests leave a section/recording with an unsaved
        // draft deliberately, without racing the normal debounce interval.
        let environment = ProcessInfo.processInfo.environment
        if environment["HARC_UI_TESTING"] == "1",
           environment["HARC_UI_TEST_DEFER_NOTES_AUTOSAVE"] == "1" {
            return .seconds(30)
        }
        #endif
        return .seconds(1.5)
    }

    private func flush() {
        autosaveTask?.cancel()
        guard dirty else { return }
        let text = draft
        Task { await save(text: text) }
    }

    private func save(text: String) async {
        guard dirty else { return }
        do {
            try await onSave(text.isEmpty ? nil : text)
            if promptDraft?.pending?.recordingID == itemID, promptDraft?.pending?.text == text {
                promptDraft?.pending = nil
            }
            dirty = (draft != text)
            lastLoaded = text.isEmpty ? nil : text
            saveError = nil
        } catch {
            saveError = "Couldn't save: \(error.localizedDescription)"
        }
    }
}
