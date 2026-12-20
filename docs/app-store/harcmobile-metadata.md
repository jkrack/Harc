# HarcMobile App Store metadata

**Prepared:** 2026-12-19
**Primary localization:** English (U.S.)
**Bundle ID:** `com.harc.HarcMobile`

Use the existing iOS record for this bundle ID. The December 19 audit
verified the English (US) copy and review instructions in App Store Connect.
Keep the unpublished wording and account fields outside Git.
Recheck against the final build. Leave release set to **Manual**.
[Submission is on hold](../evidence/harcmobile-current-candidate-readiness.md#first-public-iphone-submission).

## App record values

| App Store Connect field | Prepared value or decision |
| --- | --- |
| Platform | iOS |
| Primary language | English (U.S.) |
| Name | Verify the existing localized name in App Store Connect. |
| Bundle ID | `com.harc.HarcMobile` |
| SKU | Already registered. Verify in App Store Connect. |
| User access | Account Holder decision based on the App Store Connect team |
| Made for Kids | No |
| Content rights | Harc supplies no third-party content catalog; Account Holder must answer Apple's exact current question |
| License agreement | Apple standard EULA unless the Account Holder deliberately supplies a custom agreement |
| Digital Services Act status | Account Holder/legal decision; cannot be inferred from source code |
| Regulated medical device | No; Harc is a meeting recorder, not a medical device |
| Tax category, price, regions | Account Holder decision |

## Approved copy verification

App Store Connect holds the approved English (US) text. Before submission, run
the [private copy check](../operations/app-store-release-readiness.md#archive-upload-and-submission)
with the six fields in a local Markdown deck, preserving plain-text line breaks.
Include both URLs below. The December 19 comparison covered the name (20
characters), subtitle (24), promotional text (155), description (1,122),
keywords (79 UTF-8 bytes) and review notes (1,149 UTF-8 bytes). The SHA-256
covers these six UTF-8 values in that order, each followed by a zero byte.

Approved copy SHA-256: `c9410fd173003b3743987f8d7a2bde253c21d1f82dfb56f659af2e68dcb1fafc`

## Public reference for source checks

These fields describe current functionality for repository preflight. Do not
paste this reference over the approved listing.

**Name**
Harc

**Description**
Record on iPhone and play saved audio with local notes without a Mac. Supported
devices can create an on-device transcript preview. Pairing with a Mac adds
Host processing and a synced Library.

**Keywords**
meeting,recorder,transcription,voice,notes,audio,private,offline,summary,speech

## URLs

- Support URL: <https://github.com/jkrack/Harc/blob/main/docs/support/harcmobile-support.md>
- Privacy Policy URL: <https://github.com/jkrack/Harc/blob/main/docs/privacy/harc-mobile-privacy-policy.md>
- Marketing URL, optional: <https://github.com/jkrack/Harc>

The privacy URL above is also packaged in the app. If it changes, update
`HarcPrivacyPolicyURL` in `project.yml`, this file, the public policy, and App
Store Connect in the same release.

## Recommended classification

- Primary category: **Productivity** (verified in the draft)
- Confirm any secondary category with the Account Holder
- Copyright: **2026 CloudArchitech LLC**

Age rating and content rights were blank at the audit. Pricing and availability
remain unverified. Confirm the seller and category before submission.

## App Review information

**Sign-in required:** No
**Demo account:** Not applicable

**Review notes**
Verify the bundled sample offline without an account or Mac. From Record, use
the Settings gear to open Setup & Sync. Under This iPhone choose Try a sample.
Check Play synthetic sample, the eight-second tone, status, summary, transcript
and metadata. Return to the top of the sample for Privacy & Data.

Test microphone permission separately. On Record use the control above
“Tap to record”, check background capture, then use the control above
“Stop and save”. Verify playback on the phone.

## Account-holder decisions still required

- Verify the existing review contact details and team access
- Confirm content rights, DSA status and seller identity
- Confirm age rating, price, regions and the manual release setting
- Resolve the [App Privacy hold](harcmobile-app-privacy-assessment.md) for the exact build, including persistent relay state
- Exact-build export-compliance answers
- Final version/build selection and copyright confirmation
