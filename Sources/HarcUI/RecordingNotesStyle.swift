#if os(iOS)
import UIKit
#else
import AppKit
import HarcPresenceUI
#endif

extension RecordingNoteFormat {
    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .heading: "Heading"
        case .bullet: "Bulleted list"
        case .checklist: "Checklist"
        case .link: "Link"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .heading: "textformat.size"
        case .bullet: "list.bullet"
        case .checklist: "checklist"
        case .link: "link"
        }
    }
}

extension RecordingNotesMarkdown {
    /// Decorate the actual Markdown without rewriting characters, selection or undo history.
    @MainActor
    static func style(_ storage: NSTextStorage, edit: NSRange? = nil) -> [NSAttributedString.Key: Any] {
        let string = storage.string
        let text = string as NSString
        let range: NSRange
        if let edit, edit.location >= 0, NSMaxRange(edit) <= text.length {
            let start = max(0, edit.location - 1)
            let end = min(text.length, NSMaxRange(edit) + 1)
            range = text.lineRange(for: NSRange(location: start, length: end - start))
        } else {
            range = NSRange(location: 0, length: text.length)
        }
        #if os(iOS)
        let base = UIFont.preferredFont(forTextStyle: .body)
        let bold = UIFont.boldSystemFont(ofSize: base.pointSize)
        let label = UIColor.label, muted = UIColor.secondaryLabel, link = UIColor.link
        #else
        let base = NSFont.systemFont(ofSize: 14) // token-exempt: match the native editor.
        let bold = NSFont.boldSystemFont(ofSize: base.pointSize)
        let label = NSColor.labelColor, muted = NSColor.secondaryLabelColor, link = NSColor.linkColor
        #endif
        let paragraph = NSMutableParagraphStyle()
        #if os(iOS)
        paragraph.lineSpacing = 4
        #else
        paragraph.lineSpacing = HarcSpacing.xs
        #endif
        let plain: [NSAttributedString.Key: Any] = [
            .font: base, .foregroundColor: label, .paragraphStyle: paragraph,
        ]
        storage.beginEditing()
        storage.addAttributes(plain, range: range)
        storage.removeAttribute(.underlineStyle, range: range)
        storage.removeAttribute(.strikethroughStyle, range: range)
        func dim(_ range: NSRange) {
            storage.addAttribute(.foregroundColor, value: muted, range: range)
        }
        for match in RecordingNotesMarkdown.lineRegex.matches(in: string, range: range) {
            let prefix = match.range(at: 2)
            guard prefix.location != NSNotFound else { continue }
            let marker = text.substring(with: prefix)
            dim(prefix)
            let start = NSMaxRange(prefix)
            var end = 0
            text.getLineStart(nil, end: nil, contentsEnd: &end, for: prefix)
            let body = NSRange(location: start, length: end - start)
            if marker.hasPrefix("#") {
                storage.addAttribute(.font, value: bold, range: body)
            } else if marker.lowercased().contains("[x]") {
                storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: body)
                dim(body)
            }
        }
        for match in RecordingNotesMarkdown.emphasisRegex.matches(in: string, range: range) {
            let delimiter = match.range(at: 1)
            let body = match.range(at: 2)
            dim(delimiter)
            dim(NSRange(location: NSMaxRange(body), length: delimiter.length))
            let font = delimiter.length >= 2 ? bold : base
            #if os(iOS)
            let descriptor = font.fontDescriptor
            let italic = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic))
            let styled = delimiter.length == 2 ? font : italic.map { UIFont(descriptor: $0, size: font.pointSize) } ?? font
            #else
            let styled = delimiter.length == 2 ? font : NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            #endif
            storage.addAttribute(.font, value: styled, range: body)
        }
        for match in RecordingNotesMarkdown.linkRegex.matches(in: string, range: range) {
            dim(match.range)
            storage.addAttributes([
                .foregroundColor: link, .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: match.range(at: 1))
        }
        storage.endEditing()
        return plain
    }
}
