# HarcMobile current-candidate readiness

**Updated:** 2026-12-19
**Candidate configuration:** HarcMobile 0.14.30 (87), iOS 26+, iPhone only
**Decision:** HarcMobile 0.14.30 (87) is available in private TestFlight to **James Only - Experimental**. NO-GO for public App Store submission.
**Candidate source:** [6a78f9a6b22acbb3c981ad1f05c4c5ed7641ffbc](https://github.com/jkrack/Harc/commit/6a78f9a6b22acbb3c981ad1f05c4c5ed7641ffbc). See the [release evidence](2026-12-19-0.14.30-release.md).

The platform settings remain at the existing versions during release tooling
preparation. No successor has been selected. The evidence below applies to its
recorded sources only. A future candidate needs its own hardware qualification
and screenshot review.

## First public iPhone submission

App Store Connect draft updated and verified on December 19, 2026. Recheck the
[app record](https://appstoreconnect.apple.com/apps/6805325772) before submission.

| Item | Observed | Next step |
| --- | --- | --- |
| Version | Harc: Private Memory, iOS 0.14.11, Prepare for Submission, no selected build, zero submissions | Match the draft to the chosen public version and upload a new App Store distribution build. All 11 uploads through 0.14.30 (87) were internal-only. |
| Release timing | Changed from automatic after approval to manual. | Verify manual release before submitting. Approval and publication are separate decisions. |
| Listing | Productivity. English (US) subtitle, promotional text, description and keywords match the [copy deck](../app-store/harcmobile-metadata.md). Support URL is present. | Five [iPhone screenshots](../app-store/harcmobile-screenshot-plan.md) uploaded to the draft. Recheck against the public build. |
| App Review | Contact fields populated. Updated notes now direct reviewers to Record → Settings → Try a sample. | Verify contact details and run the reviewer path on the candidate. |
| Privacy and rights | Added the packaged privacy URL. Public support and policy URLs returned HTTP 200. Content rights and age rating blank. Price and availability unverified. | Complete the questionnaires and verify the [privacy assessment](../app-store/harcmobile-app-privacy-assessment.md) against the final build and relay deployment. |

On December 19, App Store Connect reported all five English (US) screenshots
complete. Order, file sizes, checksums and 1290 × 2796 dimensions were verified.
The screens show Record, active recording, the bundled review sample, local
playback with demo notes and Privacy & Data. They came from the 0.14.30 (87)
Release simulator build at `9f627fc7` on iOS 26.2. The local playback screen
does not establish paired Host behavior. The draft still has no selected build.

Confirm pricing, regions, seller declarations and export compliance separately.
Follow the [release checklist](../operations/app-store-release-readiness.md)
for the physical device, network, accessibility, upgrade and archive checks.
No build was uploaded, selected or submitted during the draft update.
Submission and publication require separate approvals.

## Private TestFlight history

Recordings open in Notes on Mac and iPhone. The summary and action items
appear with the Markdown editor. Transcript remains available separately.
Physical microphone capture, lock and background behavior, Host transfer and
installed upgrades remain open. The [0.14.29 (86) evidence](2026-12-18-0.14.29-release.md)
applies to the previous build.

The prior 0.14.26 (83) candidate integrates the build-82 protected-cache lock correction, iPhone
recording titles, protected Notes autosave and Library actions, current Mac UI,
Library row performance work and local-only Mac hang diagnostics. Prior TestFlight
0.14.24 (82) and Mac Sparkle 0.14.25 (82) retain their original source identities.
Build 83 was verified unused, uploaded through Xcode Organizer, processed by Apple,
and assigned to **James Only - Experimental** (one existing tester). Test notes were
saved and the group shows **Testing**. See the [source and artifact record](2026-12-06-0.14.26-release.md). Distribution remains
within the existing private internal audience; no external beta or public App Store
submission is authorized. Physical capture, lock/unlock, keyboard, upgrade and Host
qualification remain open until measured for this candidate.

This is the active candidate and gap register. Update its configuration when
source version/build changes, then attach evidence scoped to the exact pushed
candidate commit. A matching version line lets repository preflight identify
what is being prepared; it does not transfer old passes or close external gates.

The shared source configuration advanced from 0.14.24 (81) on December 2 for
Mac Sparkle preparation. No 0.14.25 phone artifact is selected, submitted or
qualified by that Mac release. Dated phone evidence below keeps its original
version, source and artifact identity.

Source preparation inputs were refreshed on 2026-10-23 to match the shared
`project.yml` configuration, 0.14.19 (74). This identifies preparation inputs only:
no 0.14.19 phone artifact is selected or qualified. The earlier preparation entry
and all dated evidence below retain their original version/build identities.

Source preparation inputs were reconciled on 2026-10-21 after the shared
`project.yml` version/build bump to 0.14.18 (73). This changes preparation inputs
only: no 0.14.18 phone artifact is selected or qualified. Prior dated observations
retain their original versions, source commits and artifact identities.

The [Omega CAF/ALAC product-path diagnostic](2026-10-18-omega-alac-product-path-diagnostic.md)
now records a passing physical bit-exact encoder regression and one real,
matching phone-to-Host verified receipt with no premature cleanup. Because that
development app included uncommitted diagnostic changes, the result proves the
technical path but does not seal or qualify a release candidate. The named
iPhone SE (2nd generation) / iPhone 17 rule is superseded; Omega is an eligible
physical qualification phone.

The [historical readiness record](2026-08-09-harcmobile-app-store-readiness.md)
retains its 0.14.10 (65), 0.14.3, and sealed 0.14.1 observations. Those observations
remain useful history and must not be relabeled as current-candidate qualification.

## November 17 playhead and haptics integration

The shared 0.14.23 (79) preparation now includes iPhone haptics from `7f3c047`
and the requested Mac speaker playhead through `57c1c5d`. See the
[exact-source validation handoff](2026-11-17-combined-release-playhead.md).
The earlier `7f3c047` development archive and signed Mac DMG are retained as
preparation evidence, not relabeled as the later source. Full hosted CI and
final source-bound artifact checks remain required. Graph/project-refinement
work is not included, and LLM summarization is unchanged. Owner-only TestFlight
scope and all physical/codec/release limitations below are unchanged.

## November 18 graph and playhead source integration

Release integration starts at `8a0f013`, combining graph/consent integration
`f5b9c0f` with playhead source `49f776d`. Unlike the earlier preparation
candidate, this source includes the explicit read-only accepted-connections map
and project-refinement stack. Earlier exclusions below describe their dated
candidate only. The map does not automatically activate or write graph data.

This is source integration, not release qualification. Full exact-head CI,
archive identity/signing, applicable physical qualification and published
artifact/feed checks remain required. No upload or distribution is claimed.
The earlier intermittent largest-text Done-button failure remains recorded;
an unchanged rerun passed without establishing its root cause.

## November 16 combined Apple speech release preparation

The shared preparation identity is now **0.14.23 (79)**. It combines the
post-recording detail and build-78 preparation (PRs #200/#201), mobile Apple
speech plus detail integration (PR #206, `6b2421c`), and final Mac Apple speech
(PR #204, `025a03b`). The standalone mobile implementation in PR #205 is
included by the reviewed integration. The only merge conflict was adjacent
AGENTS.md guidance; both platform invariants are retained unchanged.

This is a new source identity, not a qualification transfer. Run full CI on the
combined head, then bind each signed artifact to that exact source. Native Mac
fixture and prior mobile/simulator passes remain attributed to their original
commits. The interrupted local integrated simulator run is not a passing result.

Build 0.14.22 (78) remains a separate, processed normal-app internal beta made
available to the existing one-tester James Only - Experimental group on
November 16. It does not contain these Apple speech changes. Any new TestFlight
distribution remains limited to that same owner-beta audience, with no external
invites or App Store submission. Verify archive identity, signing, privacy,
processing and group availability independently for build 79.

Physical Apple-model availability, real capture/Stop/playback/transcription,
paired-Host enrichment, cancellation/resource behavior and accessibility remain
open. Existing codec selection is unchanged; exact-source PCM/EOF, authenticated
phone-to-Host receipt/master protection and phone Library round-trip gates are
not waived by the version bump, CI, or owner beta availability. Mac Sparkle
publication requires the exact signed, notarized/stapled artifact and verified
public assets/feed. No new artifact, upload or release is claimed here.

## November 15 recording-detail TestFlight preparation

An isolated preparation branch advances the candidate to **0.14.22 (78)** on top
of PR #200's `35de37e1edf4eb8e8abd1e4ecb1ed04ddab7fdfe`. Build 77 was already
uploaded and made available to the existing James-only internal group; it does
not contain PR #200's recording-detail flow. This build-number change prepares a
new identity, not a distribution-ready claim or a replacement Mac release.

[PR #200 CI](https://github.com/jkrack/Harc/actions/runs/43679416506) passed on
that source. Its physical synthetic app tests are not real-microphone/UI
qualification. Real capture/Stop, paired-Host enrichment, offline reconciliation,
spoken VoiceOver, and the remaining accessibility/error-state checks remain
open. Archive identity, signing, source preflight, distribution processing and
James-only group availability must be verified for build 78 itself. No earlier
archive or test receipt can be relabeled as this candidate.

Do not upload while required qualification is blocked. Do not create credentials,
change security settings, invite other testers, or submit to App Review. Keep the
published Mac Sparkle artifact and the user's recordings unchanged.

## November 14 internal TestFlight preparation

A separate preparation branch identifies HarcMobile 0.14.22 (77), without
modifying the frozen Mac Sparkle release candidate. It restores the device-neutral
App Intent description already accepted by Apple for the November 8 internal
TestFlight build 0.14.20 (76), with a source regression for the prior ITMS-90626
rejection. Current main still contained the rejected wording before this change.

This version/build is a preparation identity, not an archive, upload, processing,
distribution, or release-qualification claim. The preceding physical diagnostic
was built from main 3e7cef7 as 0.14.21 (76); its results do not automatically
qualify this new source or a distribution-signed artifact. Retain fresh exact
source/artifact evidence before a new upload. Any beta distribution remains
James-only experimental internal testing, with production round-trip and public
release gates kept open. No external testing or App Store submission is approved
by this preparation entry.

## November 13 preparation identity

The shared configuration is now 0.14.21 (76) for Mac release preparation. No
phone artifact is selected or qualified, and no earlier evidence is transferred
to this source or to the prospective Mac artifact.

## November 2 current checkpoint

Main's verified implementation/release baseline is
`dbb48aa5f7dc004b1587bd5bec77aa2c6e9205b1`, following #175's Tide integration.
GitHub metadata confirms [Mac v0.14.20](https://github.com/jkrack/Harc/releases/tag/v0.14.20)
is published. The [release owner's evidence](2026-11-02-tide-sparkle-release.md)
identifies packaged source `a5a60ff42c92020eb0d46abd93ff5d7f4c19bd3a` and
records signing/notarization, public asset/feed verification, visible
Stop/save/playback and owner-confirmed physical shortcut Start/Stop. Those
artifact and capture checks are attributed to that record, not independently
repeated by this documentation review. The [current launch checkpoint](../plans/2026-10-14-iphone-companion-launch.md)
separates current publication from historical failures and retry evidence.

The shared 0.14.20 (75) version does not identify a sealed phone archive. None
of the phone gates below is upgraded by Mac publication or simulator fixtures.
Paired transfer, physical Live Activity, spoken VoiceOver, exact-source codec
PCM/EOF, canonical hash/protected-master verification and the ordinary phone
Library round trip remain unqualified here. The October 20 file-binding/cursor
findings and possible same-minute 0–1 second capture-start failures remain
unresolved. App Store submission remains NO-GO. The November 1 source checkpoint
below retains its dated scope and no longer describes current Mac publication.

## Historical source checkpoint — November 1

The implementation baseline verified on main is `ccc6bad4388dfe20e608abac25213fe6a29f2eae`, tree
`6e7fab2b7d94316982143e2cb09af790a65e479b`. Corrected #170 and UI PRs
#159/#161/#162/#163/#165/#166 merged October 31; #172 then added the Library
mixed-delta rollback/reopen/retry regression. The stack is no longer an unmerged
alternative. #171 is closed unmerged as integration evidence, and held #155 and
its artifacts remain unchanged. See the [current launch checkpoint](../plans/2026-10-14-iphone-companion-launch.md)
for exact-source CI, ownership and preserved historical limits.

[#172 CI](https://github.com/jkrack/Harc/actions/runs/41234273680) passed the
package, mobile, macOS and relay checks. Hosted tested merge
`1dca5258987c994e328a72746186b33932aa2e8b` has the same tree as that baseline;
[post-merge smoke/relay](https://github.com/jkrack/Harc/actions/runs/41237916396)
also passed. These are source/fixture results, not a sealed archive or physical
phone/Host Library result. #170 needed one unchanged-head mobile retry after a
retained navigation assertion failure; its cause remains unresolved.

Current main includes the merged UI changes in the shared 0.14.20 (75)
configuration. Do not select an older maintenance or diagnostic artifact by
version/build alone or inherit its evidence for this source. No final release
source/archive is selected, and none of the live gate statuses below is upgraded.
The October 31 integrated local visual run was interrupted at the disk floor;
full fresh dark/full-app and spoken VoiceOver acceptance remain incomplete.
Separate active Tide fidelity work is outside this source checkpoint. Physical
codec, verified transfer/master protection, Library playback/transcript, owner
privacy fields and submission approval remain open. Publication remains blocked
by applicable Mac capture/Stop/recovery and final signed-artifact gates as well.

## Historical preparation refresh — October 30

This records the preparation branch before its October 31 merge and is
superseded by the source checkpoint above; its original evidence scope is retained.

The separate [Mac maintenance refresh](2026-10-30-mac-maintenance-refresh.md)
prepares shared version 0.14.20 (75) from main
`ec04ea8329afc02a40555581a3b52c52422c767a`, including #164, #167, #168 and #169.
This is an alternative preparation branch; held draft #155 at `3c5c07b` and its
artifacts remain unchanged. No phone archive or release source is sealed.
The parent-reported audits on unchanged main passed 57 receipt fail-closed tests
and 15 Library/cache fixtures. The physical stale-cache cause remains unresolved;
full-resync RPC was reviewed statically, not exercised. Neither audit closes
physical codec, transfer, Library or App Store gates. Old passes retain their
original source identities; fresh candidate validation is tracked in its draft PR.

## Source-scoped observations

### Omega physical codec and recovery diagnostic, 2026-11-14

The [current-source physical diagnostic](2026-11-14-omega-physical-codec-and-recovery.md)
passed all 31 selected codec, capture-pipeline, finalization, local-Library,
playback-owner, and upload-preparation cases on Omega (`iPhone16,2`, iOS 26.6
build `23G71`). Source was clean main `3e7cef72a512b7a9ded6ec8e66190bf66306c2ad`;
the signed 0.14.21 (76) diagnostic's full app file inventory matched before and
after execution. The sealed xcresult gate reports zero failures/skips and requires
all 31 selectors. Repository/public-URL preflight and 61 focused tooling tests
also passed.

The three encoder cases exercise real iOS CAF/ALAC PCM/EOF and restart reuse.
The remaining cases use disposable/injected fixtures. The production phone app
was not replaced, no production Host was contacted, and no ordinary microphone
recording or protected-master/receipt/Host-to-phone round trip was qualified.
The exact shipping phone artifact, physical acceptance, archive, privacy/owner
fields, and submission gates remain open. No prior observations are relabeled,
and this diagnostic does not modify the pending Mac 0.14.22 release candidate.

### Omega processing and Library reconciliation, 2026-10-20

The [read-only reconciliation](2026-10-20-omega-processing-and-library-diagnosis.md)
confirms separate current blockers for the previously receipted 91,200-frame
capture: the Host rejects its changed file identity, while the production phone
Library cache remains at a cursor predating the recording. A selected-source
integration regression confirms that failed processing does not hide a recording
from Library metadata. No repair, cache reset or app replacement was performed.
The original processing exception and current phone refresh failure stage remain
unidentified; these observations do not qualify a current-main app pair or close
physical/protection/reliability gates. The outstanding endurance and quantitative
owner clarification remains unresolved.

### External-SSD and Omega diagnostic, 2026-10-18

[PR #136](https://github.com/jkrack/Harc/pull/136) merged external-volume
DerivedData support for the physical UI qualification wrapper as
`3afdccf7d69278288fd9f574c61b133fdf4a600d`. Its tree exactly matches the
physically tested head. Exact-head CI passed all hosted lanes. On supplementary
Omega hardware, all 94 HarcMobile app tests passed in bounded class groups;
the physical UI runner consistently failed before a Harc assertion while Xcode
27 attempted to enable automation mode on iOS 26.6. The phone's 13-capture
backlog remained protected with zero verified receipts and zero cleanup intents;
transfer stayed fail-closed at `codecNotQualified`.

The full [diagnostic record](2026-10-18-pr136-omega-physical-diagnostics.md)
binds source, hardware, results and retained SSD evidence. It is not named-device
codec, physical UI, durable transfer, archive or submission qualification.

At the October 18 checkpoint, source still declared 0.14.16 (71). The installed Mac app also reported
0.14.16 (71), but embeds older source `4ae88f71abbd62b855b8268682c0698b29af51a1`.
That checkpoint required a new version/build identity before the next distribution;
the current candidate is now 0.14.17 (72). Those older observations do not qualify it.

### Release preparation, 2026-10-17

At that point, configuration was 0.14.15 (70), distinct from the retained private 0.14.14
(69) artifacts. The local release branch starts at merged main `c715538` and
includes the reviewed mobile navigation changes from #125, which had merged
into the stacked branch rather than main. Prior dated observations below retain
their original source and version scope. This update identifies the new
development candidate; it does not close physical, archive, or App Store gates.
Fresh build, signing and release receipts are retained on the Mac mini SSD
under `HarcBuilds/release-0-14-15-evidence-20261017`.

### Combined baseline and development update, 2026-10-15

- Merged main is `0ef6054cfcc099eda1e70c053eee687f71456ff5` from
  [PR #114](https://github.com/jkrack/Harc/pull/114). Its tree
  `a58f78b4fd53d1d8680bf26b7080149e35c3bdd0` equals reviewed head
  `0c97d9ab15521b3790c1ea16ecb70be6e914bee5`. The PR CI merge commit
  `ca0a5c343cf9ed32172876beafdc2db273ac628d` has that same tree.
- [Merged-main CI 38656169200](https://github.com/jkrack/Harc/actions/runs/38656169200)
  completed successfully: package/protocol validation, macOS app and embedded
  helpers, then the sequential mobile configuration job. The
  [PR mobile job](https://github.com/jkrack/Harc/actions/runs/38620539335/job/116077257021)
  retained explicit results for all 28 selected tests: 15 configuration,
  four local Library, eight playback-session ownership, and one Library UI
  test; zero failures and zero skips. The destination was an arm64 **iPhone 17
  Simulator, iOS 26.5 (23F77)**. Both previously failing local Library transfer
  fixtures passed after validator-backed synthetic adoption; all eight
  ownership tests executed and passed. These are simulator software results.
- Local build-only validation at reviewed head passed generic iOS
  `build-for-testing` and the macOS app build including both embedded helpers.
  A temporary source copy and compiler-environment overrides enforced two
  workers and aligned nested helper toolchains. The scoped bootstrap and
  transport-trust regression executed 42 tests in four suites successfully.
  This is development-build evidence, not final archive/distribution evidence.
- The signed development artifact is HarcMobile **0.14.13 (68)**,
  `com.harc.HarcMobile`, embedded source
  `0c97d9ab15521b3790c1ea16ecb70be6e914bee5`, Apple Development team
  `63TNU5M7P4`. ZIP SHA-256:
  `b3f660e4c42b35203fb420902f204a1f9faf67197c13396723effa5ad0bd9c6f`.
  The existing development profile expires 2027-08-05 and permits debugger
  attachment; it is not an App Store distribution profile. The extracted
  artifact passed strict signature verification before installation.
- With James's explicit approval, that artifact updated **Omega, iPhone 15 Pro
  Max (`iPhone16,2`), iOS 26.6 (23G71)** from 0.14.10 (65) to 0.14.13 (68).
  Metadata-only listings before/after retained all 33 capture-directory files,
  including 15 WAV masters and 15 capture sidecars, with unchanged sizes,
  modification times, ownership and permissions. No missing/new capture files
  appeared. Harc was not launched, and audio contents were not read or played.
  First-launch migration, UI visibility, playback, export, recording, and the
  rest of installed-upgrade acceptance remain unrun.
- Local supporting receipts are under `/tmp/harc-final-macos-validation/`,
  `/tmp/harc-final-development/`, `/tmp/harc-ci-38620539335-mobile/`, and
  `/tmp/harc-omega-update/`. These temporary paths are supporting engineering
  records, not durable release qualification bundles. Retain/redact and seal
  the required evidence before declaring a release candidate.

### Preparation audit, 2026-10-15

- The signed development artifact above contains five `PrivacyInfo.xcprivacy`
  files: the app, GRDB, SwiftProtobuf, NIOSSL and NIOPosix bundles. All five
  declare no tracking and empty collected-data lists. The app manifest equals
  source and declares exactly FileTimestamp/C617.1 and UserDefaults/CA92.1;
  NIOPosix separately declares FileTimestamp/0A2A.1. The packaged privacy-policy
  URL, relay origin and `ITSAppUsesNonExemptEncryption = false` match source.
  This is a packaged-declaration audit at `0c97d9a`, not a complete runtime API
  audit, deployed-retention read-back or an Account Holder privacy/export answer.
- The earlier artifact-check exception hardcoded Sparkle 2.9.6, while
  `project.yml` declares `from: 2.9.4`. That requirement permits stable versions
  below 3.0.0. Xcode's 2.10.0 resolution at
  `eef1a539a373c1f1a320624b1130fc5de7b2e100` matches the upstream 2.10.0 tag;
  the committed SwiftPM lockfile still intentionally excludes Sparkle.
  The preflight correction derives the allowed range from the checked-in
  declaration and admits exactly one official-source, versioned Sparkle pin
  whose revision matches the exact official version tag, plus generated
  `originHash` churn. Annotated tags use their peeled commit. A noninteractive
  lookup to the fixed official source is bounded to 15 seconds; absent or
  ambiguous tags, malformed responses, mismatched revisions and resolver
  failure all reject the exception. Other pins, revisions, URLs, schema and
  lockfile fields must remain unchanged. Unknown requirement forms fail closed.
  No dependency requirement or committed pin changes in this correction.
- Focused regressions exercise accepted current/historical resolutions and
  rejection of other dependency drift, invalid/duplicate Sparkle pins,
  out-of-range versions, unknown project requirements and malformed metadata,
  plus controlled official tag mappings, well-formed SHA mismatches, annotated
  tags, absent/ambiguous tags and resolver failure.
  They run with the current-candidate identification regressions in CI.
- Source/public-URL preflight passed after a bounded recheck: privacy and support
  URLs both returned HTTP 200 and the published support contact matched source.
  An initial support request returned HTTP 503 and failed the gate; that failure
  was retained rather than waived. Retain the full final preflight exit status
  and output with this correction's commit. No archive, distribution export or
  screenshot bundle
  was supplied to this audit, so those artifact checks remain open.

### Earlier source-scoped history

- Privacy correction [PR #108](https://github.com/jkrack/Harc/pull/108), commit
  `35b272dabeb8f9a23005a3d83eefcfb5a15f263b`: all 15
  `HarcMobileConfigurationTests` passed on an iPhone 17 Pro / iOS 26.5 Simulator
  using Xcode 27 and two workers. The packaged manifest contains exactly
  FileTimestamp/C617.1 and app-local UserDefaults/CA92.1. Shell syntax, plist
  lint, and the positive plus four malformed-manifest preflight fixtures passed.
  Local evidence: `/tmp/harc-pr108-configuration.xcresult` and
  `/tmp/harc-pr108-configuration.log`. This is simulator software evidence for
  that source, not a physical run or distribution-artifact qualification.
- The source preflight at that commit reported one open item: its candidate
  comparison still pointed to the historical 0.14.10 record. The active record
  corrects candidate identification while leaving the historical file unchanged.
- Validation [PR #106](https://github.com/jkrack/Harc/pull/106) is a separate
  source branch. Its package/protocol/app/helper results apply to its recorded
  commit and CI run, not automatically to a future combined release candidate.
- An earlier inventory from another Mac listed only simulators. The later Mac
  mini inventory and approved Omega update above are separate observations;
  neither inventory establishes physical qualification.

Before sealing a combined candidate, merge/review its prerequisite changes and
rerun applicable checks on that exact clean, pushed source. Preserve manifests,
logs, result bundles, hardware/OS identity, and artifact digests together.

## Current-candidate gates

| Gate | Current status | Required closure |
| --- | --- | --- |
| Candidate version/build identification | Verified | Match source 0.14.30 (87); the release evidence identifies the tested merge. Artifact qualification: Mac signing, notarization, iPhone archive, upload and private group availability verified for that merge only. Physical qualification remains open. |
| Repository input preflight | Passed | The release source and signed iPhone archive passed preflight. |
| Packaged iPhone configuration/privacy assertions | CI and archive checks passed | Physical capture, installed upgrades and App Store privacy declarations remain open. |
| Package, Mac app, embedded helpers | Passed | [Main CI](https://github.com/jkrack/Harc/actions/runs/50541361077) passed. Signatures, notarization, Gatekeeper and public Sparkle downloads were verified. |
| Physical codec and product-path qualification | UNRUN for this candidate | Run the focused physical bit-exact codec tests, then complete one real phone → Host transfer with a verified durable receipt, matching canonical hash, and no cleanup before receipt. Simulator or earlier-build evidence does not substitute. |
| C/T/P/H capture and transfer matrix | UNRUN for this candidate | Perform the specified repetitions, durable-prefix/receipt/recovery checks, and actual phone-to-Mac-to-Library round trip. |
| Physical UI/accessibility/protection/upgrade | UNRUN for this candidate; earlier Omega results remain historical | Execute first launch, migrations, UI/playback/export, VoiceOver/largest text, lock/reboot, interruption, storage and upgrade acceptance on an eligible physical phone. Earlier physical app passes and UI runner startup failures do not qualify build 87. |
| Physical two-network/direct-route/revocation | UNRUN for this candidate | Verify authenticated direct/relay lifecycle and visible revocation on actual devices/networks. |
| Deployed privacy and prior-record expiry | Partial read-back on December 19 | Verify relay route retention and deletion separately from streaming Tail Workers, account Logpush and historical log expiry. See the [App Privacy hold](../app-store/harcmobile-app-privacy-assessment.md). |
| Exact-build App Privacy and export answers | OPEN, Account Holder | Complete the existing privacy assessment and App Store Connect declarations for the exact candidate; a required-reason manifest pass is insufficient. |
| Signed archive and distribution export | Passed for private TestFlight | Xcode uploaded the verified archive with the same version and build. Apple confirmed INTERNAL_ONLY. |
| Exact-build screenshots/reviewer path | Five draft screenshots processed, public build checks open | Recheck the five screenshots and offline reviewer path on the final public candidate. |
| Agreements, commerce, review/account metadata | OPEN, Account Holder | Complete owner-only choices and agreements; do not infer them from repository metadata. |
| Upload, processing, App Store review/manual release | Private TestFlight available | Apple build `c7519f65-a7a6-4ebc-b3a6-13b8897834b1` is VALID and IN_BETA_TESTING. Group access was verified. External beta and App Store submission remain outside this release. |

The [release runbook](../operations/app-store-release-readiness.md),
[physical qualification runbook](../operations/mobile-physical-qualification.md),
and [App Privacy assessment](../app-store/harcmobile-app-privacy-assessment.md)
remain authoritative for execution details. Existing historical evidence stays
bound to its original version, source, hardware, and artifact.

## Configuration-test CI coverage

The October 19 diagnostic executed 71 logical mobile tests: 57 XCTest app cases,
12 Swift Testing cases and two UI cases. That is a historical count. Current CI
uses the inventory and result gates in `scripts/test-mobile-configuration.sh`;
[run 49437166614](https://github.com/jkrack/Harc/actions/runs/49437166614) passed
for the 0.14.29 (86) release source. Use an explicit available iPhone destination,
two build workers, one test simulator, exact-source `HARC_BUILD_SHA`, a timeout,
and retained `.xcresult`/logs.
Run the lane independently alongside package and Mac validation: each job has
its own runner and consumes no artifacts from the others. It can cover packaging/manifest regressions but cannot qualify
physical microphone, codec, network, privacy-owner, archive, or submission gates.

The checked-in workflow selects an available iPhone runtime deterministically,
bounds execution and retains result bundles. Superseded PR runs are cancelled;
main-branch runs finish normally. Locally, `bash scripts/test-mobile-local.sh`
uses persistent SSD build/package caches and fresh result bundles. Keep the
local simulator UDID out of CI configuration. Simulator success does not close
physical or submission gates.
