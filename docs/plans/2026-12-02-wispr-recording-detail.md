# Recording detail in the Library

## Mac

- Keep the title, capture-integrity warning and playback controls visible above two tabs. Open ordinary recordings on Notes. Transcript search results, speaker jumps and Command-F open Transcript.
- Show the editable notes beside Harc’s summary and action items, or stack them in a narrow window. Hide summary gives the editor the full workspace. Each new recording starts with the summary visible.
- The toolbar edits the existing Markdown directly. Bold (Command-B), italic (Command-I) and link (Command-K) act on a single line. Heading, bullet and checklist can span multiple lines. Headings use `###` to fit beneath the exported `## Notes` heading.
- Each action’s plus button appends an independent checklist item with the owner, due text and completion state. An exact match in the draft disables the plus until that item is removed or renamed. Checking a personal task leaves the generated action alone. Regenerating or clearing a summary preserves personal notes.
- Retain both native editors across tab changes. Only the visible editor accepts input, keyboard shortcuts or accessibility focus. Keep selection and undo when resizing and when hiding the summary.
- Save with Command-S, after a pause, or on leaving the tab or recording. Bind each draft to its recording ID. Keep a dirty draft when the Library delivers an older observation.
- The session notes card and remote Host Library remain separate.

## iPhone

- Open saved recordings on Notes. A timestamped search result opens Transcript and seeks to the match. Both tabs retain the same playback controls and capture warnings.
- Stack the native Markdown editor, Harc summary and actions. The control next to the picker hides the summary and actions. Both platforms share the six formatting commands and action copy rules.
- Save on iPhone through the existing protected draft store. Copy actions only from the current paired Mac and leave unresolved conflicting drafts alone. Verify section switching, playback and a formatted note after relaunch with `HarcMobileRecordingDetailUITests`.

## Acceptance

Use the SwiftPM `RecordingNotes`, `RecordingDetailSectionTests`, `NotesStoreTests` and `SummaryCardStateTests` filters for isolated formatting, layout, undo, persistence and summary checks. The workspace test attaches a synthetic recording to an offscreen window without sending desktop input.

The UI regressions use disposable Library roots. Local diagnostic attempts used a separate bundle identity; further input-synthesizing execution belongs in hosted CI or a reserved desktop. These data-isolation measures do not isolate keyboard focus. The cases verify draft retention across sections, persisted notes after relaunch, distinct notes after switching recordings before the autosave delay, and an unchanged transcript. They retain light and dark screenshots. CI requires both new cases and the Undo-through-sections regression in its sealed execution gate.

A DEBUG-only switch, honored only with `HARC_UI_TESTING=1`, defers the notes debounce to 30 seconds in these two tests. Each test observes the Editing state before leaving, so selection/section flushing is exercised deliberately. Normal builds retain the 1.5-second debounce.

Existing transcript editing, large-transcript selection, and playback regressions remain relevant. Record actual results alongside the implementation; source checks and screenshots do not establish live capture, long-session, or release qualification.

## Candidate follow-ups

First-use guidance, snippets, iPhone dictation, calendar integration, and sharing remain separate candidate areas from the original inventory. Their ordering and scope are provisional. This slice adds no cloud processing, telemetry, or synchronization destination.
