# HarcMobile App Privacy assessment

**Source assessment · December 23, 2026 · iPhone · base `6f95febf`**

**Decision owner** · App Store Connect Account Holder

## Submission hold remains in effect

**Do not attest “Data Not Collected” or submit this candidate.** The project
owner selected the three classifications below for the source manifest only.
Cloudflare’s handling of the data still requires verification. The final archive
and its SDKs still require review. This selection does not authorize entering
or publishing App Store Connect answers, submitting a build or shipping.
Harc Remote stays enabled with app-configured per-connection logging off.

### Selected source classifications and proposed App Store Connect answers

[App Privacy → Data Collection](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/)
→ **Yes, we collect data from this app**. For each row select **App Functionality**
only, **Linked to the User — Yes**, **Used for Tracking — No** (provisional).
No analytics, marketing, advertising, personalization or other purpose proposed.

| Category → data type | Evidence for the choice | When to revisit |
| --- | --- | --- |
| Identifiers → **Device ID** | The [Mac binds a random route to a paired device][grant]. The [phone reuses it with a Host route][request]. It identifies the grant for that device, without a hardware ID or account. | If the route identifies only permission to connect, group it under Other Data Types. User ID would require a user or account identifier. |
| Usage Data → **Other Usage Data** | The [rate balance and last update][rate] can reveal a relay attempt, even one denied for rate limiting. [Authorization][authorize] also sets the time. It cannot establish a successful transfer or a user action. | Group under Other Data Types if purely access-control state. Consider Product Interaction only if evidence shows a feature interaction. |
| Other Data → **Other Data Types** | The [phone presents credentials][request]. The relay checks a [stored verifier][rate] and keeps [session reservations][reserve] for authorization, replay prevention and capacity. | Exclude purely server-created or real-time-only fields if they convey no additional retained phone data. Drop this row if everything else is already covered. |

