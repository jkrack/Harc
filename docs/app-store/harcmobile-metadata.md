# HarcMobile App Store metadata

**Prepared:** 2026-12-19
**Primary localization:** English (U.S.)
**Bundle ID:** `com.harc.HarcMobile`

Use the [existing iPhone record](https://appstoreconnect.apple.com/apps/6805325772/distribution/ios/version/inflight)
for the first submission. The English (US) copy, review notes and privacy URL below were verified
in the unpublished draft on December 19. Recheck them against the final build.

## App record values

| App Store Connect field | Prepared value or decision |
| --- | --- |
| Platform | iOS |
| Primary language | English (U.S.) |
| Name | `Harc: Private Memory` |
| Bundle ID | `com.harc.HarcMobile` |
| SKU | `harc-ios-001` (registered) |
| User access | Account Holder decision based on the App Store Connect team |
| Made for Kids | No |
| Content rights | Harc supplies no third-party content catalog; Account Holder must answer Apple's exact current question |
| License agreement | Apple standard EULA unless the Account Holder deliberately supplies a custom agreement |
| Digital Services Act status | Account Holder/legal decision; cannot be inferred from source code |
| Regulated medical device | No; Harc is a meeting recorder, not a medical device |
| Tax category, price, regions | Account Holder decision |

## Product page copy

**Name**
Harc: Private Memory

**Subtitle**
Meeting recorder & notes

**Promotional text**
Record offline, take notes and play back meetings on your iPhone. Pair with Harc on your Mac for speaker names, summaries and a searchable meeting library.

**Description**

Record a conversation, add notes and listen back on your iPhone, even when
you’re offline. No account or Mac is needed to record. Harc saves your audio
on your iPhone first.

On supported iPhones, Harc can create a transcript on the device after you
save a recording. Availability depends on your device and language. If you
need a speech model, you can download it separately. Local transcription works without
sending your audio to a cloud speech service.

Pair with Harc on an Apple silicon Mac to get meeting summaries, action items,
speaker names and a searchable library. Open a recording to review your notes
alongside the summary, or switch to the transcript.

When your Mac is unavailable, Harc keeps a protected copy on your iPhone and
retries the transfer when it can reconnect. Your iPhone waits for confirmation
that your Mac has saved the recording before treating the transfer as complete.

Harc connects directly over your local network or through the optional Harc
Remote relay. The relay cannot read your recordings or transcripts. You can
also choose to share a recording through the iPhone share sheet.

**Keywords**
meeting,recorder,transcription,voice,notes,audio,private,offline,summary,speech

**What's New (future updates; not entered for the first version)**
The first iPhone release of Harc: protected mobile recording, secure adopted-Host
sync, offline Library access, and explicit private export.

## URLs

- Support URL: <https://github.com/jkrack/Harc/blob/main/docs/support/harcmobile-support.md>
  — monitored contact: <support@cloudarchitech.com>
- Privacy Policy URL: <https://github.com/jkrack/Harc/blob/main/docs/privacy/harc-mobile-privacy-policy.md>
- Marketing URL, optional: <https://github.com/jkrack/Harc>

The privacy URL above is also packaged in the app. If it changes, update
`HarcPrivacyPolicyURL` in `project.yml`, this file, the public policy, and App
Store Connect in the same release.

## Recommended classification

- Primary category: **Productivity** (verified in the draft)
- Optional secondary category suggestion: **Utilities** (unset)
- Copyright: **2026 CloudArchitech LLC**

The Account Holder must confirm the categories, complete Apple's current age
rating questionnaire, choose pricing and availability, and confirm the seller
name before submission.

## App Review information

**Sign-in required:** No
**Demo account:** Not applicable

**Review notes**

No sign-in, Mac or network connection is needed to test recording, playback
or the bundled sample. Pairing with Harc on a Mac enables synced Library
access, summaries and speaker names.

1. On Record, tap the Settings gear at the top right.
2. Under This iPhone, tap Try a sample.
3. Tap Play synthetic sample to hear an eight-second tone. Scroll down to
   inspect the fixed summary, transcript and metadata.
4. Open Privacy & Data near the top of the sample.

The sample contains no user data, requests no permission, makes no network
request and stays separate from the Library.

To test capture, return to Record and tap the control above “Tap to record”.
Grant microphone permission. You can lock the phone or switch apps during
recording. Return to Record and tap the control above “Stop and save”.
Harc uses background audio for user-initiated recording. Camera access is
for scanning a Mac pairing code. Local Network access is for discovering and
connecting to the Mac you approve.

Harc Remote is an optional relay. The connection is encrypted end to end
between iPhone and Mac. The relay cannot decrypt recordings or Library content.

## Account-holder decisions still required

- Verify the existing review contact details and team access
- Confirm content rights, DSA status and seller identity
- Confirm age rating, price, regions and the manual release setting
- Resolve the [App Privacy hold](harcmobile-app-privacy-assessment.md) for the exact build, including retained relay state
- Exact-build export-compliance answers
- Final version/build selection and copyright confirmation

## Approved copy verification

Preflight checks the name, subtitle, promotional text, description, keywords
and review notes in that order. The digest covers each UTF-8 value followed
by a zero byte. Markdown line wraps become spaces. Paragraph breaks and
numbered steps are preserved. Refresh only after verifying approved changes.

Approved copy SHA-256: `c9410fd173003b3743987f8d7a2bde253c21d1f82dfb56f659af2e68dcb1fafc`
