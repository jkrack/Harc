# HarcMobile TestFlight Release Readiness

> Optional beta-distribution guidance. HarcMobile's active release handoff is
> [App Store Release Readiness](app-store-release-readiness.md); TestFlight is
> not a release gate.

This runbook is the handoff for the first external HarcMobile TestFlight build.
It does not turn missing physical evidence or App Store Connect metadata into a
passing gate.

For the current private internal release train, use the App Store Connect API
workflow in [Harc Conductor Release Train](conductor-release-train.md). Browser
sign-in is not part of upload, processing verification, or private-group
assignment. The API credential is local machine configuration and must never be
committed with release evidence.

## Build and hardware prerequisites

- Use one clean, pushed source commit and record its version/build, archived app
  executable SHA-256, signature CDHash, and provisioning profile UUID.
- Keep `TARGETED_DEVICE_FAMILY = 1`; iPad remains outside this release.
- Complete physical codec and product-path qualification and freeze the selected
  lossless codec.
- Complete C1, C3-C7, T1-T7, T2b-T2e, P1, and H1; C2 is optional endurance
  evidence. C1, T1, and T2 require three
  consecutive passes on the recorded physical qualification iPhone.
- Verify microphone consent, the Recording indicator, timer and Stop
  control, lock/background continuation, and accurate post-stop state on the
  recorded qualification phone with VoiceOver and the largest supported Dynamic
  Type sizes.
- Run the client-store upgrade fixtures and an installed-build upgrade without
  losing a protected master, outbox entry, receipt, adoption, or library cursor.

## Reviewer-accessible path

Follow the [App Store reviewer steps](app-store-release-readiness.md#reviewer-accessible-path)
from **Record → Settings → Try a sample**. The sample works without an
account, Mac or network connection.

The sample contains no user data, does not request a permission, makes no
network request, and never enters the Library cache or transfer outbox. It is a
read-only review surface, not evidence that Host pairing or physical transfer
passed.

## App Privacy and privacy-policy metadata

Do not carry the prior **No, we do not collect data from this app** answer into
a relay-capable build without re-review. The recording destination remains the
user's authenticated adopted Host, and the relay cannot decrypt content, but
Cloudflare can observe connection metadata. The Account Holder must verify the
exact production logging and retention behavior and answer App Privacy for the
exact uploaded build. There are no account, advertising, app-use analytics,
crash-reporting, or third-party content-processing SDKs in the current source.
The December 19 deployment checks were incomplete. Disabled logging alone
cannot justify a no-collection answer. The relay persists routing and
rate-limit data beyond individual requests. Follow the [App Privacy hold
and required checks](../app-store/harcmobile-app-privacy-assessment.md).

Before submission:

- verify that the public policy URL in App Store Connect matches the app;
- enter a monitored support/feedback email;
- re-audit the final dependency graph and `PrivacyInfo.xcprivacy`;
- confirm the App Privacy answer still matches the exact uploaded build;
- record whether Harc Remote is configured for the uploaded build and document
  Cloudflare observability, IP-address, and metadata retention;
- have the Account Holder publish the resulting App Privacy answer; and
- re-evaluate the answer if any developer-accessible service or third-party SDK
  is added.

The [iPhone source manifest](../../HarcMobileApp/PrivacyInfo.xcprivacy) declares
three owner-reviewed types for Harc Remote. Device ID, Other Usage Data and
Other Data Types are each linked to the user for App Functionality only.
Tracking is off. The [App Privacy assessment](../app-store/harcmobile-app-privacy-assessment.md)
still requires verification of Cloudflare’s practices, review of the exact
archive and its SDKs, Account Holder attestation and publication of the final
answers in App Store Connect.

Private TestFlight and preparation runs check the same [manifest reference and required
reasons](app-store-release-readiness.md#app-privacy-and-public-policy) as Store
candidates. Passing those checks leaves the Store submission hold in place.

## Export compliance

The generated iOS Info.plist currently declares
`ITSAppUsesNonExemptEncryption = false`. The build uses platform and standard
open-source cryptography for pinned TLS, pairing, and signed application
objects. The Account Holder must verify the App Store Connect export-compliance
answers against the exact archive and applicable export rules; this runbook is
not legal advice and must not be used to bypass an Apple documentation request.

## TestFlight test information

### Beta app description

HarcMobile is a local-first microphone recorder and client for a user-owned Harc
Host. Recordings remain available on the iPhone while the Host or network is
offline. When paired, Harc transfers independently verifiable lossless audio,
stores a signed durable receipt, and presents the permitted Host Library. The
optional Harc Remote path uses a content-blind relay while preserving the inner
pinned-TLS connection to the adopted Host.

### What to test

- Start and stop a local recording, including a lock/background transition.
- Confirm the Recording indicator, timer and Stop control on Record and the
  active recording controls when switching tabs.
- With no Host, play the protected local master and inspect its retained status.
- Follow the offline [reviewer path](#reviewer-accessible-path).
- If using a locally approved Host, scan its QR code, compare all four security
  words, wait for Host approval, and verify transfer/receipt/library status.
- Confirm failures remain explicit and recordings remain local and recoverable.

### Beta App Review notes

Verify the [review workflow](../app-store/harcmobile-metadata.md#app-review-information)
against the beta build. Internal-only uploads cannot be submitted for external
testing or the App Store. A separate eligible upload and approval are required.

### Values still requiring account-owner input

- Confirm the existing privacy policy URL
- Monitored feedback email: **required**
- Review contact name, phone, and email: **required**
- Exact uploaded version/build, archived executable SHA-256, signature CDHash,
  and profile UUID: **required**
- Named physical-device evidence bundle: **required**