**Key judgment.** A Mac can register the route even if pairing stays local.
The phone can [fall back automatically][fallback] after direct connection fails.
The manifest covers phone-presented values and retained evidence of their use.
[Apple’s collection test](https://developer.apple.com/app-store/app-privacy-details/#data-collection)
turns on developer or partner access beyond real-time service. Developer-readable
records span requests. Optional setup fails the per-submission choice requirement
for optional disclosure.

**Linkage and purpose.** Repeated requests share a grant and Host. The
[Worker rate limiter][limiter] uses both. A reservation stores session ID and expiry
under the Host, without a direct device column. The [session object][session]
has the Host route, times and role verifiers. Linkage through the Host is weaker
than through the grant. Consider “Linked — No” only with evidence of de-identification
before collection and safeguards against relinking. Routing, authentication and
abuse prevention support App Functionality. No advertising linkage, ad measurement
or broker sharing appears in this flow. Confirm provider practices before relying
on the [tracking and linkage answers](https://developer.apple.com/app-store/app-privacy-details/#linked-data).

**Scope limits.** The verifier is supplied by the Mac or generated for a session.
The phone presents a credential for comparison. This trace shows no retention of
the raw credential in these tables. [Apple exempts an unretained authentication
token used only to serve a request](https://developer.apple.com/app-store/app-privacy-details/).
The open question is whether the persistent verification and reservation records
carry distinct phone data beyond that exchange. The separate [Mac control hash][control]
has no expiry here and is outside this iPhone assessment. [Pinned inner TLS][fallback]
and [binary forwarding][frames] give no evidence of developer-readable audio,
Library content or text. Assess timing and traffic size separately, including
session activity held in socket attachments. No content category based on transit alone.

### Deployed evidence and open decisions

- **December 23 UTC, supplied dashboard observations.** Production and staging
  still run August versions. Both showed Logs, Traces and Logpush off and zero
  ordinary tails. Account destinations and jobs each showed zero. This narrows
  the December 19 gap for current account settings only. No live recheck here.
- **Retention.** In the August source, expiry blocks use. [Revocation or later
  authorization][sweep] can remove a grant. A missed [release][release] can
  leave a reservation until a [later session attempt][retry]. Idle records may
  remain indefinitely. The 366-day grant and [24-hour session limit][limits]
  govern access. [Session cleanup][close] is separate. The [new rendezvous
  alarm][alarm] on main has **not rolled out**. Even after deployment,
  [dormant objects and recovery copies][rollout] need separate verification.
- **Owner review before publication.** Resolve streaming consumers, zone and
  historic exports, older sample expiry, provider access, retention, use and
  onward sharing, including IP, limiter and network metadata. Classify any
  retained IP by actual use under [Apple’s IP guidance](https://developer.apple.com/app-store/app-privacy-details/).
  Check for location, identifier or diagnostic uses. Reassess every purpose and
  tracking answer if findings change.
- **Exact build still open.** Verify the archive, export, embedded SDK manifests
  and aggregate Xcode privacy report against the deployed service. Confirm all
  platforms sharing this App Store record. Obtain the Account Holder’s
  exact-build attestation. Matching files do not clear the hold.

The [app manifest](../../HarcMobileApp/PrivacyInfo.xcprivacy) and
[test-only reference](../../HarcMobileAppTests/ExpectedCollectedDataTypes.json)
use [TN3184](https://developer.apple.com/documentation/technotes/tn3184-adding-data-collection-details-to-your-privacy-manifest)
with Apple’s [data types](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacycollecteddatatypes/nsprivacycollecteddatatype)
and [purposes](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacycollecteddatatypes/nsprivacycollecteddatatypepurposes).
The validator checks structure and agreement. Verify vocabulary separately if
editing both files.

[grant]: https://github.com/jkrack/Harc/blob/6f95febfe844ef615d4d314d70e4fbb359e5accd/Sources/HarcHostTransport/HarcForegroundPairingTicketControllerV1.swift#L210-L253
[request]: https://github.com/jkrack/Harc/blob/6f95febfe844ef615d4d314d70e4fbb359e5accd/Sources/HarcRemoteTransport/HarcRemoteRelay.swift#L527-L581
[fallback]: https://github.com/jkrack/Harc/blob/6f95febfe844ef615d4d314d70e4fbb359e5accd/HarcMobileApp/HarcMobileHostSessionConnector.swift#L97-L149
[limiter]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/index.ts#L38-L60
[rate]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L190-L256
[authorize]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L120-L139
[reserve]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L258-L299
[session]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/relay-session.ts#L201-L294
[control]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L151-L176
[frames]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/relay-session.ts#L101-L134
[sweep]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L94-L107
[release]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L364-L374
[retry]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/host-rendezvous.ts#L208-L218
[limits]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/protocol.ts#L11-L14
[close]: https://github.com/jkrack/Harc/blob/8c849114c4d46609ca15f5e74c505816025cb753/CloudflareRelay/src/relay-session.ts#L162-L199
[alarm]: https://github.com/jkrack/Harc/blob/6f95febfe844ef615d4d314d70e4fbb359e5accd/CloudflareRelay/src/host-rendezvous.ts#L64-L121
[rollout]: ../../CloudflareRelay/README.md#rendezvous-retention-and-rollout

## Historical evidence

### December 19 operational evidence

The source privacy check passed and the production health endpoint returned
OK. Wrangler reported the same single version as August at 100% of traffic.
The settings API reported Logpush off,
no ordinary Tail Workers and null observability. The active version listed
two Durable Object bindings and one rate limiter.

The deployment check stopped because the script settings response omitted
`streaming_tail_consumers`. The account Logpush job check returned HTTP 403.
Confirm streaming consumers and account exports through an authorized view,
verify expiry of the older sampled records, then repeat the assessment against
the final build. The privacy policy URL in the draft does not settle the
App Privacy questionnaire.

### August evidence

The August configuration disabled persistent Workers Logs and Traces and
request telemetry exports. These checks did not assess Durable Object state.

Production Worker version `6aee297a-49ea-4f92-8dab-3bdad4037976` was active at
100%. On 2026-08-09 at 15:12 UTC, the script-settings API returned Logpush
disabled, no Tail Workers, and `observability: null` after the reviewed
settings-only privacy change; the live health endpoint remained HTTP 200.
At 15:18 UTC, the authenticated Cloudflare Observability dashboard returned
zero Workers events and zero traces for `scriptName = "harc-remote-relay"` over
the preceding hour. The query ran more than two minutes after the post-change
health requests, covering Cloudflare's stated dashboard ingestion delay.

The read-only deployment audit was repeated on 2026-08-23 at 17:33 UTC against
the same 100% production version. It again proved Logpush disabled, no Tail
Workers, observability disabled, and live health OK. The counts-only account
Logpush API audit still fails closed with HTTP 403 because the current Wrangler
OAuth token lacks Cloudflare's separate account Logs permission; both available
browser sessions were signed out, so historical-retention/account-export
closeout remains an Account Holder dashboard action.

These historical observations cover logging and exports only.

Apple defines collection as readable data retained longer than necessary to
service the transmitted request. Apple specifically says an IP address sent on
a server call and not retained does not need to be disclosed. If an IP address
is stored, Apple directs developers to disclose the types implied by its use,
such as coarse location, device ID, or diagnostics.

### August evidence and follow-up checks

- **Passed:** production read-back shows Logpush disabled, no Tail Workers, and
  observability absent/disabled on the single version receiving 100% of traffic.
  The source config additionally fixes logs, invocation logs, traces, Logpush,
  Tail Workers, and streaming Tail Workers off/empty.
- **Passed:** the deployed version ID and settings inspection are reproducible
  with `npm run privacy:deployed:check`; the command also verifies `/health`.
  The most recent pass was 2026-08-23 at 17:33 UTC.
- **Passed for the post-change health interval:** authenticated dashboard
  queries returned zero Workers events and zero traces for
  `harc-remote-relay`.
- **Passed for the complete synthetic staging interval:** Host registration,
  session admission, overload close, a 1,000-Host hold, and active transfer ran
  with persistent observability disabled; after the ingestion delay, staging
  dashboard queries returned zero retained Worker events and zero traces.
- **Passed for the deployed Worker and account export surfaces:** script settings have no logs or
  trace destinations, Logpush or Tail Worker; the deployed bundle has only the
  two Durable Object and rate-limit bindings, with no Analytics Engine, R2, D1,
  or other request-log binding. The authenticated Account Holder dashboard
  additionally showed **No Logpush jobs** under Account-scoped Logpush.
- **Passed in the Account Holder dashboard; executable API check prepared:**
  `npm run privacy:account-logpush:check` uses the account Logpush job-list API
  without printing destinations or filters and fails if any
  `workers_trace_events` export exists. The current Wrangler OAuth token lacks
  the separate Logs permission, so the dashboard supplied this run's evidence.
- **Passed:** a purpose-built aggregate-only observer discarded 261 header
  fields, 28 secret-header occurrences, six named canaries, and 11 Cloudflare
  metadata objects across 85 complete-flow events. It persisted no raw values,
  logs, exceptions, or diagnostics, then was detached and deleted. Raw
  Cloudflare real-time tailing remains prohibited.
- **Passed:** the account is on Workers Paid and the staging resource/cost
  dashboard was recorded. Remaining service metrics exposed aggregate counts
  and percentiles rather than request headers, route IDs, IP-derived location,
  user agents, or content.
- Confirm that any records created by the superseded private-beta configuration
  have expired. Cloudflare documents seven-day Workers Logs/Traces retention on
  the Paid plan; records last created on 2026-08-09 must be absent by
  2026-08-16 before the privacy answer is frozen.
- **Passed locally and through real staging application transport:** the
  negative relay-frame inspection found no invitation,
  credential, path, recording name, transcript, audio, or inner application
  plaintext; the pinned TLS bootstrap, Library, reconciliation, and resume flow
  then passed through the deployed staging Worker, including during the bounded
  safe-redaction exercise.

## Account Holder decision for the exact build

Keep submission on hold until the Account Holder has recorded all of the following.

- Match the candidate and deployed relay to the reviewed source. Inventory
  stored route, Host and session state separately from request logs, provider
  access, IP handling and exports. Verify retention and deletion behavior,
  including an expired grant with no subsequent traffic.
- Determine which fields are accessible beyond a request, their purposes,
  applicable Apple categories, linkability and any disclosure exceptions.
  Random values, optional use and disabled logging alone do not settle this.
- Resolve the streaming consumer, account export and historical expiry gaps.
  Reconcile the resulting answers across the surfaces below and obtain
  exact-build owner attestation. If any answer remains uncertain, stop.

## Privacy manifest consistency

The shipped `PrivacyInfo.xcprivacy`, App Store Connect answer, in-app Privacy &
Data copy, public privacy policy, and deployed relay must describe the same
release behavior. Any production change that enables persistent request
observability requires all five surfaces to be reviewed before deployment.

## Primary references

- [Apple App Privacy details](https://developer.apple.com/app-store/app-privacy-details/)
- [Apple privacy manifests](https://developer.apple.com/documentation/bundleresources/describing-data-use-in-privacy-manifests)
- [Cloudflare Workers Logs](https://developers.cloudflare.com/workers/observability/logs/workers-logs/)
- [Cloudflare Workers Traces](https://developers.cloudflare.com/workers/observability/traces/)
- [Cloudflare trace fields](https://developers.cloudflare.com/workers/observability/traces/spans-and-attributes/)
