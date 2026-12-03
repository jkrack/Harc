# First-capture validation

Source: `codex/first-capture-guide-20261202`, based on release main `65cba78`.
The original `/Users/jlane/Documents/GitHub/Harc` checkout is left untouched.

## Implemented checks

- Mac UI: opening/dismissing guidance must not record; opening dictation practice
  must leave Speak available without starting the mic. Capture a guide screenshot.
- Existing Mac synthetic recording regression now starts through the guide,
  then stops through the sidebar and checks persisted text/JSON after relaunch.
- iPhone policy: suppress the empty offer during capture, for saved/recovered
  recordings, and for listing errors or rejected capture metadata.
- iPhone UI: open/dismiss/reopen while unpaired, at normal and largest text sizes,
  without starting recording. Capture guide screenshots.
- Require the new UI checks in the existing hosted CI execution gates.

## Current evidence

| Check | Result |
| --- | --- |
| Final Mac `Harc` scheme, `build-for-testing` | Passed, 55 seconds; includes start-only callback, final welcome copy and scroll-aware guide test |
| iPhone `HarcMobile` scheme, arm64 generic Simulator `build-for-testing` | Passed, 75 seconds; app, widget extension, app tests and UI tests compile |
| Xcode execution-gate Python regressions | 23 passed |
| CI partition Python regressions | 10 passed |
| Mobile runner shell syntax; `git diff --check` | Passed |

The new Swift/iPhone policy test and interaction tests compiled but were not
executed locally. No local input-synthesizing UI suite has been run for this
change. Hosted execution and screenshot review remain required before treating
the interaction flow as qualified. No installed-app or physical-device claim
follows from these compile-only builds.

Logs and bounded-stage results are retained under
`/Volumes/MacMiniSDD/HarcBuilds/first-capture-guide-20261202/`:
`mac-build-review-candidate.log`, `ios-build-arm64-final.log`, and matching
`*-result.json`. Builds used two workers, existing SSD caches, no app launch,
and a monitored 5 GiB internal-disk floor. Internal free space remained above
7 GiB at the final check.

Preserved setup attempts include the initial sandbox compiler-cache failure,
an intentionally stopped generic iPhone compile to avoid an Intel build, and
Xcode's rejection of a separate `-arch` argument for a generic destination.
The successful phone invocation uses `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`.
These attempts are not recorded as product test failures or passing evidence.
