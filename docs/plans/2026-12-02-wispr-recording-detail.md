# Recording detail: Transcript, Summary, and My Notes

The Wispr screenshot inventory identified recording detail as the next candidate after Quick Thoughts and discoverable writing tools. Those first two areas shipped in Mac build 81.

The existing Mac Library already has an editable transcript, summaries, action items, and recording notes. This slice makes those surfaces directly reachable from the recording header. The iPhone detail view already has Summary, Transcript, and Notes sections and is unchanged by this work.

## Behavior

- Keep the title, capture-integrity warning, and playback controls visible across all three sections.
- Open recordings on Transcript, preserving the existing wide and compact transcript layouts and insight previews.
- Give Summary the available detail height, including action items and talk time. Reuse the existing queued, failed, missing-model, and missing-transcript states.
- Give My Notes a full-height editor, a saved indicator, and Command-S. A wide transcript insight preview opens the same notes destination.
- Keep one recording-bound notes editor alive across section changes so an older Library observation cannot replace an unsaved draft on reentry. Hide its accessibility elements and remove keyboard focus while another section is active.
- Retain the native transcript editor across section changes to preserve Undo and scroll position. Disable editing, selection, keyboard focus, and accessibility exposure while it is hidden.
- Flush notes when leaving their section or recording. Changing recordings resets to Transcript and creates an editor bound to the new recording ID.
- Command-F opens Transcript and its find bar from any section. Transcript save and speaker-jump shortcuts apply while Transcript is selected.

## Acceptance

The UI regressions use disposable Library roots. Local diagnostic attempts used a separate bundle identity; further input-synthesizing execution belongs in hosted CI or a reserved desktop. These data-isolation measures do not isolate keyboard focus. The cases verify draft retention across sections, persisted notes after relaunch, distinct notes after switching recordings before the autosave delay, and an unchanged transcript. They retain light and dark screenshots. CI requires both new cases and the Undo-through-sections regression in its sealed execution gate.

A DEBUG-only switch, honored only with `HARC_UI_TESTING=1`, defers the notes debounce to 30 seconds in these two tests. Each test observes the Editing state before leaving, so selection/section flushing is exercised deliberately. Normal builds retain the 1.5-second debounce.

Existing transcript editing, large-transcript selection, and playback regressions remain relevant. Record actual results alongside the implementation; source checks and screenshots do not establish live capture, long-session, or release qualification.

## Candidate follow-ups

First-use guidance, snippets, iPhone dictation, calendar integration, and sharing remain separate candidate areas from the original inventory. Their ordering and scope are provisional. This slice adds no cloud processing, telemetry, or synchronization destination.
