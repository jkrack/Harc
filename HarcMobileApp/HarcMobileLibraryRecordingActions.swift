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
            .onChange(of: model.recordingEdits?.status(for: reference)) { _, status in
                if status == .saveFailed {
                    model.libraryActions.message = "Couldn’t save this change on iPhone. Open the recording and try saving again."
                }
            }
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
        Button("Remove", systemImage: "trash", role: .destructive) {
            requestRemoval()
        }
    }
    private func requestRemoval() {
        model.libraryActions.requestRemoval(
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
                model.libraryActions.message = "Pin changes aren’t available while protected Library data is locked. Unlock your iPhone and try again."
                return
            }
        }
    }
}
