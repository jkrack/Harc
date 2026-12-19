import SwiftUI
import UIKit

/// Keep the visible Markdown, native input selection and saved draft in the
/// same coordinate space. The toolbar also works with a hardware keyboard.
struct HarcMobileNotesEditor: UIViewRepresentable {
  @Binding var text: String
  @Binding var focused: Bool
  @Binding var overLimit: Bool
  @Binding var composing: Bool
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  init(text: Binding<String>, focused: Binding<Bool>, overLimit: Binding<Bool>, composing: Binding<Bool>) {
    _text = text
    _focused = focused
    _overLimit = overLimit
    _composing = composing
  }

  func makeCoordinator() -> Coordinator { Coordinator(editor: self) }

  func makeUIView(context: Context) -> UIStackView {
    let coordinator = context.coordinator
    let view = coordinator.input
    view.backgroundColor = .clear
    view.font = .preferredFont(forTextStyle: .body)
    view.adjustsFontForContentSizeCategory = true
    view.accessibilityLabel = "Notes"
    view.accessibilityIdentifier = "harc.mobile.detail.notes"
    view.delegate = coordinator
    let keyboard = UIToolbar()
    keyboard.items = [
      UIBarButtonItem(systemItem: .flexibleSpace),
      UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak view] _ in
        view?.resignFirstResponder()
      })
    ]
    keyboard.sizeToFit()
    view.inputAccessoryView = keyboard

    let toolbar = UIStackView()
    toolbar.distribution = .fillEqually
    toolbar.heightAnchor.constraint(equalToConstant: 44).isActive = true
    for format in RecordingNoteFormat.allCases {
      let button = UIButton(type: .system, primaryAction: UIAction { [weak coordinator] _ in
        coordinator?.apply(format)
      })
      button.setImage(UIImage(systemName: format.symbol), for: .normal)
      button.accessibilityLabel = format.title
      button.accessibilityIdentifier = "harc.mobile.detail.notes.\(format)"
      button.layer.cornerRadius = 8
      toolbar.addArrangedSubview(button)
      coordinator.buttons[format] = button
    }
    let divider = UIView()
    divider.backgroundColor = .separator
    divider.heightAnchor.constraint(equalToConstant: 1 / max(1, view.traitCollection.displayScale)).isActive = true
    let stack = UIStackView(arrangedSubviews: [toolbar, divider, view])
    stack.axis = .vertical
    return stack
  }

  func updateUIView(_ stack: UIStackView, context: Context) {
    let coordinator = context.coordinator
    let view = coordinator.input
    let resize = dynamicTypeSize != coordinator.editor.dynamicTypeSize
    coordinator.editor = self
    guard view.markedTextRange == nil else { return }
    if view.text != text {
      view.text = text
      coordinator.refresh()
    } else if resize {
      coordinator.refresh()
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIStackView, context: Context) -> CGSize? {
    guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
    let lineHeight = UIFont.preferredFont(forTextStyle: .body).lineHeight
    return CGSize(width: width, height: 45 + max(220, min(360, lineHeight * 8)))
  }

  final class Coordinator: NSObject, UITextViewDelegate {
    let input = UITextView()
    var editor: HarcMobileNotesEditor
    var buttons: [RecordingNoteFormat: UIButton] = [:]
    private var pendingChange: NSRange?

    init(editor: HarcMobileNotesEditor) { self.editor = editor }

    func apply(_ format: RecordingNoteFormat) {
      guard input.markedTextRange == nil else { return }
      input.becomeFirstResponder()
      guard let edit = RecordingNotesMarkdown.edit(format, in: input.text, selection: input.selectedRange),
            allows(edit.range, replacement: edit.replacement),
            let start = input.position(from: input.beginningOfDocument, offset: edit.range.location),
            let end = input.position(from: start, offset: edit.range.length),
            let range = input.textRange(from: start, to: end) else { return }
      // UITextInput performs one undoable replacement, including placeholder insertion.
      if edit.range.length > 0 || !edit.replacement.isEmpty {
        input.replace(range, withText: edit.replacement)
        if editor.text != input.text { textViewDidChange(input) }
      }
      input.selectedRange = edit.selection
      input.scrollRangeToVisible(edit.selection)
      updateButtons()
    }

    func textViewDidBeginEditing(_ textView: UITextView) { editor.focused = true }
    func textViewDidEndEditing(_ textView: UITextView) {
      editor.focused = false
      editor.composing = false
    }

    private func allows(_ range: NSRange, replacement: String) -> Bool {
      let updated = (input.text as NSString).replacingCharacters(in: range, with: replacement)
      let tooLong = updated.utf8.count > HarcMobileRecordingEditFiles.maximumNoteBytes
      if editor.overLimit != tooLong { editor.overLimit = tooLong }
      return !tooLong
    }

    func textView(
      _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
    ) -> Bool {
      guard allows(range, replacement: text) else { return false }
      pendingChange = NSRange(location: range.location, length: text.utf16.count)
      return true
    }

    func textViewDidChange(_ textView: UITextView) {
      editor.text = textView.text
      if editor.composing != (textView.markedTextRange != nil) {
        editor.composing = textView.markedTextRange != nil
      }
      refresh(edit: pendingChange)
      pendingChange = nil
    }

    func textViewDidChangeSelection(_ textView: UITextView) { updateButtons() }

    func refresh(edit: NSRange? = nil) {
      guard input.markedTextRange == nil else { return }
      let plain = RecordingNotesMarkdown.style(input.textStorage, edit: edit)
      if input.selectedRange.length == 0 { input.typingAttributes = plain }
      updateButtons()
    }

    private func updateButtons() {
      let selection = input.selectedRange
      let active = RecordingNotesMarkdown.active(in: input.text, selection: selection)
      for (format, button) in buttons {
        button.isEnabled = input.markedTextRange == nil
          && RecordingNotesMarkdown.supports(format, in: input.text, selection: selection)
        button.isSelected = active.contains(format)
        button.backgroundColor = button.isSelected ? button.tintColor.withAlphaComponent(0.13) : .clear
      }
    }
  }
}
