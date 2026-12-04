# First capture on Mac and iPhone

Status: implementation candidate. Builds and hosted interaction checks are
tracked in `docs/evidence/2026-12-02-first-capture-validation.md`.

## Problem and outcome

Setup currently explains Harc's features without a direct first-use handoff.
Some Mac setup copy also incorrectly makes speech readiness a prerequisite
for audio capture. Help a new user make a small capture, find the saved result,
and understand whether audio, transcription and Mac delivery are ready.

This slice covers both apps using their existing capture and storage paths.
It does not add an iOS keyboard, phone dictation modes, cloud processing, model
requirements, or a new recording engine. It is separate from the recording
detail navigation work in PR #245.

## Mac

- Finishing Welcome opens the Library's First Capture Guide. Skip and window
  close never start capture. The guide can also open from an empty detail pane.
- Record a meeting explains Start → Stop → Library playback → Copy for Prompt.
  Start Recording is an explicit action using the existing recording lifecycle.
  Use a start-only callback and recheck capture ownership when its dispatched
  task executes, so a concurrent hotkey start cannot be toggled off by a queued
  start. Speech readiness does not gate it.
- Quick Thought opens the existing typed/spoken notes surface.
- Try Dictation opens an empty Quick Thought and instructions for Speak → Stop
  and Add → review → Copy. The shared raw dictation endpoint supplies text to
  that note. Opening the trial does not start the mic, capture other-app context,
  request Accessibility or paste into another app. Existing notes are retained;
  a nonempty existing note is never selected as the practice destination.
  Hotkey dictation keeps its saved delivery preferences; the practice path
  always delivers into the note.
- Check Setup opens the existing Activity renderer, after dismissing the guide.
  It remains the single source for capture requirements and recovery status.
- Setup copy distinguishes microphone/folder requirements from speech readiness,
  optional AI models, and optional automatic paste. No model wait blocks audio.

## iPhone

- An idle phone with no local recordings or recovery concerns offers a compact
  first-recording card below the existing recording control. There is no modal
  prerequisite, pairing gate, permission request or automatic capture.
- Its optional guide explains explicit Record, microphone permission, Stop,
  automatic saved-detail presentation, playback and finding the result again.
- The guide separates audio saved on the iPhone from local text readiness,
  optional Mac processing and verified Mac delivery. Existing detail presentation
  remains authoritative, including partial recordings and storage warnings.
- Reading the guide never claims that pairing or speech assets are ready.
  Copy for Prompt retains the existing explicit clipboard confirmation.
- The guide can always reopen through Setup & Sync → This iPhone → Recording
  guide, including after a first recording. It must scroll at large text sizes.
- Existing local audio, listing errors, rejected metadata, recovered artifacts
  and active capture suppress the empty first-use offer. Recovery is not relabeled
  as a brand-new empty Library. The persistent guide remains available in Setup.

## Validation and success

P0: both app/test targets compile; guide navigation never implicitly records;
the Mac explicit start reaches the existing synthetic save/reopen regression;
Mac dictation practice opens without starting capture; iPhone guide opens,
dismisses and reopens while unpaired at normal and largest text sizes; existing
playback, recovery, local transcription and capture-readiness regressions pass.

Use existing durable artifacts as completion evidence. Add no telemetry or new
user-content collection. Human first-use testing should confirm that a new user
can record, stop, find playback and distinguish missing text from missing audio.
Synthetic UI checks do not qualify real microphone capture, voice accuracy,
physical-device storage behavior, long recordings or cross-device delivery.

Run input-synthesizing UI tests on hosted CI or a reserved isolated desktop.
Local work on the shared Mac is limited to bounded builds and nongui checks.
