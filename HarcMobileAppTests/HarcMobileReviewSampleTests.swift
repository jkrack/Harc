import Foundation
import XCTest
@testable import HarcMobile

final class HarcMobileReviewSampleTests: XCTestCase {
    func testReviewSampleIsOfflineReadOnlyAndContainsNoUserData() {
        XCTAssertFalse(HarcMobileReviewSample.requiresHost)
        XCTAssertFalse(HarcMobileReviewSample.containsUserData)
        XCTAssertFalse(HarcMobileReviewSample.writesClientState)
        XCTAssertFalse(HarcMobileReviewSample.title.isEmpty)
        XCTAssertFalse(HarcMobileReviewSample.transcript.isEmpty)
        XCTAssertFalse(HarcMobileReviewSample.summary.isEmpty)
        XCTAssertFalse(HarcMobileReviewSample.tags.isEmpty)
    }

    func testSyntheticReviewAudioIsCanonicalMonoPCM16WAV() throws {
        let audio = HarcMobileReviewSampleAudio.makeWAV()
        let expectedPayload = Int(HarcMobileReviewSampleAudio.sampleRate)
            * HarcMobileReviewSample.durationSeconds
            * MemoryLayout<Int16>.size

        XCTAssertEqual(audio.count, 44 + expectedPayload)
        XCTAssertEqual(String(data: audio[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: audio[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: audio[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(try uint16(audio, offset: 20), 1)
        XCTAssertEqual(
            try uint16(audio, offset: 22),
            HarcMobileReviewSampleAudio.channels
        )
        XCTAssertEqual(
            try uint32(audio, offset: 24),
            HarcMobileReviewSampleAudio.sampleRate
        )
        XCTAssertEqual(
            try uint16(audio, offset: 34),
            HarcMobileReviewSampleAudio.bitsPerSample
        )
        XCTAssertEqual(try uint32(audio, offset: 40), UInt32(expectedPayload))
        XCTAssertTrue(audio[44...].contains { $0 != 0 })
    }

    func testCriticalAccessibilityIdentifiersAreUnique() {
        let identifiers = [
            HarcMobileAccessibilityID.root,
            HarcMobileAccessibilityID.startRecording,
            HarcMobileAccessibilityID.stopRecording,
            HarcMobileAccessibilityID.recordingBanner,
            HarcMobileAccessibilityID.recordingBannerStop,
            HarcMobileAccessibilityID.recordingAccessoryStop,
            HarcMobileAccessibilityID.localRecordings,
            HarcMobileAccessibilityID.hostHealth,
            HarcMobileAccessibilityID.setupAndSync,
            HarcMobileAccessibilityID.searchTab,
            HarcMobileAccessibilityID.openReviewSample,
            HarcMobileAccessibilityID.openReviewSampleToolbar,
            HarcMobileAccessibilityID.reviewSampleRoot,
            HarcMobileAccessibilityID.reviewSampleAudio,
            HarcMobileAccessibilityID.scanPairingCode,
            HarcMobileAccessibilityID.pairingWordsMatch,
            HarcMobileAccessibilityID.pairingWordsMismatch,
            HarcMobileAccessibilityID.exportDisclosure,
            HarcMobileAccessibilityID.exportShare,
            HarcMobileAccessibilityID.privacy,
        ]
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        XCTAssertTrue(identifiers.allSatisfy { $0.hasPrefix("harc.mobile.") })
    }

    func testPrivacyExplainsEncryptedContentAndReusableRelayRoutes() {
        let summary = HarcMobilePrivacyCopy.summary
        XCTAssertTrue(summary.contains("no cloud account"))
        XCTAssertTrue(summary.contains("Cloudflare"))
        XCTAssertTrue(summary.contains("encrypted end to end"))
        XCTAssertTrue(summary.contains("cannot read"))

        let disclosure = HarcMobilePrivacyCopy.relayData
        XCTAssertTrue(disclosure.contains("IP addresses"))
        XCTAssertTrue(disclosure.contains("stores route IDs"))
        XCTAssertTrue(disclosure.contains("session times"))
        XCTAssertTrue(disclosure.contains("link requests"))
        XCTAssertTrue(disclosure.contains("366 days"))
        XCTAssertTrue(disclosure.contains("can remain after expiry"))
        XCTAssertTrue(disclosure.contains("indefinitely"))
        XCTAssertTrue(disclosure.contains("advertising or tracking"))
    }

    func testPrivacyDistinguishesForgettingFromRevokingAccess() {
        let controls = HarcMobilePrivacyCopy.remoteControls
        XCTAssertTrue(controls.contains("Devices & Sync"))
        XCTAssertTrue(controls.contains("Manage Devices"))
        XCTAssertTrue(controls.contains("revoke"))
        XCTAssertTrue(controls.contains("restart Harc"))
        XCTAssertTrue(controls.contains("Forgetting"))
    }

    func testPrivacyPreservesLocalRecordingAndSharingBoundaries() {
        XCTAssertTrue(HarcMobilePrivacyCopy.recording.contains("microphone"))
        XCTAssertTrue(HarcMobilePrivacyCopy.recording.contains("signed receipt"))
        XCTAssertTrue(HarcMobilePrivacyCopy.permissions.contains("Local Network"))
        XCTAssertTrue(HarcMobilePrivacyCopy.export.contains("share sheet"))
    }

    private func uint16(_ data: Data, offset: Int) throws -> UInt16 {
        let range = offset..<(offset + MemoryLayout<UInt16>.size)
        let bytes = try XCTUnwrap(data.subdata(in: range).withUnsafeBytes {
            $0.loadUnaligned(as: UInt16.self)
        })
        return UInt16(littleEndian: bytes)
    }

    private func uint32(_ data: Data, offset: Int) throws -> UInt32 {
        let range = offset..<(offset + MemoryLayout<UInt32>.size)
        let bytes = try XCTUnwrap(data.subdata(in: range).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self)
        })
        return UInt32(littleEndian: bytes)
    }
}
