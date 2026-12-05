import Combine
import Foundation

struct QuickThought: Codable, Equatable, Identifiable {
    let id: UUID
    let createdAt: Date
    var title = ""
    var body = ""

    var defaultTitle: String {
        "Thought · \(createdAt.formatted(date: .abbreviated, time: .shortened))"
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultTitle : trimmed
    }

    var hasContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasBody
    }

    var hasBody: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var plainText: String { "\(displayTitle)\n\n\(body)" }
}

private enum QuickThoughtDeliveryError: LocalizedError {
    case missingThought
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .missingThought: "The thought is no longer available."
        case .saveFailed: "Text was added. Retry saving the thought."
        }
    }
}

@MainActor
public final class QuickThoughtStore: ObservableObject {
    @Published private(set) var thoughts: [QuickThought] = []
    @Published private(set) var saveError: String?
    @Published private(set) var hasUnsavedChanges = false
    private(set) var loadError: String?

    private let fileURL: URL
    private var autosaveTask: Task<Void, Never>?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? URL.applicationSupportDirectory
            .appending(path: "Harc/quick-thoughts.json")
        do {
            let data = try Data(contentsOf: self.fileURL)
            thoughts = try JSONDecoder().decode([QuickThought].self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A new library has no thoughts yet.
        } catch {
            loadError = "Couldn’t open your thoughts. \(error.localizedDescription)"
        }
    }

    func newThought() -> UUID {
        if let draft = thoughts.first(where: { !$0.hasContent }) { return draft.id }
        let thought = QuickThought(id: UUID(), createdAt: Date())
        thoughts.insert(thought, at: 0)
        return thought.id
    }

    func update(_ thought: QuickThought) {
        guard let index = thoughts.firstIndex(where: { $0.id == thought.id }),
              thoughts[index] != thought else { return }
        thoughts[index] = thought
        hasUnsavedChanges = true
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func append(_ text: String, to id: UUID) throws {
        guard var thought = thoughts.first(where: { $0.id == id }) else {
            throw QuickThoughtDeliveryError.missingThought
        }
        thought.body += thought.hasBody ? "\n\n\(text)" : text
        update(thought)
        flush()
        if hasUnsavedChanges { throw QuickThoughtDeliveryError.saveFailed }
    }

    public func flush() {
        autosaveTask?.cancel()
        autosaveTask = nil
        guard loadError == nil, hasUnsavedChanges else { return }
        do {
            let data = try JSONEncoder().encode(thoughts.filter(\.hasContent))
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            hasUnsavedChanges = false
            saveError = nil
        } catch {
            saveError = "Couldn’t save your thoughts. \(error.localizedDescription)"
        }
    }
}
