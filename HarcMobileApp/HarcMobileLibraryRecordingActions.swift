import HarcDomain
import Observation
import SwiftUI

/// Presentation survives the transient swipe-action row. SwiftUI may rebuild
/// that row as the action closes, so dialogs and alerts cannot be row-owned.
@MainActor
@Observable
final class HarcMobileLibraryActionPresenter {
    var pendingRemoval: HarcMobileLocalRecording?
    var message: String?

    func requestRemoval(
        local: HarcMobileLocalRecording?,
        captureIsActive: Bool
    ) {
        guard let local else {
            message = "This recording is stored in your Mac Library. Delete it in Harc on your Mac; remote Library deletion is not available on iPhone yet."
            return
        }
        guard local.transferState == .committed else {
            message = "This iPhone still holds the protected recording. Send it to your Mac and wait for a verified receipt before removing the iPhone copy."
            return
        }
        guard !captureIsActive else {
            message = "Finish the current recording before removing an iPhone playback copy."
            return
        }
        pendingRemoval = local
    }
}

/// The Library row owns quick actions; Notes stays focused on writing.
struct HarcMobileLibraryRecordingActions: ViewModifier {
    @Environment(HarcMobileAppModel.self) private var model
    @Environment(HarcMobileLibraryActionPresenter.self) private var actions
    let reference: HarcMobileRecordingReference
    let host: LibraryRecordingSummary?
    let local: HarcMobileLocalRecording?
    @State private var isUpdatingPin = false

    private var pinned: Bool { model.recordingEdits?.isPinned(reference, hostValue: host?.pinned ?? false) ?? host?.pinned ?? false }
    private var canSync: Bool {
        if host != nil, model.recordingEdits?.entries[reference]?.needsSync == true { return true }
        guard let local else { return false }
        return local.transferState != .committed && local.transferState != .transferring
            && model.transferCoordinator?.isCodecQualifiedForTransfers == true
    }
    func body(content: Content) -> some View {
        content
            .swipeActions(edge: .leading, allowsFullSwipe: false) { pinAction }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                removeAction
                if canSync { syncAction }
            }
            .contextMenu {
                pinAction
                if canSync { syncAction }
                removeAction
            }
            .accessibilityAction(named: pinned ? "Unpin recording" : "Pin recording") { togglePin() }
    }

    private var pinAction: some View {
        Button(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") { togglePin() }
            .tint(HarcMobilePalette.action)
            .disabled(isUpdatingPin)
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
        // A destructive swipe button tells List to animate a deletion before
        // confirmation. Keep the row until the verified removal succeeds.
        Button("Remove", systemImage: "trash") {
            requestRemoval()
        }
        .tint(.red)
    }
    private func requestRemoval() {
        actions.requestRemoval(
            local: local,
            captureIsActive: model.captureCoordinator?.isRecording == true
        )
    }
    private func togglePin() {
        guard !isUpdatingPin else { return }
        let requestedValue = !pinned
        isUpdatingPin = true
        Task { @MainActor in
            defer { isUpdatingPin = false }
            guard await model.setRecordingPinned(
                requestedValue,
                for: reference
            ) else {
                actions.message = "Pin changes aren’t available while protected Library data is locked. Unlock your iPhone and try again."
                return
            }
            await model.recordingEdits?.flushNotes()
            if model.recordingEdits?.status(for: reference) == .saveFailed {
                actions.message = "Couldn’t save this change on iPhone. Open the recording and try saving again."
            }
        }
    }
}

/// Each navigation surface has its own stable presenter. An action on a
/// transient swipe row never leaks into a different tab or sheet.
struct HarcMobileLibraryActionPresentation: ViewModifier {
    @Environment(HarcMobileAppModel.self) private var model
    @State private var actions = HarcMobileLibraryActionPresenter()

    func body(content: Content) -> some View {
        content.environment(actions)
        .confirmationDialog(
            "Remove iPhone copy?",
            isPresented: libraryRemovalIsPresented,
            titleVisibility: .visible,
            presenting: actions.pendingRemoval
        ) { recording in
            Button("Remove iPhone copy", role: .destructive) {
                actions.pendingRemoval = nil
                do {
                    guard let transfer = model.transferCoordinator,
                          model.captureCoordinator?.isRecording != true else {
                        actions.message = "Wait until recording finishes and try again."
                        return
                    }
                    try transfer.removeVerifiedLocalCopy(recording)
                } catch {
                    actions.message = "Couldn’t remove the iPhone copy. Your Mac recording is unchanged."
                }
            }
            Button("Cancel", role: .cancel) {
                actions.pendingRemoval = nil
            }
        } message: { _ in
            Text("Your Mac has confirmed a verified copy. This removes local playback audio from this iPhone. Notes and the Mac recording stay in your Library.")
        }
        .alert("Recording", isPresented: libraryMessageIsPresented) {
            Button("OK") { actions.message = nil }
        } message: {
            Text(actions.message ?? "")
        }
    }

    private var libraryRemovalIsPresented: Binding<Bool> {
        Binding(
            get: { actions.pendingRemoval != nil },
            set: { if !$0 { actions.pendingRemoval = nil } }
        )
    }

    private var libraryMessageIsPresented: Binding<Bool> {
        Binding(
            get: { actions.message != nil },
            set: { if !$0 { actions.message = nil } }
        )
    }

}
