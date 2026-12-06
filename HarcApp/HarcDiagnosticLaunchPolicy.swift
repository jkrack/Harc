import Foundation

/// The UI-polish build must never run the ordinary app bootstrap. Check this
/// before constructing SwiftUI state or AppDelegate, which otherwise shares
/// Harc's Application Support and Keychain paths despite the separate bundle ID.
enum HarcDiagnosticLaunchPolicy {
    static var supportsIsolatedUITesting: Bool {
#if DEBUG
        true
#else
        false
#endif
    }

    static func rejectionMessage(
        bundleIdentifier: String?,
        environment: [String: String],
        supportsUITesting: Bool = supportsIsolatedUITesting
    ) -> String? {
        guard bundleIdentifier?.hasSuffix(".UIPolishDiagnostic") == true else { return nil }
        guard supportsUITesting, environment["HARC_UI_TESTING"] == "1" else {
            return "Harc UI diagnostic refused to start: a Debug build with HARC_UI_TESTING=1 is required for isolated data."
        }
        if let raw = environment["HARC_UI_TEST_ROOT"],
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard isIsolatedFixtureRoot(raw) else {
                return "Harc UI diagnostic refused to start: HARC_UI_TEST_ROOT must be a canonical UUID-scoped path under /private/tmp or the approved SSD UI-test fixtures directory."
            }
        }
        return nil
    }

    static func isIsolatedFixtureRoot(_ raw: String) -> Bool {
        let root = URL(fileURLWithPath: raw, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard raw == root.path else { return false }
        let prefix = "harc-app-ui-"
        let components = root.pathComponents
        for parent in ["/private/tmp", "/Volumes/MacMiniSDD/HarcBuilds/UITestFixtures"] {
            let parentComponents = URL(fileURLWithPath: parent).pathComponents
            guard components.count > parentComponents.count,
                  Array(components.prefix(parentComponents.count)) == parentComponents else { continue }
            let directory = components[parentComponents.count]
            if directory.hasPrefix(prefix),
               UUID(uuidString: String(directory.dropFirst(prefix.count))) != nil {
                return true
            }
        }
        return false
    }
}
