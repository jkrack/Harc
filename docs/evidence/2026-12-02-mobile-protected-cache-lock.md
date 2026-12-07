# HarcMobile protected Library cache lock-state correction

## Observed failure

The submitted TestFlight 0.14.24 (81) report records a SIGBUS while SQLite
accessed its mapped WAL index during a cached Library refresh. The kernel
reported that the inode protection class disallowed page-in. The report's
binary UUID matched the retained build-81 archive. The raw report and tester
metadata remain outside the repository.

## Correction prepared for 0.14.24 (82)

The Library cache retains complete file protection. Its lifetime owner handles
lock and background notifications synchronously, drains active SQL, and closes
the mapped connection before returning. New cache operations fail closed until
foreground and protected-data availability permit a lazy reopen. Reopening
reapplies FULL synchronous/fullfsync and the existing storage attributes. A
failed close cannot authorize reuse of the old connection.

Library refresh is cancelled and invalidated on suspension; late network
success or failure cannot repopulate the protected cache or replace a newer
refresh. Background capture and transfer acknowledgments keep their separate
after-first-unlock storage policy.

## Local software evidence

The focused client-store harness ran the exact production sources and resolved
pins: all 56 tests in eight suites passed. New cases cover connection closure,
repeated reopening with retained rows/cursor and durability settings, failure
to close a retained statement, draining an active read, and transfer persistence
while the Library cache is suspended.

The HarcMobile simulator app, embedded recording widget, and test targets built.
The configuration, local Library, refresh presentation, and protected-cache
lifecycle selection passed 41 tests with zero failures or skips. The result-tree
gate independently verified execution, including synchronous lock notifications,
background unlock, and lock during asynchronous bootstrap. Late success/failure
refresh cases and a background bootstrap also passed. Ten CI-partition tooling
regressions passed.

Local logs, result JSON, and the xcresult bundle are retained under
`/Volumes/MacMiniSDD/HarcBuilds/mobile-protected-cache-20261202/`.
These diagnostic builds preceded the clean release commit; they are not sealed
archive or physical lock-state qualification. Full exact-source hosted CI,
archive/signature preflight, Apple processing, and the real iPhone lock/unlock
regression remain release follow-up checks. Public App Store qualification
remains NO-GO under the current candidate gap register.

## Startup availability correction

The first hosted iOS 26.5 UI run exposed a startup-state regression: app
accessibility snapshots remained on the protected-data-unavailable screen even
though the simulator was running unlocked. Bootstrap now samples current UIKit
availability and foreground state before work and again after asynchronous
identity resolution. A current active event retries a bootstrap that was
blocked earlier. This does not replay a delayed unlock notification or reopen
an inactive cache.

The complete production mobile selection then passed locally on the warmed
iPhone 17 / iOS 27.0 simulator: 156 app and UI tests, zero failures or skips.
The result-tree gate verified all production-required cases and the new
parameterized early-startup-availability case. This included the cached Library
navigation case that failed in the earlier local diagnostic. All 243 tooling
regressions also passed. Logs and results retain the `startup-fix-` prefix in
the local evidence directory above. These are unsealed development observations;
the updated pushed source still requires hosted validation, a fresh signed
archive, and real iPhone lock/unlock testing.

Foreground entry also reloads the reopened cache before attempting a Host
refresh, so a coordinator created while suspended restores retained rows even
without an adoption. The added suspended-bootstrap regression, complete cache
lifecycle/refresh suites, and affected Library/Setup & Sync UI cases passed in
a follow-up selection of 25 tests with the result-tree gate. This small follow-up
uses the `foreground-` evidence prefix; it is not physical qualification.
