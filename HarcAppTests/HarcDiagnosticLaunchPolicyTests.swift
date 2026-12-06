import Foundation
import Testing
@testable import Harc

@Suite("UI diagnostic launch isolation")
struct HarcDiagnosticLaunchPolicyTests {
    @Test(arguments: [
        "com.harc.Harc.UIPolishDiagnostic",
        "com.harc.Harc_0_test.UIPolishDiagnostic",
    ])
    func refusesOrdinaryLaunch(bundleIdentifier: String) {
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: bundleIdentifier, environment: [:]
        ) != nil)
    }

    @Test(arguments: ["0", "true", ""])
    func rejectsAmbiguousTestFlags(flag: String) {
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": flag]
        ) != nil)
    }

    @Test func acceptsIsolatedHarness() {
        // App-hosted tests can omit the root: AppDelegate supplies an isolated
        // process-specific fallback whenever HARC_UI_TESTING is enabled.
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": "1"]
        ) == nil)
    }

    @Test func rejectsBuildWithoutUITestSupport() {
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": "1"],
            supportsUITesting: false
        ) != nil)
    }

    @Test(arguments: [
        "/Users/example/Library/Application Support/Harc",
        "/private/tmp/harc-app-ui-invalid",
        "/tmp/harc-app-ui-00000000-0000-0000-0000-000000000001",
        "/private/tmp//harc-app-ui-00000000-0000-0000-0000-000000000001",
        "/private/tmp/harc-app-ui-00000000-0000-0000-0000-000000000001/./complete-dark",
        "/private/tmp/harc-app-ui-00000000-0000-0000-0000-000000000001/",
        "/private/tmp/harc-app-ui-00000000-0000-0000-0000-000000000001/../../Library",
        "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures",
        "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures/harc-app-ui-invalid",
        "/Volumes/MacMiniSDD/Recordings/harc-app-ui-00000000-0000-0000-0000-000000000001",
        "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures/harc-app-ui-00000000-0000-0000-0000-000000000001/../../Library",
    ])
    func rejectsUnsafeExplicitRoots(root: String) {
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": "1", "HARC_UI_TEST_ROOT": root]
        ) != nil)
    }

    @Test(arguments: [
        "/private/tmp/harc-app-ui-00000000-0000-0000-0000-000000000001/complete-dark",
        "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures/harc-app-ui-00000000-0000-0000-0000-000000000001/complete-dark",
    ])
    func acceptsCanonicalNestedFixtureRoot(root: String) {
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": "1", "HARC_UI_TEST_ROOT": root]
        ) == nil)
    }

    @Test func acceptsExistingCanonicalFixtureRootOnRelaunch() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("harc-app-ui-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("complete-dark", isDirectory: true)
        #expect(HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(nested.path))
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(root.path))
        #expect(HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(nested.path))
        #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
            bundleIdentifier: "com.harc.Harc.UIPolishDiagnostic",
            environment: ["HARC_UI_TESTING": "1", "HARC_UI_TEST_ROOT": nested.path]
        ) == nil)
    }

    @Test func rejectsSymlinkedAndDanglingFixtureRoots() throws {
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let target = parent.appendingPathComponent("harc-app-ui-\(UUID().uuidString)", isDirectory: true)
        let link = parent.appendingPathComponent("harc-app-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: target) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: link) }
        #expect(!HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(link.path))
        #expect(!HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(
            link.appendingPathComponent("missing", isDirectory: true).path
        ))
        try FileManager.default.removeItem(at: target)
        #expect(!HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(link.path))
        #expect(!HarcDiagnosticLaunchPolicy.isIsolatedFixtureRoot(
            link.appendingPathComponent("missing", isDirectory: true).path
        ))
    }

    @Test func leavesOtherBuildsUnchanged() {
        for identifier: String? in [nil, "com.harc.Harc", "com.harc.Harc.InventoryDiagnostic"] {
            #expect(HarcDiagnosticLaunchPolicy.rejectionMessage(
                bundleIdentifier: identifier, environment: [:]
            ) == nil)
        }
    }
}
