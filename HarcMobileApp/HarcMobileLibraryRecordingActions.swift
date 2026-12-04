import HarcDomain
import SwiftUI

/// The Library row owns quick actions; Notes stays focused on writing.
struct HarcMobileLibraryRecordingActions: ViewModifier {
    @Environment(HarcMobileAppModel.self) private var model
    let reference: HarcMobileRecordingReference
    let host: LibraryRecordingSummary?
    let local: HarcMobileLocalRecording?
    @State private var confirmsRemoval = false
    @State private var message: String?

    private var pinned: Bool { model.recordingEdits?.isPinned(reference, hostValue: host?.pinned ?? false) ?? host?.pinned ?? false }
    private var canSync: Bool {
        if host != nil, model.recordingEdits?.entries[reference]?.needsSync == true { return true }
        guard let local else { return false }
        return local.transferState != .committed && local.transferState != .transferring
            && model.transferCoordinator?.isCodecQualifiedForTransfers == true
    }
    private var canRemove: Bool { local?.transferState == .committed && model.captureCoordinator?.isRecording != true }

    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading, allowsFullSwipe: false) { pinAction }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if local != nil { removeAction }
                if canSync { syncAction }
            }
            .contextMenu {
                pinAction
                if canSync { syncAction }
                if local != nil {
                    removeAction
                    if !canRemove { Text("Sync to your Mac before removing the iPhone copy.") }
                }
            }
            .accessibilityAction(named: pinned ? "Unpin recording" : "Pin recording") { togglePin() }
            .confirmationDialog("Remove iPhone copy?", isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("Remove iPhone copy", role: .destructive) {
                    guard let local else { return }
                    do { try model.transferCoordinator?.removeVerifiedLocalCopy(local) }
                    catch { message = "Couldn’t remove the iPhone copy. Your Mac recording is unchanged." }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your Mac has confirmed a verified copy. This removes local playback audio from this iPhone. Notes and the Mac recording stay in your Library.")
            }
            .onChange(of: model.recordingEdits?.status(for: reference)) { _, status in
                if status == .saveFailed { message = "Couldn’t save this change on iPhone. Open the recording and try saving again." }
            }
            .alert("Recording", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
    }

    private var pinAction: some View {
        Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") { togglePin() }
            .tint(HarcMobilePalette.action)
            .disabled(model.recordingEdits == nil || model.recordingEdits?.restoreError == true)
    }
    private var syncAction: some View {
        Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
            if let local, local.transferState != .committed,
               model.transferCoordinator?.isCodecQualifiedForTransfers == true {
                model.transferCoordinator?.retry(recordingUUID: local.id)
            }
            model.libraryCoordinator?.refresh()
            model.recordingEdits?.synchronize()
        }.tint(.blue)
    }
    private var removeAction: some View {
        Button("Remove iPhone copy", systemImage: "trash", role: .destructive) { confirmsRemoval = true }
            .disabled(!canRemove)
    }
    private func togglePin() { model.recordingEdits?.setPinned(!pinned, for: reference) }
}
