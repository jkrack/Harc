# CLAUDE.md

Guidance for Claude Code (and other AI or human engineers) working in this
repository. **`AGENTS.md` is the canonical, detailed rulebook.** It covers hard
constraints, per-surface reliability invariants, validation commands, and the
release ritual. This file is the orientation layer. When the two disagree,
`AGENTS.md` wins, so fix this file.

## What Harc is

Harc is private, local-first meeting memory for Apple Silicon. Current version:
**0.14.26 (build 83)**. The source of truth is `MARKETING_VERSION` /
`CURRENT_PROJECT_VERSION` in `project.yml`, mirrored by
`HarcVersion.fallbackVersion` in `Sources/HarcCore/Version.swift` and the top
entry of `appcast.xml`.

The products:

| Product | What it is | Where |
| --- | --- | --- |
| **Harc for Mac** (`Harc` scheme) | A desktop app that stays in the Dock and Cmd-Tab, plus a menu-bar status item and compact panel (`LSUIElement: false`). It records mic + system audio, transcribes, diarizes, summarizes locally, keeps a searchable Library, and offers push-to-talk dictation. It can run standalone, as the **Host** (the canonical library for adopted devices), or as a **secondary-Mac Client**. | `HarcApp/` + `Sources/` |
| `harc-stt` | A speech daemon, bundled in `Contents/MacOS`. The app talks to it over a Unix socket at `~/.harc/stt.sock` using newline-delimited JSON. It shuts itself down after 30 idle minutes. | `Sources/HarcSTT` |
| `harc-mcp` | A local stdio MCP server for agents, bundled in `Contents/MacOS`. In Host mode its writes go over authenticated IPC (`~/Library/Application Support/Harc/IPC/host.sock`). | `Sources/HarcMCP` |
| `harcctl` | A diagnostic pairing/upload client (`swift run harcctl`). It is not shipped in the app. | `Sources/HarcCLI`, `docs/operations/host-pairing-cli.md` |
| **HarcMobile** (`HarcMobile` scheme) | An iPhone-only client of a Mac Host. It does protected durable capture, pairs by QR, transfers losslessly from an outbox, and shows a scoped Host Library cache. Distributed through TestFlight; App Store release is tracked separately. | `HarcMobileApp/` |
| **HarcMobileWidgets** | The Live Activity / Dynamic Island for an in-progress phone recording. It is embedded in HarcMobile. `HarcMobileActivityShared/` holds its attributes and stop intent. | `HarcMobileWidgets/` |
| **HarcMobileSpikes** | An iOS codec-qualification spike app (its own scheme). It is not a product. | `HarcMobileSpikes/` |
| **CloudflareRelay** | "Harc Remote": an opt-in blind relay (a TypeScript Cloudflare Worker at `relay.adaptcontext.com`). It forwards opaque inner-TLS records and never sees plaintext. | `CloudflareRelay/` |

**Speech engine:** the Mac daemon defaults to Apple's on-device
**SpeechTranscriber** (`apple-speech-transcriber`, en-US). FluidAudio still
provides diarization and VAD. The legacy Parakeet engines (`v2`, `unified`)
are explicit local diagnostic options, not fallbacks
(`HarcVersion.sttModelID`, `docs/plans/2026-11-16-apple-speech-migration.md`).
Summaries and dictation modes run local MLX models (`HarcSummarize`,
`HarcModels`).

## Hard constraints (summary — full text in `AGENTS.md`)

Flag these to the user before violating any of them.

- **Private inference only.** No cloud STT, no third-party audio processing, no
  telemetry. The authenticated adopted Host is the only automatic sync or
  processing destination. The relay is opt-in and blind.
- **Apple Silicon, macOS 26 / iOS 26.** arm64 only. The deployment targets
  live in `project.yml` and `Package.swift` (`.macOS(.v26), .iOS(.v26)`).
- **Desktop app with resident recording controls.** Closing windows must not
  quit Harc or stop capture or Host work.
- **Long-form reliability over live latency.** Durable WAV on disk during
  capture, ~60 s chunks with 2 s overlap stitching, and recoverable stop and
  failure states. Never lose the meeting.
- **English-first.**

## Repository layout

