import AVFoundation
import HarcAudioMobile
import HarcClientStore
import HarcDomain
import UIKit
import XCTest
@testable import HarcMobile

final class HarcMobileConfigurationTests: XCTestCase {
    func testBackgroundModesContainOnlyAudio() throws {
        let modes = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes")
                as? [String]
        )
        XCTAssertEqual(modes, ["audio"])
    }

    func testRequiredPrivacyDescriptionsArePresent() {
        for key in [
            "NSMicrophoneUsageDescription",
            "NSCameraUsageDescription",
            "NSLocalNetworkUsageDescription",
        ] {
            XCTAssertFalse(
                (Bundle.main.object(forInfoDictionaryKey: key) as? String)?
                    .isEmpty ?? true
            )
        }
    }

    @MainActor
    func testPairingCameraPreviewTracksSheetLayoutBounds() {
        let controller = HarcPairingPreviewViewController(
            session: AVCaptureSession()
        )
        controller.loadViewIfNeeded()

        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.previewLayer.frame, controller.view.bounds)

        controller.view.frame = CGRect(x: 0, y: 0, width: 852, height: 393)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.previewLayer.frame, controller.view.bounds)
    }

    // NSNumber bridges integer 0 and 1 to Bool. Require an actual plist boolean.
    private func privacyBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func matchesCollectedData(_ value: Any?, reference: Data) throws -> Bool {
        guard let entries = value as? [[String: Any]] else { return false }
        var seen = Set<String>()
        for entry in entries {
            guard entry.count == 4,
                  let name = entry["NSPrivacyCollectedDataType"] as? String,
                  name.wholeMatch(of: /NSPrivacyCollectedDataType[A-Za-z0-9]+/) != nil,
                  seen.insert(name).inserted,
                  privacyBoolean(entry["NSPrivacyCollectedDataTypeLinked"]) != nil,
                  privacyBoolean(entry["NSPrivacyCollectedDataTypeTracking"]) == false,
                  let purposes = entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                  !purposes.isEmpty, Set(purposes).count == purposes.count,
                  purposes.allSatisfy({
                      $0.wholeMatch(of: /NSPrivacyCollectedDataTypePurpose[A-Za-z0-9]+/) != nil
                  }) else { return false }
        }
        // Ignore dictionary order while retaining array order and JSON scalar types.
        let expected = try JSONSerialization.jsonObject(with: reference)
        return try JSONSerialization.data(withJSONObject: entries, options: .sortedKeys)
            == JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
    }

    func testCollectedDataRequiresExactTypedNonTrackingDeclarations() throws {
        let entry: [String: Any] = [
            "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypeFixture",
            "NSPrivacyCollectedDataTypeLinked": true,
            "NSPrivacyCollectedDataTypeTracking": false,
            "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeFixture"],
        ]
        let reference = try JSONSerialization.data(withJSONObject: [entry])
        XCTAssertTrue(try matchesCollectedData([entry], reference: reference))
        XCTAssertFalse(try matchesCollectedData([], reference: reference))
        var changed = entry
        changed["NSPrivacyCollectedDataTypeLinked"] = false
        XCTAssertFalse(try matchesCollectedData([changed], reference: reference))
        for invalid in [true, 0] as [Any] {
            changed = entry
            changed["NSPrivacyCollectedDataTypeTracking"] = invalid
            let matching = try JSONSerialization.data(withJSONObject: [changed])
            XCTAssertFalse(try matchesCollectedData([changed], reference: matching))
        }
    }

    func testPackagedPrivacyManifestMatchesMobileDataAndRequiredAPIUsage() throws {
        let url = try XCTUnwrap(
            Bundle.main.url(
                forResource: "PrivacyInfo",
                withExtension: "xcprivacy"
            )
        )
        let data = try Data(contentsOf: url)
        let manifest = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        )

        XCTAssertEqual(privacyBoolean(manifest["NSPrivacyTracking"]), false)
        if let domains = manifest["NSPrivacyTrackingDomains"] {
            XCTAssertEqual(domains as? [String], [])
        }
        let reference = try XCTUnwrap(Bundle(for: HarcMobileConfigurationTests.self).url(
            forResource: "ExpectedCollectedDataTypes", withExtension: "json"
        ))
        XCTAssertTrue(try matchesCollectedData(
            manifest["NSPrivacyCollectedDataTypes"], reference: Data(contentsOf: reference)
        ))
        let accessedAPIs = try XCTUnwrap(
            manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]]
        )
        let expectedReasons = [
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
        ]
        XCTAssertEqual(accessedAPIs.count, expectedReasons.count)
        for (category, reasons) in expectedReasons {
            let declarations = accessedAPIs.filter {
                $0["NSPrivacyAccessedAPIType"] as? String == category
            }
            XCTAssertEqual(
                declarations.count,
                1,
                "Each required-reason category must appear exactly once."
            )
            let declaration = try XCTUnwrap(declarations.first)
            XCTAssertEqual(
                declaration["NSPrivacyAccessedAPITypeReasons"] as? [String],
                reasons
            )
        }
    }

    func testReleaseMetadataIsIPhoneOnlyAndMatchesExportDeclaration() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.harc.HarcMobile")
        XCTAssertEqual(
            Bundle.main.object(forInfoDictionaryKey: "UIDeviceFamily")
                as? [Int],
            [1]
        )
        XCTAssertEqual(
            Bundle.main.object(
                forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption"
            ) as? Bool,
            false
        )
