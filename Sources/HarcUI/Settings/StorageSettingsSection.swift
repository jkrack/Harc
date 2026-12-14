import SwiftUI
import HarcModels

/// Settings → About → Storage. Every location Harc writes to, with live
/// sizes and Reveal buttons — a privacy-positioned app shouldn't have
/// hidden multi-GB footprints, and uninstalling shouldn't be a scavenger
/// hunt.
struct StorageSettingsSection: View {
    @EnvironmentObject private var prefs: HarcPreferences
    @State private var sizes: [String: Int64] = [:]

    var body: some View {
        Section {
            ForEach(personalLocations, id: \.title) { location in
                row(for: location)
            }
        } header: {
            Text("Storage · Recordings and Library")
                .settingsAnchor(.storage)
        } footer: {
            Text(Self.uninstallAdvice)
                .font(.harcLabel)
                .foregroundStyle(.secondary)
        }
        .task(id: prefs.destinationPath) { await computeSizes() }
        Section("Downloaded models") {
            ForEach(modelLocations, id: \.title) { location in
                row(for: location)
            }
        }
    }

    static let uninstallAdvice = "To uninstall Harc, quit and remove the app. Keep your recordings and Library. Check Recovery in Activity before removing any support files. Caches may contain interrupted recordings."

    private struct Location {
        let title: String
        let path: String
        let detail: String
    }

    private var personalLocations: [Location] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let appSupport = "\(home)/Library/Application Support"
        return [
            Location(
                title: "Recordings & transcripts",
                path: prefs.destinationPath,
                detail: "Audio, transcript, and JSON files, organized by date"
            ),
            Location(
                title: "Library database",
                path: "\(appSupport)/Harc",
                detail: "Search index, people, dictation modes and history"
            ),
            Location(
                title: "Caches",
                path: "\(home)/Library/Caches/Harc",
                detail: "In-progress recordings, dictation clips, daemon log"
            ),
        ]
    }

    private var modelLocations: [Location] {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Application Support"
        return [
            Location(
                title: "Summarizer models",
                path: ModelStorage.defaultBase().path,
                detail: "Gemma tiers downloaded from Settings → AI Models"
            ),
            Location(
                title: "Speaker and legacy speech models",
                path: "\(appSupport)/FluidAudio/Models",
                detail: "Diarizer, VAD, and optional legacy Parakeet cache. Apple speech assets are managed by macOS elsewhere."
            ),
        ]
    }

    private func row(for location: Location) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HarcSpacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: HarcSpacing.sm) {
                    Text(location.title)
                        .font(.harcLabel.weight(.medium))
                    if let bytes = sizes[location.path] {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            .font(.harcMono)
                            .foregroundStyle(Color.secondary)
                    }
                }
                Text(location.detail)
                    .font(.harcCaption)
                    .foregroundStyle(Color.secondary)
                Text((location.path as NSString).abbreviatingWithTildeInPath)
                    .font(.harcMono)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button("Reveal") {
                NSWorkspace.shared.activateFileViewerSelecting(
                    [URL(fileURLWithPath: location.path, isDirectory: true)]
                )
            }
            .controlSize(.small)
            .accessibilityLabel("Reveal \(location.title) in Finder")
            .disabled(!FileManager.default.fileExists(atPath: location.path))
        }
        .padding(.vertical, 2)
    }

    private func computeSizes() async {
        let paths = (personalLocations + modelLocations).map(\.path).filter { !$0.isEmpty }
        let computed: [String: Int64] = await Task.detached(priority: .utility) {
            var result: [String: Int64] = [:]
            for path in paths {
                result[path] = Self.directorySize(atPath: path)
            }
            return result
        }.value
        if !Task.isCancelled { sizes = computed }
    }

    nonisolated private static func directorySize(atPath path: String) -> Int64 {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(
                forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
            ), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
