import Foundation
import Darwin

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
        let lexicalComponents = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard lexicalComponents.first == "",
              lexicalComponents.dropFirst().allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else { return false }
        let root = URL(fileURLWithPath: raw, isDirectory: true)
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
                return hasCanonicalFilesystemPath(root)
            }
        }
        return false
    }

    private static func hasCanonicalFilesystemPath(_ root: URL) -> Bool {
        // Both Foundation file-path standardization and symlink resolution
        // rewrite an existing /private/tmp URL to its /tmp alias.
        // realpath keeps the filesystem spelling and detects redirected parents.
        // A fresh fixture need not exist yet, so resolve its nearest existing
        // ancestor and retain only components proved absent with lstat.
        var ancestor = root
        var missingComponents: [String] = []
        while true {
            if let resolved = realpath(ancestor.path, nil) {
                defer { free(resolved) }
                var canonical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                for component in missingComponents.reversed() {
                    canonical.appendPathComponent(component, isDirectory: true)
                }
                return canonical.path == root.path
            }
            guard errno == ENOENT, ancestor.path != "/" else { return false }
            var info = stat()
            guard lstat(ancestor.path, &info) == -1, errno == ENOENT else {
                // In particular, a dangling symlink is not an absent component.
                return false
            }
            missingComponents.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
    }
}