#if targetEnvironment(simulator)
        // Xcode injects the arm64 requirement into device products, not the
        // simulator product. The physical-device run below remains the
        // release-metadata assertion for this key.
        XCTAssertNil(
            Bundle.main.object(
                forInfoDictionaryKey: "UIRequiredDeviceCapabilities"
            )
        )
#else
        XCTAssertEqual(
            Bundle.main.object(
                forInfoDictionaryKey: "UIRequiredDeviceCapabilities"
            ) as? [String],
            ["arm64"],
            "Only Xcode's architecture requirement is allowed; core mobile "
                + "behavior must not be hidden behind a device-model proxy."
        )
#endif
    }

    func testEmbeddedRecordingWidgetMatchesAppIdentity() throws {
        let plugins = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let widget = try XCTUnwrap(Bundle(url: plugins.appendingPathComponent("HarcMobileWidgets.appex")))
        XCTAssertEqual(widget.bundleIdentifier, "com.harc.HarcMobile.RecordingActivity")
        for key in ["CFBundleShortVersionString", "CFBundleVersion", "HarcBuildSHA"] {
            let value = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String)
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertEqual(widget.object(forInfoDictionaryKey: key) as? String, value, key)
        }
    }

    func testPublicPolicyLinkIsAPackagedHTTPSURL() throws {
        let privacyPolicy = try XCTUnwrap(
            HarcMobilePublicLinks.privacyPolicy
        )

        XCTAssertEqual(privacyPolicy.scheme, "https")
        XCTAssertEqual(
            privacyPolicy.absoluteString,
            "https://github.com/jkrack/Harc/blob/main/docs/privacy/harc-mobile-privacy-policy.md"
        )
    }

#if targetEnvironment(simulator)
    func testSimulatorCaptureStorageStillEnforcesBackupExclusion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "harc-mobile-simulator-storage-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        try FoundationHarcMobileCaptureStorageAttributes().applyAndVerify(
            .transferArtifact,
            to: root
        )
        XCTAssertEqual(
            try root.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            ).isExcludedFromBackup,
            true
        )
    }
