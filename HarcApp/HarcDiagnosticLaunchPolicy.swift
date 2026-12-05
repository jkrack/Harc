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
            let root = URL(fileURLWithPath: raw, isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            let prefix = "harc-app-ui-"
            let components = root.pathComponents
            guard raw == root.path,
                  components.count >= 4,
                  Array(components.prefix(3)) == ["/", "private", "tmp"],
                  components[3].hasPrefix(prefix),
                  UUID(uuidString: String(components[3].dropFirst(prefix.count))) != nil else {
                return "Harc UI diagnostic refused to start: HARC_UI_TEST_ROOT must be a canonical /private/tmp/harc-app-ui-<UUID> test path."
            }
        }
        return nil
    }
}