```
project.yml              XcodeGen spec → Harc.xcodeproj (generated, git-ignored)
Package.swift            SwiftPM package "HarcCore": all library modules + harc-stt/harc-mcp/harcctl
HarcApp/                 macOS app shell (AppDelegate, panels, window controllers, entitlements) — Xcode-only
HarcMobileApp/           iPhone app (README.md there describes its invariants)
HarcMobileWidgets/       Live Activity extension; HarcMobileActivityShared/ shared attributes + intent
HarcMobileSpikes/        codec spike app
Sources/                 SwiftPM modules:
  HarcCore                 IPC types, version, runtime log, vocabulary
  HarcSTT / HarcClient     speech daemon / daemon launcher, chunker, transcript assembly
  HarcAudio, HarcAudioMobile, HarcAudioObjC   capture + WAV/CAF writing
  HarcStore                GRDB library, migrations, OKF projection, recovery
  HarcUI                   SwiftUI/AppKit views + DesignSystem/; HarcPresenceUI shared capture blob
  HarcSummarize, HarcModels, HarcVoiceprint, HarcExport, HarcMeetingDetect
  HarcDomain, HarcIdentity, HarcTransfer, HarcProtocol(+Wire), HarcHost, HarcHostTransport,
  HarcClientStore, HarcClientTransport, HarcRemoteTransport   Host/Client sync, pairing, relay transport
  HarcIPCSystem            C helpers for authenticated local Unix-socket IPC (peer audit tokens)
  HarcMCP, HarcCLI         harc-mcp, harcctl
  SQLiteVec1               vendored SQLite "vec1" vector ANN extension (hybrid search)
Protos/                  the protobuf schemas behind HarcProtocolWire
Tests/                   SwiftPM test targets (one per module + HarcQualityTests, HarcTestSupport)
HarcAppTests/ HarcAppUITests/                         macOS app-hosted + UI tests (Harc scheme)
HarcMobileAppTests/ HarcMobileUITests/ HarcMobileSpikesTests/   iOS tests
CloudflareRelay/         relay Worker (npm project)
scripts/                 build, embed, release, qualification and CI helpers (+ scripts/tests Python tests)
Tools/                   preview accessibility QA probe
docs/                    architecture/, specs/, plans/, operations/ (runbooks), evidence/ (release + qualification records), privacy/, app-store/
Harc_Design/             design hand-off archives
appcast.xml              Sparkle feed, served from main via raw.githubusercontent.com
```

`HarcAudioMac` and `HarcInference` are documentation-only boundaries. Do not
add them as modules.

## Build and test

Requirements: Xcode 27 (Swift 6.2+ toolchain; the package declares
`swift-tools-version: 6.2`, and the app targets use `SWIFT_VERSION 6.0`),
XcodeGen (`brew install xcodegen`), Node 22 for the relay. Run everything from
the repo root unless noted.

```sh
xcodegen generate                       # regenerate Harc.xcodeproj after project.yml / package / version changes

swift test --filter VersionTests        # focused package suite (the default feedback loop)
swift test                              # full package suite

# macOS app (also compiles the embedded harc-stt + harc-mcp via scripts/build-daemon.sh / build-mcp.sh)
xcodebuild -project Harc.xcodeproj -scheme Harc \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath <ssd>/derived/<name> build-for-testing
xcodebuild -project Harc.xcodeproj -scheme Harc \
  -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO test   # app-hosted + UI tests

# iPhone app + widget, Simulator, no signing
xcodebuild -project Harc.xcodeproj -scheme HarcMobile \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath <ssd>/derived/<name>-ios build-for-testing CODE_SIGNING_ALLOWED=NO
bash scripts/test-mobile-local.sh       # iOS Simulator regressions; caches under /Volumes/MacMiniSDD/HarcBuilds/local-ios

# relay (run from CloudflareRelay/)
cd CloudflareRelay && npm ci && node --test scripts/check-production-privacy.regression.mjs && npm run check

./scripts/build-local.sh                # ad-hoc-signed local .app — NOT shippable
```

Things that bite:

- **`swift test` never compiles `HarcApp/`.** Always finish with an
  `xcodebuild` before calling the tree green.
- **Disk.** The internal disk is small. Pass `-derivedDataPath
  /Volumes/MacMiniSDD/HarcBuilds/derived/<name>`, and keep the git-ignored
  `.build`, `.build-daemon` and `build` on the SSD. Symlinks work: the embed
  scripts resolve them with `pwd -P`. Stop if free space drops below 5 GiB.