#else
    func testPhysicalStoragePoliciesRoundTripProtectionAndBackupExclusion()
        throws
    {
        let fileManager = FileManager.default
        let applicationSupport = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let root = applicationSupport.appendingPathComponent(
            "HarcPhysicalProtectionTest-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        defer { try? fileManager.removeItem(at: root) }

        let captureAttributes =
            FoundationHarcMobileCaptureStorageAttributes()
        let activeMaster = root.appendingPathComponent("active.wav.partial")
        let transferArtifact = root.appendingPathComponent("final.wav")
        try Data([0, 1]).write(to: activeMaster)
        try Data([2, 3]).write(to: transferArtifact)

        try captureAttributes.applyAndVerify(
            .activeMaster,
            to: activeMaster
        )
        try captureAttributes.applyAndVerify(
            .transferArtifact,
            to: transferArtifact
        )
        try assertPhysicalStorageAttributes(
            at: activeMaster,
            protection: .completeUnlessOpen
        )
        try assertPhysicalStorageAttributes(
            at: transferArtifact,
            protection: .completeUntilFirstUserAuthentication
        )

        let clientStoreAttributes = FoundationClientStoreStorageAttributes()
        let transferDatabase = root.appendingPathComponent("transfer.sqlite")
        let libraryDatabase = root.appendingPathComponent("library.sqlite")
        try Data([4, 5]).write(to: transferDatabase)
        try Data([6, 7]).write(to: libraryDatabase)

        try clientStoreAttributes.applyAndVerify(
            .transfer,
            to: .database(transferDatabase)
        )
        try clientStoreAttributes.applyAndVerify(
            .libraryCache,
            to: .database(libraryDatabase)
        )
        try assertPhysicalStorageAttributes(
            at: transferDatabase,
            protection: .completeUntilFirstUserAuthentication
        )
        try assertPhysicalStorageAttributes(
            at: libraryDatabase,
            protection: .complete
        )
    }

    private func assertPhysicalStorageAttributes(
        at url: URL,
        protection: FileProtectionType
    ) throws {
        XCTAssertEqual(
            try url.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            ).isExcludedFromBackup,
            true
        )
        XCTAssertEqual(
            try FileManager.default.attributesOfItem(atPath: url.path)[
                .protectionKey
            ] as? FileProtectionType,
            protection
        )
    }
