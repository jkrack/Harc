import AppKit
import Observation

/// One bridge per retained recording editor. Its undo stack never targets the
/// transcript, another recording or an older draft replaced by the Library.
@MainActor @Observable
final class RecordingNotesEditor: NSObject, NSTextViewDelegate {
    private(set) var activeFormats: Set<RecordingNoteFormat> = []
    private(set) var disabledFormats: Set<RecordingNoteFormat> = []
    private(set) var tasks: Set<String> = []

    @ObservationIgnored private var revealed = IndexSet()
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
        view.layoutManager?.delegate = self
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
        updatePreview(view, focused: view.window?.firstResponder === view)
        let text = view.string
        let selection = view.selectedRange()
        activeFormats = RecordingNotesMarkdown.active(in: text, selection: selection)
        if view.selectedRanges.count != 1 {
            disabledFormats = Set(RecordingNoteFormat.allCases)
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
        view.typingAttributes = RecordingNotesMarkdown.style(storage, edit: edit)
        updateFormats(view)
    }
}

extension NSAttributedString.Key {
    /// Zero hides the marker. Other values substitute one BMP character.
    static let notesPreview = NSAttributedString.Key("HarcNotesPreview")
}

/// Change glyphs only. Native editing, selection, copy, IME and undo all keep
/// the same UTF-16 positions in the original Markdown string.
extension RecordingNotesEditor: @MainActor NSLayoutManagerDelegate {
    fileprivate func updatePreview(_ view: NSTextView, focused: Bool) {
        guard !view.hasMarkedText(), let layout = view.layoutManager else { return }
        let text = view.string as NSString
        let selection = view.selectedRange()
        var next = IndexSet()
        if focused, NSMaxRange(selection) <= text.length {
            let lines = text.lineRange(for: selection)
            func touches(_ range: NSRange) -> Bool {
                NSLocationInRange(selection.location, range) || NSIntersectionRange(selection, range).length > 0
            }
            for regex in [RecordingNotesMarkdown.emphasisRegex, RecordingNotesMarkdown.linkRegex] {
                for match in regex.matches(in: view.string, range: lines) where touches(match.range) {
                    next.insert(integersIn: match.range.location..<NSMaxRange(match.range))
                }
            }
            for match in RecordingNotesMarkdown.lineRegex.matches(in: view.string, range: lines) {
                let prefix = match.range(at: 2)
                guard prefix.location != NSNotFound else { continue }
                // Heading syntax belongs to the whole line. Keep task boxes
                // clickable while typing in the body of a list item.
                if text.substring(with: prefix).hasPrefix("#") || touches(prefix) {
                    next.insert(integersIn: prefix.location..<NSMaxRange(prefix))
                }
            }
        }
        let changed = revealed.symmetricDifference(next)
        revealed = next
        // TextKit caches underline positions across the line. Invalidate each
        // affected line once, even when selecting an entire formatted note.
        var end = 0
        for range in changed.rangeView {
            let start = max(end, range.lowerBound)
            let limit = min(text.length, range.upperBound)
            guard start < limit else { continue }
            let line = text.lineRange(for: NSRange(location: start, length: limit - start))
            end = NSMaxRange(line)
            layout.invalidateGlyphs(forCharacterRange: line, changeInLength: 0, actualCharacterRange: nil)
            layout.invalidateLayout(forCharacterRange: line, actualCharacterRange: nil)
            layout.invalidateDisplay(forCharacterRange: line)
        }
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes indexes: UnsafePointer<Int>,
        font: NSFont, forGlyphRange range: NSRange
    ) -> Int {
        guard let storage = layoutManager.textStorage, range.length > 0 else { return 0 }
        var run = NSRange()
        var marker = storage.attribute(.notesPreview, at: indexes[0], effectiveRange: &run) as? Int
        if marker == nil, NSLocationInRange(indexes[range.length - 1], run) { return 0 }
        var output = Array(UnsafeBufferPointer(start: glyphs, count: range.length))
        var properties = Array(UnsafeBufferPointer(start: props, count: range.length))
        var changed = false
        for i in output.indices {
            let offset = indexes[i]
            if !NSLocationInRange(offset, run) {
                marker = storage.attribute(.notesPreview, at: offset, effectiveRange: &run) as? Int
            }
            guard let marker, !revealed.contains(offset) else { continue }
            if marker == 0 {
                properties[i].insert(.null)
            } else {
                var character = UniChar(marker)
                guard CTFontGetGlyphsForCharacters(font, &character, &output[i], 1) else { continue }
            }
            changed = true
        }
        guard changed else { return 0 }
        layoutManager.setGlyphs(output, properties: properties, characterIndexes: indexes,
                                font: font, forGlyphRange: range)
        return range.length
    }
}

/// Keep formatting commands on the first responder. Hidden retained editors
/// and unrelated text fields must never receive these commands.
final class RecordingNotesTextView: NSTextView {
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        (delegate as? RecordingNotesEditor)?.updatePreview(self, focused: true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        (delegate as? RecordingNotesEditor)?.updatePreview(self, focused: false)
        return true
    }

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
