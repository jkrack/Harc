# Harc Conductor Release Train

Conductor coordinates the release, while checked-in scripts enforce the exact
source and artifact boundaries. Actions are stage launchers, not the release
record and not permission to publish externally.

## Workspace and merge gate

Start a dedicated Release Train workspace after deciding to prepare a combined
Mac and iPhone release. In its chat:

1. Inventory Harc workspaces, active chats, dirty changes, linked pull requests,
   and unpushed branches. A workspace status such as Done is not merge evidence.
2. Classify each item as included, incomplete, superseded, or explicitly
   excluded. Preserve unmerged and unverified work.
3. Record the approved pull-request numbers and exact head SHAs in the chat.
4. Recheck every approved head and required check immediately before merging.
5. Merge only the approved set. Wait for the push CI run on the resulting exact
   `origin/main` SHA to finish successfully.
6. Prepare the shared marketing version and unique Apple build number in a pull
   request. Merge it and again wait for exact-source main CI.

Create a fresh workspace from `origin/main` for the artifact stages if the
coordinator workspace contains any source edit. The controller refuses a dirty
tree, a stale remote, a non-main source, or a pending/failed latest CI rerun.

## Conductor Actions

Repository settings on this Mac expose these local, nonconcurrent Actions:

| Action | Command | External effect |
| --- | --- | --- |
| Release Status | `./scripts/conductor-release.py status` | Read-only inventory |
| Release Preflight | `./scripts/conductor-release.py preflight` | Local checks and manifest |
| Post-merge Smoke | `./scripts/conductor-release.py smoke` | Local build/test output |
| Build Mac Candidate | `./scripts/conductor-release.py build-mac` | Signed, unnotarized local DMG |
| Archive iOS Candidate | `./scripts/conductor-release.py archive-ios` | Signed local Xcode archive |

The two candidate Actions never upload, publish, notarize, modify the appcast,
or assign a TestFlight group. Build output and the resumable manifest live under
`/Volumes/MacMiniSDD/HarcBuilds/conductor-releases/` and are bound to the exact
version, build, and source SHA. Swift and Xcode builds are capped at two workers.

Two workers is the current conservative release ceiling, not a proven optimum.
A future controlled review should compare one, two, and three workers while
measuring elapsed time, peak memory, thermal pressure, internal and external
free-space floors, and foreground Harc UI and recording responsiveness. Do not
raise the ceiling based on compile speed alone.

Hosted CI also limits this repository to one macOS 26 ARM job at a time. Package,
Mac app/UI and mobile configuration validation remain independent builds, but
request their scarce runner in that order. This trades best-case parallel latency
for fewer GitHub capacity cancellations and more reliable unattended completion.
A job cancelled before acquiring a runner does not create a misleading
missing-artifact diagnostic failure.

GitHub can still fail to supply even one hosted Mac during fleet pressure. The
`Retry CI capacity` workflow retries only when GitHub explicitly reports that a
`macos-26` job was never acquired: the job must have no runner, no executed steps,
and the hosted-runner capacity annotation. It reruns failed jobs for the same
source SHA, stops after four total attempts (the initial run plus at most three
capacity-only retries), and never retries a test failure or a job cancelled after
execution began. Its privileged listener always checks out reviewed default-branch
code rather than pull-request code.

## Publish gate

Do not publish either platform until both candidates exist and their local gates
pass. In the Release Train chat, explicitly request the publication stage.

1. Revalidate the manifest, exact source, version/build, archive identity, and
   local artifact hashes.
2. Upload the iOS archive for internal TestFlight only. Keep the existing private
   audience unless the owner explicitly expands it. Verify Apple processing and
   group availability separately.
3. Submit the Mac DMG to notarization, staple the accepted ticket, and run
   `scripts/verify-release.sh` against the exact source SHA.
4. Sparkle-sign that exact stapled DMG, create the ZIP, and upload both assets to
   a draft GitHub release.
5. Compare GitHub-reported digests and sizes, independently download both public
   assets, and verify the ZIP contains the exact DMG.
6. Publish the GitHub release, then commit and activate appcast/evidence metadata.
   Verify the live raw appcast and refs. The metadata commit is distinct from the
   source commit embedded in both applications.

If either prepared candidate fails before publication, publish neither. Do not
archive or delete contributing workspaces until the release evidence identifies
their merged or excluded disposition.
