# HarcMobile App Privacy assessment

**Updated:** 2026-12-19
**Decision owner:** App Store Connect Account Holder

## Submission hold · December 19, 2026

**Do not attest “Data Not Collected” or submit this candidate.** Disabling
Workers Logs, Traces and exports addresses telemetry. Harc Remote also stores
operational data across requests. [Apple’s collection definition](https://developer.apple.com/app-store/app-privacy-details/)
asks who can access data sent off device beyond the real-time request, including
data used for app functionality. Encrypted recording content and readable
routing data require separate assessments.

### Optional relay state in source `9f627fc7`

1. After approval the [Host pairing controller](https://github.com/jkrack/Harc/blob/9f627fc7713a91f60e245991c8a6c10b8bd582a9/Sources/HarcHostTransport/HarcForegroundPairingTicketControllerV1.swift#L210-L253)
   replaces a one-time invitation with a fresh, reusable device route per
   grant. Its authorization expires 366 days after approval.
2. The [session request](https://github.com/jkrack/Harc/blob/9f627fc7713a91f60e245991c8a6c10b8bd582a9/Sources/HarcRemoteTransport/HarcRemoteRelay.swift#L527-L544)
   sends random Host and device route identifiers and presents a capability.
   Reusing the route lets the service associate requests for the same grant.
   That alone does not settle whether Apple considers the data linked to a user.
3. The [rendezvous Durable Object](https://github.com/jkrack/Harc/blob/9f627fc7713a91f60e245991c8a6c10b8bd582a9/CloudflareRelay/src/host-rendezvous.ts#L47-L139)
   persists the route ID, capability hash, kind, expiry, consumption flag,
   rate-limit balance and last rate-limit update time. [Session admission](https://github.com/jkrack/Harc/blob/9f627fc7713a91f60e245991c8a6c10b8bd582a9/CloudflareRelay/src/host-rendezvous.ts#L220-L256)
   checks the row and updates rate-limit state. Expiry denies access. The row
   may remain until a later authorization sweeps expired rows or the Host
   revokes the route. **366 days is not a verified deletion deadline.**

This is a source trace. It establishes neither the deployed storage lifetime
nor the final binary’s behavior. Verify both before deciding what to disclose.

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

## August evidence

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

## August evidence and follow-up checks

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
