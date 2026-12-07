# Local UI hang diagnostics

Harc automatically watches main-run-loop responsiveness on macOS. After a heartbeat
has gone unanswered for two seconds, a separate utility queue launches Apple's
`/usr/bin/sample` against **only the running Harc process**, for three seconds at
a 10 ms interval. It never requests administrator access or weakens signing.
Capture, report writing, retention and child-process supervision stay off the UI
thread and Swift's cooperative executor. Recording, recovery and Host work never
await diagnostics.

The setting is on by default. Find **Save local hang reports** and **Open Hang
Reports** in **Settings → About → Troubleshooting**, or search Settings for
“hang”, “freeze” or “beachball”. Disabling stops detection and cancels an active
sampler; existing reports remain available.

Reports live only in `~/Library/Logs/Harc/Hangs/`:

- `hang-<UUID>.sample.txt`: sampled call stacks and binary information.
- `hang-<UUID>.json`: version/build/source revision, OS, resident and physical
  memory, power/thermal state, detection time, sampler status and recovery timing.
  Coarse capture state, elapsed recording seconds, dictation activity, app activity
  and runtime role come from the **last responsive heartbeat**, with its age.
  They are context, not a claim about state changes during the stall.

No audio, transcript, recording titles, credentials or Library rows are added to
the report. Apple's stack reports can contain local file paths and system details;
review them before choosing to share them. Nothing is uploaded, exported or synced
to the adopted Host automatically. The report directory is owner-only (`0700`),
and production report files are owner-readable/writable (`0600`).

Capture is limited to once per stall, at least 60 seconds apart, and six times
per rolling hour. Keep at most ten incidents and 20 MiB of recognized report
files, with each stack file capped at 2 MiB. A sampler is terminated after eight
seconds, on cancellation, or on exceeding its output limit. This bounds its
normal operation; an OS process stuck in uninterruptible kernel work cannot be
guaranteed to exit immediately. Diagnostics never wait for it on the main thread.

Sleep/wake invalidate pending probes. A clock excluding sleep and a watchdog
scheduling-gap check prevent time asleep or a starved watchdog from being
reported as a UI stall. Old heartbeat acknowledgements cannot clear a new probe.
Rate limits survive suspend/resume and disabling/re-enabling in the same run.
Heartbeats run in common run-loop modes, including menu tracking and modal UI.
App-hosted/UI test launches disable the normal-user monitor entirely.

If macOS policy denies sampling, the JSON records an unavailable exit status;
launch failures, timeouts and cancellations are also explicit. The app does not
ask for elevated access. If Harc is terminated during capture, an initial JSON
may retain `pending` and lack recovery timing. Diagnostics are best effort:
storage failure must not affect capture or prevent app startup. A stack sample
is evidence to analyze, not an automatic root-cause verdict.
Keep the matching release dSYM when investigating stacks from a stripped build.

For investigation, preserve both files for an incident and note what you were
doing. A controlled stall verifies detection and sampling; it does not reproduce
or establish a fix for the reported work-Mac beachball.

Focused regression: `swift test --filter HarcHangMonitorTests`. App composition
also requires an Xcode Harc build. Use disposable explicit report roots for runtime
diagnostics; never stall the installed app during a real recording.
