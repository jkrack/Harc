import AppKit
import Observation

/// One bridge per retained recording editor. Its undo stack never targets the
/// transcript, another recording or an older draft replaced by the Library.
@MainActor @Observable
final class RecordingNotesEditor: NSObject, NSTextViewDelegate {
    private(set) var activeFormats: Set<RecordingNoteFormat> = []
    private(set) var disabledFormats: Set<RecordingNoteFormat> = []
    private(set) var tasks: Set<String> = []

    @ObservationIgnored private weak var view: RecordingNotesTextView?
    @ObservationIgnored private var onChange: ((String) -> Void)?
    @ObservationIgnored private var pendingEdit: (range: NSRange, length: Int)?
    @ObservationIgnored private lazy var history: UndoManager = {
        let history = UndoManager()
        // An NSTextView undo can restore the storage without notifying its
        // delegate. Publish the restored string before autosave can run.
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(historyChanged(_:)), name: name, object: history
            )
        }
        return history
    }()

    func attach(to view: RecordingNotesTextView, onChange: @escaping (String) -> Void) {
        self.view = view
        self.onChange = onChange
        view.delegate = self
        refresh(view)
    }

    func reloadIfNeeded(_ text: String) {
        guard let view, !view.hasMarkedText(), view.string != text else { return }
        let selection = view.selectedRange()
        history.removeAllActions()
        pendingEdit = nil
        view.string = text
        let length = text.utf16.count
        let start = min(selection.location, length)
        view.setSelectedRange(NSRange(location: start, length: min(selection.length, length - start)))
        refresh(view)
    }

    func apply(_ format: RecordingNoteFormat) {
        guard let view, view.selectedRanges.count == 1,
              let edit = RecordingNotesMarkdown.edit(format, in: view.string, selection: view.selectedRange())
        else { return }
        replace(edit.range, with: edit.replacement, selecting: edit.selection)
    }

    func addTask(_ task: String, done: Bool = false) {
        guard let view, let edit = RecordingNotesMarkdown.addingTask(task, done: done, to: view.string) else { return }
        replace(edit.range, with: edit.replacement, selecting: edit.selection)
    }

    func toggleTask(at offset: Int) -> Bool {
        guard let view, view.isEditable, !view.hasMarkedText() else { return false }
        let text = view.string as NSString
        guard offset >= 0, offset < text.length else { return false }
        let line = text.lineRange(for: NSRange(location: offset, length: 0))
        guard let match = RecordingNotesMarkdown.lineRegex.firstMatch(in: view.string, range: line) else { return false }
        let prefix = match.range(at: 2)
        guard prefix.location != NSNotFound else { return false }
        let start = text.range(of: "[", options: [], range: prefix).location
        guard start != NSNotFound, NSLocationInRange(offset, NSRange(location: start, length: 3)) else { return false }
        let mark = NSRange(location: start + 1, length: 1)
        let caret = NSRange(location: NSMaxRange(prefix), length: 0)
        replace(mark, with: text.substring(with: mark) == " " ? "x" : " ", selecting: caret)
        return true
    }

    private func replace(_ range: NSRange, with value: String, selecting selection: NSRange) {
        guard let view, view.isEditable, !view.hasMarkedText() else { return }
        view.window?.makeFirstResponder(view)
        if range.length > 0 || !value.isEmpty {
            view.breakUndoCoalescing()
            view.insertText(value, replacementRange: range)
            view.breakUndoCoalescing()
        }
        view.setSelectedRange(selection)
        view.scrollRangeToVisible(selection)
        updateFormats(view)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { history }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        pendingEdit = replacementString.map {
            let count = $0.utf16.count
            return (NSRange(location: range.location, length: count), textView.string.utf16.count - range.length + count)
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let view, !history.isUndoing, !history.isRedoing else { return }
        let edit = pendingEdit
        pendingEdit = nil
        refresh(view, edit: edit?.length == view.string.utf16.count ? edit?.range : nil)
        onChange?(view.string)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        if let view { updateFormats(view) }
    }

    @objc private func historyChanged(_ notification: Notification) {
        guard let view else { return }
        pendingEdit = nil
        refresh(view)
        onChange?(view.string)
    }

    private func updateFormats(_ view: NSTextView) {
        guard !view.hasMarkedText() else { return }
        let text = view.string
        let selection = view.selectedRange()
        activeFormats = RecordingNotesMarkdown.active(in: text, selection: selection)
        if view.selectedRanges.count != 1 {
            disabledFormats = Set(RecordingNoteFormat.allCases)
        } else if selection.length == 0 {
            disabledFormats = []
        } else {
            disabledFormats = Set(RecordingNoteFormat.allCases.filter {
                !RecordingNotesMarkdown.supports($0, in: text, selection: selection)
            })
        }
    }

    /// Style the actual Markdown without changing offsets, selection or the
    /// persisted text. On keystrokes only repaint the lines touched by the edit.
    private func refresh(_ view: NSTextView, edit: NSRange? = nil) {
        guard !view.hasMarkedText(), let storage = view.textStorage else { return }
        let string = storage.string
        tasks = RecordingNotesMarkdown.tasks(in: string)
        let text = string as NSString
        let range: NSRange
        if let edit, edit.location >= 0, NSMaxRange(edit) <= text.length {
            let start = max(0, edit.location - 1)
            let end = min(text.length, NSMaxRange(edit) + 1)
            range = text.lineRange(for: NSRange(location: start, length: end - start))
        } else {
            range = NSRange(location: 0, length: text.length)
        }
        let base = NSFont.systemFont(ofSize: 14) // token-exempt: match the native editor.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = HarcSpacing.xs
        let plain: [NSAttributedString.Key: Any] = [
            .font: base, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ]
        storage.beginEditing()
        storage.addAttributes(plain, range: range)
        storage.removeAttribute(.underlineStyle, range: range)
        storage.removeAttribute(.strikethroughStyle, range: range)
        func dim(_ range: NSRange) {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range)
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
                storage.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: base.pointSize), range: body)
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
            let font = delimiter.length >= 2 ? NSFont.boldSystemFont(ofSize: base.pointSize) : base
            let styled = delimiter.length == 2 ? font : NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            storage.addAttribute(.font, value: styled, range: body)
        }
        for match in RecordingNotesMarkdown.linkRegex.matches(in: string, range: range) {
            dim(match.range)
            storage.addAttributes([
                .foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: match.range(at: 1))
        }
        storage.endEditing()
        view.typingAttributes = plain
        updateFormats(view)
    }
}

/// Keep formatting commands on the first responder. Hidden retained editors
/// and unrelated text fields must never receive these commands.
final class RecordingNotesTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, isEditable, !hasMarkedText(),
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           let editor = delegate as? RecordingNotesEditor {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "b": editor.apply(.bold)
            case "i": editor.apply(.italic)
            case "k": editor.apply(.link)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1,
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           let editor = delegate as? RecordingNotesEditor,
           editor.toggleTask(at: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))) {
            return
        }
        super.mouseDown(with: event)
    }
}