- **Cold builds are slow.** On the Mac mini (2026-12-07) a cold `swift test
  --filter …` took ~21 min, and a cold macOS `build-for-testing` took ~26 min.
  The MLX/gRPC dependency graph dominates.
- **`Package.resolved` gains a Sparkle pin after any `xcodebuild`.** Do not
  commit it: run `git checkout Package.resolved`.
- **Never run input-synthesizing UI tests (`HarcAppUITests`) on the owner's
  active desktop.** Use CI or a reserved, isolated session. Use
  `HARC_MAC_DIAGNOSTIC_SUFFIX=.TideDiagnostic` + `HARC_UI_TESTING=1` for an
  isolated Mac identity.
- **Load-induced flaky suites** (SummarizationQueue, PostStopTrayState,
  DictationKeepWarm, LibraryMaintenanceStore, DictationController,
  ChunkedTranscriber): re-run them alone before calling a failure a regression.
- CI (`.github/workflows/ci.yml`) runs relay, smoke, package, macOS and iOS
  lanes on PRs and main. The surface-specific gates (pairing lifecycle,
  protocol schemas, publication faults, xcresult gates) are listed in
  `AGENTS.md` → "Common Validation".

## Release flow (Mac, Sparkle)

The full ordered ritual is in `AGENTS.md` → "Release Ritual". It can only run on
the Mac that holds the Developer ID cert, the `harc-notary` notarytool profile
and the Sparkle EdDSA key, all in the login keychain. In short:

1. Bump `MARKETING_VERSION` + `CURRENT_PROJECT_VERSION` in `project.yml` and
   `fallbackVersion` in `Sources/HarcCore/Version.swift`, then run `swift
   test --filter VersionTests` and `xcodegen generate`.
2. `./scripts/build-release.sh` (needs a clean tree; embeds `HarcBuildSHA`),
   then notarize, staple and `./scripts/verify-release.sh <ver> <build> <dmg>`.
3. Copy the stapled DMG to `Harc-local.dmg`, zip it to `Harc-local-dmg.zip`,
   and run `./scripts/make-appcast.sh <ver> <build> build/release-dist/Harc-local.dmg`.
   Insert the `<item>` at the top of `appcast.xml`.
4. Commit, tag `vX.Y.Z`, push, and run `gh release create vX.Y.Z --latest`
   with both assets. Do these back to back: pushing main publishes the feed.
5. Record the evidence in `docs/evidence/YYYY-MM-DD-<ver>-release.md`. The
   0.14.26 record is the current template.

The iPhone build ships separately through Xcode Organizer to TestFlight
(`docs/operations/testflight-release-readiness.md`).

## Conventions

- **Design tokens are mandatory** (`Sources/HarcUI/DesignSystem/`): type
  roles `.harcTitle/.harcBody/.harcLabel/.harcCaption/.harcMono`; status colors
  only through `Color.harc(_:)` with `HarcStatusIntent`; spacing through
  `HarcSpacing` (4/8/12/16/24/32). Deliberate exceptions carry a
  `// token-exempt:` comment.
- **The menu-bar panel never scrolls.** Conditional detail goes behind the
  status row into `ActivityView`, the only renderer of readiness and
  recovery.
- **Settings** is a `NavigationSplitView` over `SettingsPane`: General,
  Devices & Sync, Recording, Transcription, Dictation, Modes, AI Models,
  Agents, About. Every new setting needs a `SettingsSearchIndex` entry
  (`SettingsSearchIndexTests` enforces this). New environment dependencies go
  in `harcSettingsEnvironment(...)`. A missing `@EnvironmentObject` is a
  runtime SIGTRAP that no test catches.
- **The DB is authoritative; files are projections.** Recordings land in
  `<destination>/YYYY/YYYY-MM-DD/HH-mm-ss.{wav,md,json}`, `~/Documents/Harc`
  by default. The `.md` (OKF v0.1) is regenerated by `RecordingStore` after
  every mutation, so write through `RecordingStore` mutators, never the files.
  Agent notes are append-only. `harc-mcp` posts
  `com.harc.storeDidChangeExternally` after writes.
- **Tests:** pick the focused suite named in `AGENTS.md` for the surface you
  touch, then broaden. Never weaken an assertion or fixture to pass.
- **Docs:** when you change structure, tooling, validation commands or
  constraints, update `AGENTS.md`, and this file if the orientation changed.
  Release and qualification evidence goes in `docs/evidence/`.
- **Backlog:** GitHub issues on `jkrack/Harc`.
