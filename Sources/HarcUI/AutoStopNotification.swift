import Foundation
import UserNotifications

import HarcMeetingDetect

/// Default taps navigate. Only named actions from the matching category can start audio.
public enum RecordingNotificationAction: Equatable, Sendable {
    case start, open(Int64?), systemAudioSettings, reviewMeeting, muteMeeting, ignore
    public static let micOnlyIdentifier = "com.harc.mic-only-fallback"

    public static func resolve(
        category: String, identifier: String, action: String, recordingID: Int64?
    ) -> Self {
        switch category {
        case AutoStopNotification.categoryID:
            switch action {
            case AutoStopNotification.resumeActionID: return .start
            case AutoStopNotification.openActionID, UNNotificationDefaultActionIdentifier:
                return .open(recordingID)
            default: return .ignore
            }
        case MeetingNotification.categoryID:
            switch action {
            case MeetingNotification.recordActionID: return .start
            case MeetingNotification.muteActionID: return .muteMeeting
            case UNNotificationDefaultActionIdentifier: return .reviewMeeting
            default: return .ignore
            }
        default:
            return identifier == micOnlyIdentifier && action == UNNotificationDefaultActionIdentifier
                ? .systemAudioSettings : .ignore
        }
    }
}

public enum AutoStopNotification {
    public static let categoryID = "harc.autoStopped"
    public static let resumeActionID = "harc.autoStopped.resume"
    public static let openActionID = "harc.autoStopped.open"
    public static let identifier = "harc.autoStopped"

    public static let recordingKey = "harc.recordingID"

    @MainActor public static func registerCategories() {
        let resume = UNNotificationAction(
            identifier: resumeActionID,
            title: "Resume",
            options: [.foreground]
        )
        let open = UNNotificationAction(
            identifier: openActionID,
            title: "Open Recording",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: categoryID,
            actions: [resume, open],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([
            MeetingNotificationPresenter.category(), category
        ])
    }

    /// Post the auto-stop notification. Silently no-op if the user hasn't
    /// granted notification permission.
    public static func post(
        reason: AutoStopController.StopReason,
        duration: TimeInterval?,
        thresholdMinutes: Int,
        recordingID: Int64?
    ) {
        let content = UNMutableNotificationContent()
        content.title = "Harc"
        content.subtitle = "Recording auto-stopped"
        content.body = body(reason: reason, duration: duration, thresholdMinutes: thresholdMinutes)
        if let recordingID { content.userInfo[recordingKey] = recordingID }
        content.categoryIdentifier = categoryID
        content.threadIdentifier = identifier
        content.sound = nil

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        Task {
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    public static func withdraw() {
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    // MARK: - Body copy

    private static func body(
        reason: AutoStopController.StopReason,
        duration: TimeInterval?,
        thresholdMinutes: Int
    ) -> String {
        let durationPart = duration.map { formatDuration($0) + " · " } ?? ""
        switch reason {
        case .silence:
            return "\(durationPart)no audio for \(thresholdMinutes) min."
        case .hardCap:
            return "\(durationPart)hit max recording length."
        case .captureStalled:
            return "\(durationPart)audio capture stopped. Audio up to that point was saved."
        }
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h) h \(m) min" }
        return "\(m) min"
    }
}
