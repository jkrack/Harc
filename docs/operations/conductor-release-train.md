# Harc Conductor Release Train

Conductor coordinates the release, while checked-in scripts enforce the exact
source and artifact boundaries. Actions are stage launchers, not the release
record. Only the explicitly named **Publish Private TestFlight** Action has an
external distribution effect; starting that Action is the publication request.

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
6. Prepare only the approved platform identities in a pull request. Recheck
   Apple build history before assigning an unused phone build. After an
   approved merge, wait for exact-source main CI again.

Create a fresh workspace from `origin/main` for the artifact stages if the
coordinator workspace contains any source edit. The controller refuses a dirty
tree, a stale remote, a non-main source, or a pending/failed latest CI rerun.

## Platform identities

Read the two pairs from the checkout before preparing artifacts.

```bash
python3 -B scripts/harc_release_identity.py macos
python3 -B scripts/harc_release_identity.py ios --check-targets
```

- Mac packaging and Sparkle use project-level `MARKETING_VERSION` and
  `CURRENT_PROJECT_VERSION` in `project.yml`. Keep HarcCore's fallback aligned
  with the Mac version.
- HarcMobile, HarcMobileWidgets and HarcMobileSpikes use
  `HARC_MOBILE_MARKETING_VERSION` and `HARC_MOBILE_BUILD`. Update the
  [candidate header and identity row](../evidence/harcmobile-current-candidate-readiness.md)
  together for a new pair. Mark new artifacts, device checks and screenshots
  unqualified until verified for that candidate. Retain prior evidence under
  its original identity.
- Select `HARC_MOBILE_DISTRIBUTION` with the mobile pair. Use `preparation`
  while undecided or `store` for a Store candidate. Both stop the private
  publish command before Apple access. Only an explicitly authorized private
  build uses `private-testflight-<mobile-version>-<mobile-build>`. A stale
  private selection fails validation. There is no Store upload action.

## Conductor Actions

Repository settings on this Mac expose these local, nonconcurrent Actions:

| Action | Command | External effect |
| --- | --- | --- |
| Release Status | `./scripts/conductor-release.py status` | Read-only inventory |
| Configure App Store API Key | `./scripts/configure-app-store-connect-key.sh` | Stores the selected private key in the local login Keychain and writes non-secret IDs locally |
| App Store API Check | `./scripts/conductor-release.py app-store-api-check` | Read-only Apple API authentication and private-group check |
| Release Preflight | `./scripts/conductor-release.py preflight` | Local checks, Apple API check, and manifest |
| Post-merge Smoke | `./scripts/conductor-release.py smoke` | Local build/test output |
| Build Mac Candidate | `./scripts/conductor-release.py build-mac` | Signed, unnotarized local DMG |
| Archive iOS Candidate | `./scripts/conductor-release.py archive-ios` | Signed local Xcode archive |
| Publish Private TestFlight | `./scripts/conductor-release.py publish-testflight` | Uploads the verified archive, waits for processing, and assigns the private internal group |

The two candidate Actions never upload, publish, notarize, modify the appcast,
or assign a TestFlight group. The private action rejects an existing Apple build without a
matching upload receipt. With a matching receipt it skips upload, requires Apple's
processed build to be `VALID` and `INTERNAL_ONLY`, assigns only
`James Only - Experimental`, reads the relationship back, and records Apple's
opaque build and group IDs in the release manifest. A successful upload is
recorded before processing polling; a resumed Action waits for Apple instead of
risking a duplicate upload. It does not use a browser session or Xcode's saved
Apple Account.

Build output and the resumable manifest live under
`/Volumes/MacMiniSDD/HarcBuilds/conductor-releases/` and are bound to the exact
Mac and iOS pairs, mobile distribution selection and source SHA. The schema 2
manifest keeps connectivity checks separate from archive and distribution
receipts. Use the original checkout and manifest for historical releases.
The Mac DMG is `Harc-<mac-version>.dmg` and the phone archive is
`HarcMobile-<mobile-version>-<mobile-build>.xcarchive`. Swift and Xcode builds
are capped at two workers.

## One-time App Store Connect API setup

The Actions use a dedicated App Store Connect **team API key**. Apple requires an
App Manager-capable credential to add a build to an internal group. Team keys
apply across all apps in the account, so create a dedicated Harc release key,
protect it like a password, and revoke it immediately if it is exposed. Never
commit the `.p8` file or copy it into a workspace.

1. In App Store Connect, open **Users and Access > Integrations > App Store
   Connect API**. If API access has never been enabled, the Account Holder must
   request it first.
2. Generate a team key named for the Harc release train with the **App Manager**
   role. Record the Issuer ID and Key ID, then download the `.p8` private key;
   Apple permits that download only once.
3. In Conductor, run **Configure App Store API Key** from **Add Action**. Enter
   the Issuer ID and Key ID, then choose the downloaded `.p8` file. The Action
   stores the key in the macOS login Keychain under service
   `com.harc.release.app-store-connect` and account `<KEY_ID>`.
4. The Action creates
   `~/Library/Application Support/HarcRelease/app-store-connect.json` with only
   non-secret locator metadata:

```json
{
  "issuerID": "YOUR-ISSUER-ID",
  "keyID": "YOUR-KEY-ID"
}
```

The release client retrieves the key from Keychain only when needed. It writes
an owner-only temporary `.p8` solely for OpenSSL or Xcode, then removes that
temporary file immediately. The setup Action does not delete the downloaded
source file; after **App Store API Check** passes, move that download to secure
offline storage or delete it yourself.

The bundle ID, Apple team, and private group are intentionally fixed in the
checked-in client. Environment overrides exist for a disposable diagnostic, but
the client still refuses a different bundle, team, or TestFlight group. Run
**App Store API Check** after setup. It must resolve exactly one Harc app and the
existing internal group before release preflight can pass.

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

## Combined Mac and private TestFlight publish gate

Do not publish either platform until both candidates exist and their local gates
pass. In the Release Train chat, explicitly request the publication stage.

1. Revalidate the manifest, exact source, version/build, archive identity, and
   local artifact hashes.
2. Run **Publish Private TestFlight**. It uploads with API-key authentication,
   restricts the build to internal TestFlight, waits for Apple processing, and
   verifies availability in `James Only - Experimental` through the API.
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
