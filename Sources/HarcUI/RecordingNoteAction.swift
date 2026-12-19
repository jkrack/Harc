import Foundation

/// Display and copy the stored Markdown. Inferring an owner or a due date from
/// colons and parentheses would change times, URLs and inline links on copy.
struct RecordingNoteAction {
    let noteTask: String
    let done: Bool
    let canAdd: Bool

    /// Keep stray lines visible among recognized actions. If there are no
    /// actions, let the view display the original Markdown or its empty state.
    static func parse(_ markdown: String) -> [Self] {
        let rows = markdown.split(whereSeparator: \.isNewline).compactMap { raw -> Self? in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            if line.hasPrefix("- ["), let end = line.firstIndex(of: "]") {
                let marker = line.dropFirst(3)[..<end]
                let rest = line[line.index(after: end)...]
                // Legacy commitment form: "- [Owner]: task".
                if rest.hasPrefix(": ") {
                    let owner = marker.trimmingCharacters(in: .whitespaces)
                    let task = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
                    if !owner.isEmpty, !owner.contains("["), !task.isEmpty {
                        return Self(noteTask: "\(owner): \(task)", done: false, canAdd: true)
                    }
                } else if marker == " " || marker == "x" || marker == "X" {
                    let task = rest.trimmingCharacters(in: .whitespaces)
                    if !task.isEmpty {
                        return Self(noteTask: task, done: marker != " ", canAdd: true)
                    }
                }
            }
            return Self(noteTask: line, done: false, canAdd: false)
        }
        return rows.contains(where: \.canAdd) ? rows : []
    }
}
