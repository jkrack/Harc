import SwiftUI
import AppKit

/// Native editing for the transcript and expanded recording notes. Both retain
/// their native editor across section changes and restore editing availability
/// explicitly when revealed.
///
/// SwiftUI wrapper around `NSTextView` (not `TextEditor`) because the two
/// things this surface must do are things `TextEditor` cannot: apply a
/// background attribute to an arbitrary range (find match, playback word
/// highlight) and report clicked character offsets for click-to-seek.
public struct TranscriptDetailEditor: NSViewRepresentable {
    public enum ContentRole: Equatable {
        case transcript
        case notes
    }

    @Environment(\.isEnabled) private var isEnabled
    @Binding public var text: String
    public let highlightRange: NSRange?
    public let onCommandClick: (Int) -> Void
    public let contentRole: ContentRole
    private var notesEditor: RecordingNotesEditor?
    /// Session time (ms) for a character offset, or nil to draw no stamp —
    /// the timestamp gutter (audit P1-6). The caller returns nil while the
    /// editor is dirty: offsets shift under edits and a stale WordIndex
    /// would stamp the wrong times, the quiet cousin of the old
    /// "timestamps approximate" banner.
    public let timestampForOffset: ((Int) -> Int?)?

    public init(
        text: Binding<String>,
        highlightRange: NSRange?,
        onCommandClick: @escaping (Int) -> Void,
        timestampForOffset: ((Int) -> Int?)? = nil,
        contentRole: ContentRole = .transcript
    ) {
        self._text = text
        self.highlightRange = highlightRange
        self.onCommandClick = onCommandClick
        self.timestampForOffset = timestampForOffset
        self.contentRole = contentRole
    }

    init(notes: Binding<String>, editor: RecordingNotesEditor) {
        self.init(text: notes, highlightRange: nil, onCommandClick: { _ in }, contentRole: .notes)
        notesEditor = editor
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scroll: NSScrollView
        let textView: NSTextView
        if notesEditor != nil {
            scroll = RecordingNotesTextView.scrollableTextView()
            scroll.setAccessibilityIdentifier("harc.notes.viewport")
            textView = scroll.documentView as? RecordingNotesTextView ?? RecordingNotesTextView()
        } else if contentRole == .notes {
            scroll = NSTextView.scrollableTextView()
            textView = scroll.documentView as? NSTextView ?? NSTextView()
        } else {
            scroll = NSScrollView()
            textView = CmdClickTextView()
        }
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear

        textView.setAccessibilityIdentifier(contentRole == .transcript ? "harc.transcript.editor" : "harc.notes.editor")
        textView.setAccessibilityLabel(contentRole == .transcript ? "Transcript" : "Notes")
        textView.setAccessibilityHelp(contentRole == .transcript
            ? "Click a timed word or speaker turn to seek. Text remains editable."
            : "Personal notes for this recording. Press Command-S to save now.")
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.font = NSFont.systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        if notesEditor == nil { textView.delegate = context.coordinator }
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text
        if let transcriptView = textView as? CmdClickTextView {
            transcriptView.onCommandClick = { [weak coordinator = context.coordinator] offset in
                coordinator?.parent.onCommandClick(offset)
            }
        }

        scroll.documentView = textView
        context.coordinator.textView = textView
        if let notesEditor, let view = textView as? RecordingNotesTextView {
            notesEditor.attach(to: view) { [weak coordinator = context.coordinator] value in
                if let coordinator, coordinator.parent.text != value { coordinator.parent.text = value }
            }
        }

        if timestampForOffset != nil {
            let ruler = TranscriptTimestampRuler(scrollView: scroll, orientation: .verticalRuler)
            ruler.clientView = textView
            ruler.textView = textView
            scroll.verticalRulerView = ruler
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
        }

        if contentRole == .transcript { Self.applySpeakerChannel(to: textView) }
        return scroll
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        if !isEnabled, textView.window?.firstResponder === textView {
            _ = textView.window?.makeFirstResponder(nil)
        }
        if let notesEditor {
            notesEditor.reloadIfNeeded(text)
        } else if textView.string != text {
            let selected = textView.selectedRanges
            textView.string = text
            textView.selectedRanges = selected
            if contentRole == .transcript { Self.applySpeakerChannel(to: textView) }
        }
        if let ruler = scrollView.verticalRulerView as? TranscriptTimestampRuler {
            // Rebind every pass: the closure captures the current document
            // and dirty state, both of which change under the same view.
            ruler.timestampForOffset = timestampForOffset
            ruler.needsDisplay = true
        }
        applyHighlight(on: textView, range: highlightRange, coordinator: context.coordinator)
    }

    // MARK: - Speaker channel