#endif

    func testStorageExhaustionQualificationArgumentParsesDurableQuota() throws {
        let argument = HarcMobileCaptureQualificationConfiguration
            .storageExhaustionArgument
        let quota = HarcMobileDurableMasterWriter.checkpointFrames * 2

        XCTAssertEqual(
            try HarcMobileCaptureQualificationConfiguration
                .storageExhaustionAfterCanonicalBytes(
                    arguments: ["HarcMobile", argument, String(quota)]
                ),
            quota
        )
    }

    func testStorageExhaustionQualificationArgumentRejectsUnsafeValues() {
        let argument = HarcMobileCaptureQualificationConfiguration
            .storageExhaustionArgument
        let minimum = HarcMobileDurableMasterWriter.checkpointFrames * 2

        XCTAssertThrowsError(try HarcMobileCaptureQualificationConfiguration
            .storageExhaustionAfterCanonicalBytes(
                arguments: ["HarcMobile", argument]
            ))
        XCTAssertThrowsError(try HarcMobileCaptureQualificationConfiguration
            .storageExhaustionAfterCanonicalBytes(
                arguments: ["HarcMobile", argument, String(minimum - 2)]
            ))
        XCTAssertThrowsError(try HarcMobileCaptureQualificationConfiguration
            .storageExhaustionAfterCanonicalBytes(
                arguments: ["HarcMobile", argument, String(minimum + 1)]
            ))
        XCTAssertThrowsError(try HarcMobileCaptureQualificationConfiguration
            .storageExhaustionAfterCanonicalBytes(
                arguments: ["HarcMobile", argument, "not-a-number"]
            ))
        XCTAssertThrowsError(try HarcMobileCaptureQualificationConfiguration
            .storageExhaustionAfterCanonicalBytes(
                arguments: [
                    "HarcMobile", argument, String(minimum),
                    argument, String(minimum),
                ]
            ))
    }

    func testUITestRootArgumentRequiresOneCanonicalUUID() throws {
        let argument = HarcMobileUITestConfiguration.rootArgument
        let rootID = UUID()

        XCTAssertEqual(
            try HarcMobileUITestConfiguration.rootID(
                arguments: ["HarcMobile", argument, rootID.uuidString]
            ),
            rootID
        )
        XCTAssertNil(try HarcMobileUITestConfiguration.rootID(
            arguments: ["HarcMobile"]
        ))
        XCTAssertThrowsError(try HarcMobileUITestConfiguration.rootID(
            arguments: ["HarcMobile", argument]
        ))
        XCTAssertThrowsError(try HarcMobileUITestConfiguration.rootID(
            arguments: ["HarcMobile", argument, "not-a-uuid"]
        ))
        XCTAssertThrowsError(try HarcMobileUITestConfiguration.rootID(
            arguments: [
                "HarcMobile", argument, rootID.uuidString,
                argument, rootID.uuidString,
            ]
        ))
    }

    func testUITestRootResetRequiresOneScopedRoot() throws {
        let rootArgument = HarcMobileUITestConfiguration.rootArgument
        let resetArgument = HarcMobileUITestConfiguration.resetRootArgument
        let rootID = UUID()

        XCTAssertFalse(try HarcMobileUITestConfiguration.shouldResetRoot(
            arguments: ["HarcMobile", rootArgument, rootID.uuidString],
            rootID: rootID
        ))
        XCTAssertTrue(try HarcMobileUITestConfiguration.shouldResetRoot(
            arguments: [
                "HarcMobile", rootArgument, rootID.uuidString, resetArgument,
            ],
            rootID: rootID
        ))
        XCTAssertThrowsError(try HarcMobileUITestConfiguration.shouldResetRoot(
            arguments: ["HarcMobile", resetArgument],
            rootID: nil
        ))
        XCTAssertThrowsError(try HarcMobileUITestConfiguration.shouldResetRoot(
            arguments: ["HarcMobile", resetArgument, resetArgument],
            rootID: rootID
        ))
    }

    @MainActor
    func testStorageExhaustionFinalizationHasVisibleTerminalState() {
        let recordingUUID = UUID()

        XCTAssertEqual(
            HarcMobileCaptureCoordinator.terminalState(
                recordingUUID: recordingUUID,
                finalizationReason: .storageExhausted
            ),
            .storageExhausted(recordingUUID: recordingUUID)
        )
    }

    func testHandoffCapacityCoversHardwareSizedInputSlices() {
        XCTAssertEqual(
            HarcMobileCaptureCoordinator.handoffFrameCapacity(
                inputSampleRate: 48_000
            ),
            48_000
        )
        XCTAssertEqual(
            HarcMobileCaptureCoordinator.handoffFrameCapacity(
                inputSampleRate: 44_100
            ),
            44_100
        )
    }

    func testHandoffCapacityPreservesFloorAndMemoryBound() {
        XCTAssertEqual(
            HarcMobileCaptureCoordinator.handoffFrameCapacity(
                inputSampleRate: 2_000
            ),
            4_096
        )
        XCTAssertEqual(
            HarcMobileCaptureCoordinator.handoffFrameCapacity(
                inputSampleRate: 384_000
            ),
            192_000
        )
        XCTAssertEqual(
            HarcMobileCaptureCoordinator.handoffFrameCapacity(
                inputSampleRate: .nan
            ),
            4_096
        )
    }

    func testCapturePathIgnoresUnchangedRouteNotifications() throws {
        let builtIn = try CaptureRouteDescriptor(
            identifier: "Built-In Microphone",
            name: "iPhone Microphone",
            sampleRateHz: 48_000,
            channelCount: 1
        )
        let headset = try CaptureRouteDescriptor(
            identifier: "Headset Microphone",
            name: "Headset Microphone",
            sampleRateHz: 48_000,
            channelCount: 1
        )

        XCTAssertFalse(HarcMobileCaptureCoordinator.capturePathRequiresRebuild(
            activeRoute: builtIn,
            currentRoute: builtIn
        ))
        XCTAssertTrue(HarcMobileCaptureCoordinator.capturePathRequiresRebuild(
            activeRoute: builtIn,
            currentRoute: headset
        ))
        XCTAssertTrue(HarcMobileCaptureCoordinator.capturePathRequiresRebuild(
            activeRoute: builtIn,
            currentRoute: nil
        ))
    }
}
