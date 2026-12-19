import Foundation

enum RecordingNoteFormat: CaseIterable, Hashable {
    case bold, italic, heading, bullet, checklist, link
}

/// Each command is a single NSTextView replacement. The ranges refer to UTF-16
/// offsets in the original draft and, for the new selection, the edited draft.
enum RecordingNotesMarkdown {
    struct Edit: Equatable {
        let range: NSRange
        let replacement: String
        let selection: NSRange
    }

    // Shared with the display pass. Only the toolbar's Markdown subset needs
    // styling. Unrecognized source stays in the draft byte for byte.
    static let emphasisRegex = try! NSRegularExpression(
        pattern: #"(?<![\\*])(\*{1,3})([^*\r\n]+)\1(?!\*)"#
    )
    static let linkRegex = try! NSRegularExpression(
        pattern: #"(?<![!\\])\[([^\[\]\r\n]+)\]\(([^)\r\n]*)\)"#
    )
    static let lineRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*)((?:#{1,3}|-(?:[ \t]+\[[ xX]\])?)[ \t])?"#,
        options: .anchorsMatchLines
    )

    static func supports(_ format: RecordingNoteFormat, in text: String, selection: NSRange) -> Bool {
        guard valid(selection, in: text) else { return false }
        switch format {
        case .bold, .italic, .link:
            return selection.length == 0 || edit(format, in: text, selection: selection) != nil
        case .heading, .bullet, .checklist:
            return true
        }
    }

    static func edit(_ format: RecordingNoteFormat, in text: String, selection: NSRange) -> Edit? {
        guard valid(selection, in: text) else { return nil }
        // Inline runs end at a line break. Wrapping across it would leave
        // unmatched markers and could turn a list prefix into ordinary text.
        if format == .bold || format == .italic || format == .link {
            let newline = (text as NSString).rangeOfCharacter(from: .newlines, options: [], range: selection)
            guard newline.location == NSNotFound else { return nil }
        }
        switch format {
        case .bold, .italic:
            return emphasis(format, text: text, selection: selection)
        case .link:
            // Reopen an existing link without nesting a second link or
            // overwriting the current URL.
            if let link = enclosing(linkRegex, text, selection) {
                let target = link.range(at: 2)
                return Edit(range: NSRange(location: target.location, length: 0),
                            replacement: "", selection: target)
            }
            let label = selection.length == 0 ? "link text" : (text as NSString).substring(with: selection)
            let start = selection.location + label.utf16.count + 3
            return Edit(range: selection, replacement: "[\(label)](https://)",
                        selection: NSRange(location: start, length: 8))
        case .heading, .bullet, .checklist:
            let marker = format == .heading ? "### " : format == .bullet ? "- " : "- [ ] "
            return lineEdit(format, marker: marker, text: text, selection: selection)
        }
    }

    static func active(in text: String, selection: NSRange) -> Set<RecordingNoteFormat> {
        guard valid(selection, in: text) else { return [] }
        var result = Set<RecordingNoteFormat>()
        let prefixes = linePrefixes(text, selection)
        if let format = prefixes.first?.format, prefixes.allSatisfy({ $0.format == format }) {
            result.insert(format)
        }
        if let match = enclosing(emphasisRegex, text, selection) {
            let width = match.range(at: 1).length
            if width >= 2 { result.insert(.bold) }
            if width != 2 { result.insert(.italic) }
        }
        if enclosing(linkRegex, text, selection) != nil { result.insert(.link) }
        return result
    }

    private static func valid(_ selection: NSRange, in text: String) -> Bool {
        let source = text as NSString
        guard selection.location >= 0, selection.location <= source.length,
              selection.length >= 0, selection.length <= source.length - selection.location else { return false }
        // AppKit ranges count UTF-16 units. A valid offset must also be at
        // the edge of a composed character, including emoji and accents.
        func isBoundary(_ offset: Int) -> Bool {
            offset == source.length || source.rangeOfComposedCharacterSequence(at: offset).location == offset
        }
        return isBoundary(selection.location) && isBoundary(NSMaxRange(selection))
    }

    private static func enclosing(
        _ regex: NSRegularExpression, _ text: String, _ selection: NSRange
    ) -> NSTextCheckingResult? {
        let line = (text as NSString).lineRange(for: NSRange(location: selection.location, length: 0))
        guard NSMaxRange(selection) <= NSMaxRange(line) else { return nil }
        return regex.matches(in: text, range: line).first { match in
            if selection == match.range { return true }
            let contents = regex === emphasisRegex ? match.range(at: 2) : match.range
            return selection.location >= contents.location && NSMaxRange(selection) <= NSMaxRange(contents)
        }
    }

    private static func emphasis(
        _ format: RecordingNoteFormat, text: String, selection: NSRange
    ) -> Edit? {
        let match = enclosing(emphasisRegex, text, selection)
        let inner = match?.range(at: 2) ?? selection
        let previousWidth = match?.range(at: 1).length ?? 0
        // One star for italic, two for bold, three for both. Toggling one
        // preserves the other without interpreting unrelated Markdown.
        let width = previousWidth ^ (format == .bold ? 2 : 1)
        let marker = String(repeating: "*", count: width)
        if let match, selection.length > 0, selection != inner, selection != match.range {
            return splitEmphasis(match, in: text as NSString, selection: selection, marker: marker)
        }
        let label = inner.length == 0
            ? (format == .bold ? "bold text" : "italic text")
            : (text as NSString).substring(with: inner)
        let range = match?.range ?? selection
        let selected: NSRange
        if selection == range {
            selected = NSRange(location: range.location + width, length: label.utf16.count)
        } else {
            selected = NSRange(location: selection.location + width - previousWidth, length: selection.length)
        }
        return Edit(range: range, replacement: marker + label + marker, selection: selected)
    }

    /// Keep whitespace between runs outside their markers. A caret still
    /// toggles the whole run, but a word selection only changes those words.
    private static func splitEmphasis(
        _ match: NSTextCheckingResult, in source: NSString, selection: NSRange, marker: String
    ) -> Edit? {
        let inner = match.range(at: 2)
        let original = source.substring(with: match.range(at: 1))
        let words = source.range(of: #"\S(?:.*\S)?"#, options: .regularExpression, range: selection)
        guard words.location != NSNotFound else { return nil }
        func kept(_ start: Int, _ end: Int) -> String {
            let range = NSRange(location: start, length: end - start)
            let value = source.substring(with: range)
            let body = value.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return value }
            return value.replacingOccurrences(of: body, with: original + body + original, options: .literal)
        }
        let before = kept(inner.location, words.location)
        let after = kept(NSMaxRange(words), NSMaxRange(inner))
        // Adjacent star runs would merge into ambiguous Markdown.
        guard marker.isEmpty || (!before.hasSuffix("*") && !after.hasPrefix("*")) else { return nil }
        let replacement = before + marker + source.substring(with: words) + marker + after
        let start = match.range.location + before.utf16.count + marker.utf16.count
        return Edit(range: match.range, replacement: replacement,
                    selection: NSRange(location: start, length: words.length))
    }

    private struct Prefix {
        let range: NSRange
        let format: RecordingNoteFormat?
    }

    private static func linePrefixes(_ text: String, _ selection: NSRange) -> [Prefix] {
        let source = text as NSString
        let lines = source.lineRange(for: selection)
        if lines.length == 0 { return [Prefix(range: lines, format: nil)] }
        var prefixes: [Prefix] = []
        var start = lines.location
        repeat {
            var end = 0, contentsEnd = 0
            source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd,
                                for: NSRange(location: start, length: 0))
            let line = NSRange(location: start, length: contentsEnd - start)
            let match = lineRegex.firstMatch(in: text, options: .anchored, range: line)
            if let range = match?.range(at: 2), range.location != NSNotFound {
                let marker = source.substring(with: range)
                let format: RecordingNoteFormat = marker.hasPrefix("#")
                    ? .heading : marker.contains("[") ? .checklist : .bullet
                prefixes.append(Prefix(range: range, format: format))
            } else {
                // Keep paragraph gaps and line endings intact in a multiline edit.
                let afterIndent = start + (match?.range(at: 1).length ?? 0)
                if afterIndent < contentsEnd || lines.length == end - start {
                    prefixes.append(Prefix(range: NSRange(location: afterIndent, length: 0), format: nil))
                }
            }
            start = end
        } while start < NSMaxRange(lines)
        return prefixes
    }

    private static func lineEdit(
        _ format: RecordingNoteFormat, marker: String, text: String, selection: NSRange
    ) -> Edit? {
        let prefixes = linePrefixes(text, selection)
        guard let first = prefixes.first else { return nil }
        let remove = prefixes.allSatisfy { $0.format == format }
        let source = text as NSString
        var start = selection.location, end = NSMaxRange(selection)
        var cursor = first.range.location
        var replacement = ""
        for prefix in prefixes {
            let range = prefix.range
            replacement += source.substring(with: NSRange(location: cursor, length: range.location - cursor))
            cursor = NSMaxRange(range)
            // A mixed selection may already contain checked tasks.
            if !remove && prefix.format == format {
                replacement += source.substring(with: range)
                continue
            }
            let inserted = remove ? "" : marker
            replacement += inserted
            func shift(_ position: Int) -> Int {
                guard position >= range.location else { return 0 }
                return inserted.utf16.count - min(position - range.location, range.length)
            }
            start += shift(selection.location)
            end += shift(NSMaxRange(selection))
        }
        let range = NSRange(location: first.range.location, length: cursor - first.range.location)
        return Edit(range: range, replacement: replacement,
                    selection: NSRange(location: start, length: end - start))
    }

    /// Build this once for the entire summary, independent of its action count.
    static func tasks(in text: String) -> Set<String> {
        guard text.contains("- [") else { return [] }
        var result = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) where line.contains("- [") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
            else { continue }
            result.insert(trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces))
        }
        return result
    }

    static func containsTask(_ task: String, in text: String) -> Bool {
        tasks(in: text).contains(taskLabel(task))
    }

    static func addingTask(_ task: String, done: Bool = false, to text: String) -> Edit? {
        let label = taskLabel(task)
        guard !label.isEmpty, !containsTask(label, in: text) else { return nil }
        let separator = text.isEmpty || text.last?.isNewline == true ? "" : "\n"
        let replacement = separator + (done ? "- [x] " : "- [ ] ") + label
        let end = text.utf16.count
        return Edit(range: NSRange(location: end, length: 0), replacement: replacement,
                    selection: NSRange(location: end + replacement.utf16.count, length: 0))
    }

    private static func taskLabel(_ task: String) -> String {
        task.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