    /// Gives speaker turns a visual channel inside the editable text: the
    /// "Name:" head of each turn is semibold in a color that stays stable for
    /// that speaker across the transcript, and turns get breathing room via
    /// paragraph spacing. Re-applied after every edit — the attributes are
    /// presentation only; the string stays plain.
    static func applySpeakerChannel(to textView: NSTextView, edit: NSRange? = nil) {
        guard let storage = textView.textStorage else { return }
        let ns = storage.string as NSString
        guard ns.length > 0 else { return }

        let baseFont = textView.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let turnStyle = NSMutableParagraphStyle()
        // Generated transcripts already separate turns with a blank line.
        // Adding a second paragraph gap made the text appear fragmented.
        turnStyle.paragraphSpacingBefore = 0
        turnStyle.lineSpacing = 2
        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = 2

        // An ordinary keypress only changes the surrounding lines. Include
        // both neighbors for newline insertion/deletion. Reloads and edits
        // without reliable AppKit range information take the full path.
        let affected: NSRange
        if let edit, edit.location >= 0, edit.location <= ns.length,
           edit.length >= 0, edit.length <= ns.length - edit.location {
            let start = max(edit.location - 1, 0)
            let end = min(NSMaxRange(edit) + 1, ns.length)
            affected = ns.lineRange(for: NSRange(location: start, length: end - start))
        } else {
            affected = NSRange(location: 0, length: ns.length)
        }
        storage.beginEditing()
        // Reset the affected channel before re-applying, colors included.
        // NSTextView's typing attributes inherit from the insertion point,
        // and a later programmatic `textView.string =` restyles the ENTIRE
        // document with them — with the caret parked at a colored head,
        // one reload painted every body in Speaker 1's green. Only the
        // "Name:" heads may carry color; bodies stay label-colored.
        storage.addAttribute(.font, value: baseFont, range: affected)
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: affected)
        storage.addAttribute(.paragraphStyle, value: bodyStyle, range: affected)

        var lineStart = affected.location
        while lineStart < NSMaxRange(affected) {
            var lineEnd = 0
            var contentsEnd = 0
            ns.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                            for: NSRange(location: lineStart, length: 0))
            let lineRange = NSRange(location: lineStart, length: contentsEnd - lineStart)
            let line = ns.substring(with: lineRange)
            if let colon = line.firstIndex(of: ":"),
               line.distance(from: line.startIndex, to: colon) <= 40 {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    let headLength = line[...colon].utf16.count
                    let headRange = NSRange(location: lineStart, length: headLength)
                    storage.addAttribute(
                        .font,
                        value: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold),
                        range: headRange
                    )
                    storage.addAttribute(.foregroundColor,
                                         value: speakerColor(for: name),
                                         range: headRange)
                    storage.addAttribute(.paragraphStyle, value: turnStyle, range: lineRange)
                }
            }
            lineStart = lineEnd
        }
        storage.endEditing()

        // Future programmatic string sets must come in plain, not in
        // whatever the caret last touched.
        textView.typingAttributes = [
            .font: baseFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: bodyStyle,
        ]
    }

    /// Stable per-speaker hue: same name, same color, for the whole
    /// transcript and across recordings. A small fixed ramp rather than
    /// arbitrary hues, so adjacent speakers stay distinguishable.
    static func speakerColor(for name: String) -> NSColor {
        let ramp: [NSColor] = [
            .systemBlue, .systemGreen, .systemOrange,
            .systemPurple, .systemTeal, .systemPink,
        ]
        var hash = 5381
        for byte in name.lowercased().utf8 {
            hash = ((hash << 5) &+ hash) &+ Int(byte)
        }
        return ramp[abs(hash) % ramp.count]
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    private func applyHighlight(
        on textView: NSTextView,
        range: NSRange?,
        coordinator: Coordinator
    ) {
        guard let storage = textView.textStorage else { return }
        let fullRange = NSRange(location: 0, length: (textView.string as NSString).length)

        // Clear previous highlight if it was applied.
        if let previous = coordinator.appliedHighlightRange,
           NSMaxRange(previous) <= fullRange.length {
            storage.removeAttribute(.backgroundColor, range: previous)
        }

        guard let range, range.location >= 0, NSMaxRange(range) <= fullRange.length else {
            coordinator.appliedHighlightRange = nil
            return
        }

        storage.addAttribute(
            .backgroundColor,
            value: NSColor(Color.accentColor.opacity(0.18)),
            range: range
        )
        coordinator.appliedHighlightRange = range

        // The highlight is only useful on screen — find navigation and
        // playback both want the eye taken to it.
        if range != coordinator.lastScrolledRange {
            textView.scrollRangeToVisible(range)
            coordinator.lastScrolledRange = range
        }
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TranscriptDetailEditor
        weak var textView: NSTextView?
        var appliedHighlightRange: NSRange?
        var lastScrolledRange: NSRange?

        init(parent: TranscriptDetailEditor) {
            self.parent = parent
        }

        private var pendingEdit: (range: NSRange, expectedLength: Int)?

        public func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            pendingEdit = nil
            if parent.contentRole == .transcript, let replacementString, let storage = textView.textStorage {
                let length = replacementString.utf16.count
                pendingEdit = (
                    NSRange(location: affectedCharRange.location, length: length),
                    storage.length - affectedCharRange.length + length
                )
            }
            return true
        }

        public func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let newValue = tv.string
            if parent.text != newValue {
                parent.text = newValue
            }
            if parent.contentRole == .transcript {
                let edit = pendingEdit
                pendingEdit = nil
                TranscriptDetailEditor.applySpeakerChannel(
                    to: tv, edit: edit?.expectedLength == tv.textStorage?.length ? edit?.range : nil
                )
            }
        }
    }
}

