import AppKit
import SwiftUI
import Testing
import UserNotifications
import HarcMeetingDetect
@testable import HarcUI

@Suite("Capture controls and notification safety")
@MainActor
struct CaptureInteractionTests {
    @Test("Notification bodies never request capture")
    func notificationBody() {
        let tap = UNNotificationDefaultActionIdentifier
        #expect(RecordingNotificationAction.resolve(
            category: AutoStopNotification.categoryID, identifier: AutoStopNotification.identifier,
            action: tap, recordingID: 42
        ) == .open(42))
        #expect(RecordingNotificationAction.resolve(
            category: AutoStopNotification.categoryID, identifier: AutoStopNotification.identifier,
            action: tap, recordingID: nil
        ) == .open(nil))
        #expect(RecordingNotificationAction.resolve(
            category: "", identifier: RecordingNotificationAction.micOnlyIdentifier,
            action: tap, recordingID: nil
        ) == .systemAudioSettings)
        #expect(RecordingNotificationAction.resolve(
            category: MeetingNotification.categoryID, identifier: "meeting", action: tap, recordingID: nil
        ) == .reviewMeeting)
        #expect(RecordingNotificationAction.resolve(
            category: "", identifier: "other", action: tap, recordingID: nil
        ) == .ignore)
    }

    @Test("Resume and Record must be explicit and category-bound")
    func namedActions() {
        let stop = AutoStopNotification.categoryID
        let meeting = MeetingNotification.categoryID
        func resolve(_ category: String, _ action: String) -> RecordingNotificationAction {
            .resolve(category: category, identifier: "test", action: action, recordingID: 12)
        }
        #expect(resolve(stop, AutoStopNotification.resumeActionID) == .start)
        #expect(resolve(stop, AutoStopNotification.openActionID) == .open(12))
        #expect(resolve(stop, MeetingNotification.recordActionID) == .ignore)
        #expect(resolve(meeting, AutoStopNotification.resumeActionID) == .ignore)
        #expect(resolve(meeting, MeetingNotification.recordActionID) == .start)
        #expect(resolve(meeting, MeetingNotification.muteActionID) == .muteMeeting)
        #expect(resolve(meeting, MeetingNotification.dismissActionID) == .ignore)
        #expect(resolve(meeting, UNNotificationDismissActionIdentifier) == .ignore)
    }

    @Test("Mic availability is independent of speech, system audio and paste")
    func independentReadiness() {
        let bridge = HarcAppBridge(recordingState: RecordingState(), trayState: PostStopTrayState())
        bridge.captureReadinessWarning = true
        bridge.captureInputState = .init(systemAudioUnavailable: true)
        bridge.sttReady = false
        bridge.accessibilityReady = false
        bridge.dictationInsertsAtCursor = false
        bridge.autoPasteEnabled = false
        var input = bridge.localStackHealthInput()
        var items = LocalStackHealthModel.items(for: input)
        #expect(items.first { $0.id == .capture }?.state == .ready)
        #expect(LocalStackHealthModel.summary(for: items) == "Mic only")
        #expect(!items.contains { $0.id == .accessibility })
        bridge.captureInputState = .init(systemAudioEnabled: false)
        input = bridge.localStackHealthInput()
        input.dictationHotkeySet = true
        input.sttReady = true
        items = LocalStackHealthModel.items(for: input)
        #expect(items.first { $0.id == .systemAudio }?.state == .muted)
        #expect(items.first { $0.id == .dictation }?.state == .ready)
        input.dictationInsertsAtCursor = true
        items = LocalStackHealthModel.items(for: input)
        #expect(items.first { $0.id == .dictation }?.state == .muted)
        bridge.captureInputState = .init(permissionGranted: false)
        #expect(!bridge.localStackHealthInput().captureReady)
        bridge.captureInputState = .init(micAvailable: false)
        #expect(!bridge.localStackHealthInput().captureReady)
    }

    @Test("Capture controls and status text retain contrast in each Mac appearance")
    func statusContrast() throws {
        func luminance(_ color: NSColor) throws -> Double {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            func linear(_ component: CGFloat) -> Double {
                let c = Double(component)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent)
                + 0.0722 * linear(rgb.blueComponent)
        }
        func contrast(_ a: NSColor, _ b: NSColor) throws -> Double {
            let x = try luminance(a)
            let y = try luminance(b)
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua,
                     .accessibilityHighContrastDarkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let action = try? contrast(.white, NSColor(HarcBrand.captureAction))
                #expect((action ?? 0) >= 4.5, "Stop button in \(name)")
                for intent in [HarcStatusIntent.ready, .attention, .failure] {
                    let ratio = try? contrast(NSColor(Color.harc(intent)), .windowBackgroundColor)
                    #expect((ratio ?? 0) >= 4.5, "\(intent) in \(name)")
                }
            }
        }
    }
}
