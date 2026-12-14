import AppKit
import HarcPresenceUI
import SwiftUI
import UniformTypeIdentifiers

struct QuickThoughtsView: View {
    @ObservedObject var store: QuickThoughtStore
    let dictation: DictationController
    @ObservedObject var dictationState: DictationState
    @ObservedObject var recordingState: RecordingState

    var isDictationPractice = false

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editorFocused: Bool
    @State private var selection: UUID?
    @State private var speaking = false
    @State private var voiceError: String?
    @State private var exportThought: QuickThought?
    @State private var confirmingExport = false
    @State private var showingExporter = false
    @State private var pendingDelete: QuickThought?
    @State private var practiceID: UUID?
    @State private var exportError: String?

    private var selected: QuickThought? {
        store.thoughts.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: HarcSpacing.xs) {
                    Text(isDictationPractice ? "Try Dictation" : "Quick Thoughts").font(HarcLibraryStyle.title)
                    Text("Write or dictate. Thoughts save on this Mac.")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("New Thought", systemImage: "square.and.pencil") {
                    store.flush()
                    selection = store.newThought()
                    editorFocused = true
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("harc.thought.new")
                .disabled(speaking || store.loadError != nil)
                Button("Done") {
                    store.flush()
                    if !store.hasUnsavedChanges { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("harc.thought.done")
                .disabled(speaking)
            }
            .padding(HarcSpacing.lg)
            if let practiceID, practiceID == selection {
                Text("Choose Speak, say a sentence, then Stop and Add. Review the text and choose Copy. Practice stays in Quick Thoughts on this Mac until you delete it.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, HarcSpacing.lg)
                    .padding(.bottom, HarcSpacing.md)
                    .accessibilityIdentifier("harc.dictationPractice.instructions")
            }
            Divider()

            if let loadError = store.loadError {
                ContentUnavailableView {
                    Label("Couldn’t Open Thoughts", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    List(store.thoughts, selection: $selection) { thought in
                        thoughtRow(thought)
                            .listRowBackground(RoundedRectangle(cornerRadius: HarcSpacing.sm)
                                .fill(selection == thought.id ? HarcLibraryStyle.selection : Color.clear))
                            .background(TideSidebarSelectionStyle().allowsHitTesting(false))
                            .tag(thought.id)
                    }
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .background(HarcLibraryStyle.sidebar)
                    .frame(width: 210)
                    .accessibilityIdentifier("harc.thought.list")
                    .disabled(speaking)
                    Divider()
                    if let selected {
                        editor(selected)
                    } else {
                        ContentUnavailableView(
                            "No Thought Selected",
                            systemImage: "text.bubble",
                            description: Text("Start a thought by typing or speaking.")
                        )
                    }
                }
                .frame(minHeight: 280)
            }

            if let message = store.saveError {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.harcCaption)
                        .foregroundStyle(Color.harc(.failure))
                    Spacer()
                    if store.hasUnsavedChanges { Button("Retry Save") { store.flush() } }
                }
                .padding(HarcSpacing.md)
            }
        }
        .background(HarcLibraryStyle.window)
        .tint(HarcLibraryStyle.accent)
        .frame(width: 800, height: 500) // token-exempt: native two-pane thought sheet.
        .interactiveDismissDisabled(speaking || store.hasUnsavedChanges)
        .onAppear {
            if store.loadError == nil {
                selection = isDictationPractice ? store.newThought() : (store.thoughts.first?.id ?? store.newThought())
                practiceID = isDictationPractice ? selection : nil
                editorFocused = selected?.hasContent == false
            }
        }
        .onChange(of: selection) { _, _ in
            store.flush()
            voiceError = nil
        }
        .onChange(of: dictationState.phase) { _, phase in
            guard speaking else { return }
            switch phase {
            case .error(let message):
                voiceError = message
                speaking = false
            case .idle, .done:
                speaking = false
            default:
                break
            }
        }
        .onDisappear { store.flush() }
        .confirmationDialog("Delete this thought from this Mac?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { thought in
            Button("Delete Thought", role: .destructive) {
                guard !speaking, store.remove(thought) else { return }
                if practiceID == thought.id { practiceID = nil }
                selection = store.thoughts.first?.id ?? store.newThought()
            }
            Button("Cancel", role: .cancel) {}
        } message: { thought in
            Text("Only “\(thought.displayTitle)” will be deleted. This cannot be undone.")
        }
        .confirmationDialog("Export thought?", isPresented: $confirmingExport) {
            Button("Choose Location…") { showingExporter = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Harc will save a text copy outside its private storage. The location you choose may sync with another service.")
        }
        .fileExporter(
            isPresented: $showingExporter,
            document: exportThought.map { ThoughtTextDocument(text: $0.plainText) },
            contentType: .plainText,
            defaultFilename: exportThought?.displayTitle
        ) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("Couldn’t Export Thought", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private func thoughtRow(_ thought: QuickThought) -> some View {
        let title = thought.title.harcTrimmedNonEmpty
        let preview = String(thought.body.prefix(160)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return VStack(alignment: .leading, spacing: HarcSpacing.xs) {
            Text(title ?? (preview.isEmpty ? "New thought" : preview))
                .font(.harcBody.weight(selection == thought.id ? .semibold : .regular))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Text(thought.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.harcCaption)
                .foregroundStyle(.secondary)
            if title != nil, !preview.isEmpty {
                Text(preview)
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, HarcSpacing.xs)
    }

    private func editor(_ thought: QuickThought) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            TextField("Name this thought", text: binding(\.title, in: thought))
                .accessibilityLabel("Thought title")
                .accessibilityIdentifier("harc.thought.title")
                .font(HarcLibraryStyle.title)
                .textFieldStyle(.plain)
            Text(thought.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                .font(.harcCaption)
                .foregroundStyle(.secondary)
            TextEditor(text: binding(\.body, in: thought))
                .accessibilityLabel("Thought text")
                .accessibilityIdentifier("harc.thought.body")
                .font(.harcBody)
                .focused($editorFocused)
                .scrollContentBackground(.hidden)
                .padding(HarcSpacing.sm)
                .background(HarcLibraryStyle.surface, in: RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: HarcLibraryStyle.cardRadius)
                        .strokeBorder(HarcLibraryStyle.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    if thought.body.isEmpty {
                        Text("Type or speak a thought.")
                            .font(.harcBody)
                            .foregroundStyle(.secondary)
                            .padding(HarcSpacing.lg)
                            .allowsHitTesting(false)
                    }
                }
            if let voiceError {
                Text(voiceError).font(.harcCaption)
            } else if !speaking && (recordingState.isActiveOrPreparing || dictationState.isActive) {
                Text("Finish the current recording or dictation to use Speak. You can still type.")
                    .font(.harcCaption)
            }
            HStack {
                if store.saveError == nil {
                    Text(store.hasUnsavedChanges ? "Saving…" : thought.hasContent ? "Saved on this Mac in Quick Thoughts" : "Draft")
                        .font(.harcCaption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("harc.thought.saveStatus")
                }
                Spacer()
            }
            Divider()
            HStack(spacing: HarcSpacing.sm) {
                voiceButton(for: thought.id)
                Spacer()
                Button(role: .destructive) { pendingDelete = thought } label: {
                    Label(thought.id == practiceID ? "Delete Practice" : "Delete", systemImage: "trash")
                }
                .disabled(!thought.hasContent || speaking)
                .accessibilityIdentifier("harc.thought.delete")
                Button("Copy", systemImage: "doc.on.doc") {
                    FrontmostAppPaster.copyOnly(thought.plainText)
                }
                .disabled(!thought.hasContent)
                Button("Export…", systemImage: "square.and.arrow.up") {
                    exportThought = thought
                    confirmingExport = true
                }
                .disabled(!thought.hasContent)
            }
            .buttonStyle(.bordered)
        }
        .padding(HarcSpacing.lg)
        .id(thought.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func voiceButton(for id: UUID) -> some View {
        if speaking {
            switch dictationState.phase {
            case .listening:
                Button("Stop and Add", systemImage: "stop.fill") {
                    dictation.requestStop()
                }
                .buttonStyle(.borderedProminent)
                Button(dictationState.confirmingCancel ? "Discard Speech" : "Cancel") {
                    dictation.requestCancellation()
                }
            case .requestingMic:
                ProgressView("Starting microphone…").controlSize(.small)
            default:
                ProgressView("Transcribing…").controlSize(.small)
            }
        } else {
            Button("Speak", systemImage: "mic.fill") {
                voiceError = nil
                Task {
                    guard !recordingState.isActiveOrPreparing, !dictationState.isActive else { return }
                    speaking = true
                    await dictation.startQuickThought { [store] text in
                        try store.append(text, to: id)
                    }
                    if !dictationState.isActive {
                        if case .error(let message) = dictationState.phase { voiceError = message }
                        speaking = false
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("harc.thought.speak")
            .disabled(recordingState.isActiveOrPreparing || dictationState.isActive)
            .help(recordingState.isActiveOrPreparing
                  ? "Stop the recording before speaking a thought."
                  : "Transcribe from your microphone on this Mac.")
        }
    }

    private func binding(_ keyPath: WritableKeyPath<QuickThought, String>, in thought: QuickThought) -> Binding<String> {
        Binding {
            store.thoughts.first { $0.id == thought.id }?[keyPath: keyPath] ?? ""
        } set: { value in
            guard var current = store.thoughts.first(where: { $0.id == thought.id }) else { return }
            current[keyPath: keyPath] = value
            store.update(current)
        }
    }
}

private struct ThoughtTextDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents,
              let text = String(data: bytes, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
