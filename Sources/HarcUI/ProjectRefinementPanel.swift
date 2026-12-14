import SwiftUI
import HarcStore
import HarcDomain

/// Reusable local-only screen. Not installed in Library until the caller supplies
/// canonical writer authority; never attach it to a secondary-client mirror.
public struct ProjectRefinementPanel: View {
    @StateObject private var model: ProjectRefinementViewModel
    @FocusState private var focusedReview: UUID?
    @AccessibilityFocusState private var feedbackFocused: Bool
    private let onOpenRecording: (CanonicalRecordingID) -> Void

    public init(store: RecordingStore, expectedHost: LibraryMetadata, canWrite: @escaping @MainActor () -> Bool, onOpenRecording: @escaping (CanonicalRecordingID) -> Void) {
        _model = StateObject(wrappedValue: ProjectRefinementViewModel(store: store, expectedHost: expectedHost, canWrite: canWrite))
        self.onOpenRecording = onOpenRecording
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HarcSpacing.lg) {
                Text("Review connections").font(.harcTitle)
                Text("Connect recordings to projects without moving them. Your answers stay on this Mac.")
                    .font(.harcBody)
                if let feedback = model.errorMessage ?? model.statusMessage {
                    Text(feedback).font(.harcBody).accessibilityFocused($feedbackFocused)
                }
                if model.isLoading { ProgressView("Loading connections…") }
                ForEach(model.cards) { card in
                    VStack(alignment: .leading, spacing: HarcSpacing.md) {
                        Text(card.recordingTitle).font(.harcTitle)
                        Text("Link to \(card.projectName)?").font(.harcLabel)
                        Text(card.evidenceIsCurrent ? "Source excerpt" : "Original supporting excerpt").font(.harcCaption)
                        Text(card.review.quote).font(.harcBody).textSelection(.enabled)
                        if let context = card.sourceContext {
                            DisclosureGroup("Current surrounding context") {
                                Text(context).font(.harcBody).textSelection(.enabled)
                            }
                        }
                        DisclosureGroup("Why this connection?") {
                            Text("A mention can refer to another project. Review the excerpt before accepting.")
                                .font(.harcCaption)
                            Text("Project \(card.review.project.id.uuidString.prefix(8)) · Suggested by \(card.review.generatorID)")
                                .font(.harcCaption)
                        }
                        Button("Open recording") { onOpenRecording(card.review.canonicalID) }
                            .focused($focusedReview, equals: card.id)
                            .accessibilityLabel("Open recording: \(card.recordingTitle)")
                        if !card.evidenceIsCurrent {
                            Text("The source or project changed. Refresh the excerpt before accepting.")
                                .font(.harcBody)
                            if card.review.decision == .pending || card.review.decision == .unsure {
                                Button("Refresh evidence") { Task { await model.refresh(card) } }
                            }
                        }
                        HStack(spacing: HarcSpacing.md) {
                            Button("Accept") { Task { await model.decide(card, decision: .accepted) } }
                                .disabled(!card.evidenceIsCurrent)
                                .accessibilityLabel("Accept link from \(card.recordingTitle) to \(card.projectName)")
                            Button("Reject") { Task { await model.decide(card, decision: .rejected) } }
                                .accessibilityLabel("Reject \(card.recordingTitle) connection to \(card.projectName)")
                            Button("Not sure") { Task { await model.decide(card, decision: .unsure) } }
                                .accessibilityLabel("Set aside \(card.recordingTitle) connection to \(card.projectName)")
                        }
                        .disabled(model.isSaving)
                    }
                    .padding(HarcSpacing.lg)
                    .overlay(RoundedRectangle(cornerRadius: HarcSpacing.md).stroke(.secondary.opacity(0.25)))
                }
                if !model.isLoading && model.cards.isEmpty && model.errorMessage == nil {
                    if model.completedBatch {
                        Text("Review complete. You can check for more suggestions.").font(.harcBody)
                        Button("Review next 3") { Task { await model.load(deferred: model.reviewingDeferred, nextBatch: true) } }
                    } else {
                        Text("No more suggestions here. Refresh to check for new ones.").font(.harcBody)
                    }
                }
                if model.isSaving { ProgressView("Saving…") }
                if !model.confirmations.isEmpty { Text("Recent answers").font(.harcLabel) }
                ForEach(model.confirmations) { confirmation in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(confirmation.context).font(.harcLabel)
                            Text(confirmation.undone ? "Answer undone." : confirmation.message).font(.harcBody)
                        }
                        Spacer()
                        Button("Undo") { Task { await model.undo(confirmation) } }
                            .disabled(confirmation.undone || !confirmation.canUndo || model.isSaving)
                            .accessibilityLabel("Undo answer for \(confirmation.context)")
                    }
                }
                HStack {
                    Button("Refresh") { Task { await model.load() } }
                    Button("Review set-aside connections") { Task { await model.load(deferred: true) } }
                }.disabled(model.isSaving)
            }
            .padding(HarcSpacing.xl)
        }
        .task { await model.load() }
        .onDisappear { model.deactivate() }
        .onChange(of: model.cards.map(\.id)) { _, ids in focusedReview = ids.first }
        .onChange(of: model.errorMessage) { _, message in if message != nil { feedbackFocused = true } }
        .onChange(of: model.statusMessage) { _, message in if message != nil { feedbackFocused = true } }
    }
}
