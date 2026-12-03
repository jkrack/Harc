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
    @State private var exportError: String?

    private var selected: QuickThought? {
        store.thoughts.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.md) {
            HStack {
                Text(isDictationPractice ? "Try Dictation" : "Quick Thoughts").font(.harcTitle)
                Spacer()
                Button("New Thought", systemImage: "square.and.pencil") {
                    store.flush()
                    selection = store.newThought()
                    editorFocused = true
                }
                .disabled(speaking || store.loadError != nil)
                Button("Done") {
                    store.flush()
                    if !store.hasUnsavedChanges { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(speaking)
            }

            if isDictationPractice {
                Text("Choose Speak, say a sentence, then Stop and Add. Review the text and choose Copy. Your practice is saved in Quick Thoughts; nothing is pasted into another app.")
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("harc.dictationPractice.instructions")
            }

            if let loadError = store.loadError {
                Text(loadError).font(.harcBody)
            } else {
                HStack(spacing: HarcSpacing.md) {
                    List(store.thoughts, selection: $selection) { thought in
                        Text(thought.displayTitle)
                            .font(.harcLabel)
                            .lineLimit(2)
                            .tag(thought.id)
                    }
                    .listStyle(.sidebar)
                    .frame(width: 210)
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
                    Text(message).font(.harcCaption)
                    Spacer()
                    Button("Retry Save") { store.flush() }
                }
            }
        }
        .padding(HarcSpacing.lg)
        .frame(width: 720, height: 440)
        .interactiveDismissDisabled(speaking || store.hasUnsavedChanges)
        .onAppear {
            if store.loadError == nil {
                selection = isDictationPractice ? store.newThought() : (store.thoughts.first?.id ?? store.newThought())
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

    private func editor(_ thought: QuickThought) -> some View {
        VStack(alignment: .leading, spacing: HarcSpacing.sm) {
            TextField(thought.defaultTitle, text: binding(\.title, in: thought))
                .accessibilityLabel("Thought title")
                .font(.harcTitle)
                .textFieldStyle(.plain)
            TextEditor(text: binding(\.body, in: thought))
                .accessibilityLabel("Thought text")
                .font(.harcBody)
                .focused($editorFocused)
                .scrollContentBackground(.hidden)
                .background(HarcTideStyle.cardFill)
                .overlay(alignment: .topLeading) {
                    if thought.body.isEmpty {
                        Text("Type or speak a thought.")
                            .font(.harcBody)
                            .foregroundStyle(.secondary)
                            .padding(HarcSpacing.sm)
                            .allowsHitTesting(false)
                    }
                }
            if let voiceError {
                Text(voiceError).font(.harcCaption)
            }
            HStack {
                voiceButton(for: thought.id)
                Spacer()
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
        }
        .id(thought.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func voiceButton(for id: UUID) -> some View {
        if speaking {
            switch dictationState.phase {
            case .listening:
                Button("Stop and Add", systemImage: "stop.fill") {
                    Task { await dictation.stopAndInsert() }
                }
                Button(dictationState.confirmingCancel ? "Discard Speech" : "Cancel") {
                    Task { await dictation.cancel() }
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