/// The timestamp gutter (audit P1-6): one quiet stamp per speaker-turn
/// paragraph, derived from the same WordIndex that powers ⌘-click-to-seek,
/// drawn in the transcript margin. Presentation only — nothing enters the
/// text storage.
final class TranscriptTimestampRuler: NSRulerView {
    weak var textView: NSTextView?
    var timestampForOffset: ((Int) -> Int?)?

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = 52
    }

    required init(coder: NSCoder) {
        fatalError("not used")
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // NSRulerView's default draw fills with the system window background,
        // leaving a dark vertical slab against Tide's gradient.
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView,
              let layout = tv.layoutManager,
              let container = tv.textContainer,
              let provider = timestampForOffset else { return }
        let ns = tv.string as NSString
        guard ns.length > 0 else { return }

        let visibleGlyphs = layout.glyphRange(forBoundingRect: tv.visibleRect, in: container)
        let visibleChars = layout.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]

        // Walk paragraph starts from the first visible one; stamp each
        // paragraph whose start resolves to a time.
        var lineStart = ns.lineRange(for: NSRange(location: visibleChars.location, length: 0)).location
        while lineStart < NSMaxRange(visibleChars) {
            let lineRange = ns.lineRange(for: NSRange(location: lineStart, length: 0))
            let next = NSMaxRange(lineRange)
            defer { lineStart = max(next, lineStart + 1) }

            let firstChar = ns.substring(with: NSRange(location: lineStart, length: min(1, lineRange.length)))
            guard !firstChar.isEmpty, firstChar != "\n", let ms = provider(lineStart) else { continue }

            let glyph = layout.glyphIndexForCharacter(at: lineStart)
            var frag = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            frag.origin.y += tv.textContainerInset.height
            let converted = convert(frag, from: tv)

            let label = Self.format(ms: ms) as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(
                at: NSPoint(
                    x: ruleThickness - size.width - 8,
                    y: converted.minY + (frag.height - size.height) / 2
                ),
                withAttributes: attrs
            )
        }
    }

    /// "3:07" under an hour, "1:02:07" past it — the same shape the
    /// waveform player uses.
    static func format(ms: Int) -> String {
        let total = max(0, ms) / 1_000
        let h = total / 3_600
        let m = (total / 60) % 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}

/// Single clicks seek without taking away the editor's caret or selection.
/// Command-click remains available as a seek-only shortcut.
final class CmdClickTextView: NSTextView {
    var onCommandClick: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let local = convert(event.locationInWindow, from: nil)
            let offset = characterIndexForInsertion(at: local)
            onCommandClick?(Int(offset))
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        let offset = playbackCharacterOffset(at: local)
        super.mouseDown(with: event)
        // NSTextView tracks the mouse through release. A drag-selection,
        // multi-click or modified selection must retain normal editing behavior.
        guard event.clickCount == 1,
              event.modifierFlags.intersection([.shift, .option, .control]).isEmpty,
              selectedRange().length == 0, let offset else { return }
        onCommandClick?(offset)
    }

    /// Reject empty space instead of snapping a click below/beside the text
    /// to the nearest insertion position and seeking to an unrelated word.
    func playbackCharacterOffset(at point: NSPoint) -> Int? {
        guard let layout = layoutManager, let container = textContainer,
              !string.isEmpty else { return nil }
        let location = NSPoint(x: point.x - textContainerOrigin.x,
                               y: point.y - textContainerOrigin.y)
        let glyph = layout.glyphIndex(for: location, in: container)
        guard glyph < layout.numberOfGlyphs,
              layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
                                  in: container).contains(location) else { return nil }
        return layout.characterIndexForGlyph(at: glyph)
    }
}
