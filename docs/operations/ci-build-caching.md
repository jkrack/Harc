# CI build caching

The package, macOS app and iOS simulator jobs each restore their own build
cache, then run their normal incremental build and every existing test,
execution-result, security and helper-validation gate. A cache hit never stands
in for validation. Builds and test execution retain their separate time budgets,
two-worker CI limit and serialized Xcode test execution.

Both pull requests and main run these lanes. Successful main runs seed caches
visible to later PRs; a PR-scoped cache can accelerate retries of that PR but
cannot seed main. Fork PRs may restore compatible caches and do not save them.
Only successful lanes publish caches, after their final gate and evidence
upload. Cache action restore/save uses a pinned v4 commit. A missing cache is a
normal cold build.

## Compatibility and contents

`scripts/ci-build-cache.py key --lane <package|macos|mobile>` binds the cache to
its format version, lane, macOS/architecture, selected Xcode and Swift compiler,
SDKs, package/dependency inputs and build scripts/workflow. Its immutable key
also includes the checked-out source tree. The restore prefix drops only that
source tree suffix; it never crosses toolchain, dependency, recipe or lane
boundaries. Xcode builds and helper lookup use the same explicit DerivedData
and cloned-package paths, and the current checkout SHA is supplied as
`HARC_BUILD_SHA` even on a warm build. Both app lanes verify the built app
Info.plist carries that exact checkout SHA before saving a cache.

| Lane | Cached reusable state |
| --- | --- |
| SwiftPM package | `.ci-cache/package/Build` staged from `.build`, plus source metadata |
| macOS app | `.ci-cache/macos/DerivedData`, `.ci-cache/macos/SourcePackages`, `.build-daemon`, source metadata |
| iOS simulator | `.ci-cache/mobile/DerivedData`, `.ci-cache/mobile/SourcePackages`, source metadata |

The package build is cloned before runtime tests and the external-construction
boundary check. That boundary intentionally uses disposable module caches;
its later build flags must not contaminate the reusable package snapshot. The
snapshot is saved only if all subsequent gates pass. Embedded helpers still run
their incremental SwiftPM builds, copy and signing phases on every app build.

Index stores, logs, result bundles, test diagnostics and Xcode test-run manifests
are pruned from cache payloads. Project source checkout bytes, repository refs/stash, validation artifacts,
UI fixture data, Keychains and credentials are never cached. Dependency
checkouts and their package-manager metadata are reusable build inputs. Cache
payloads are regenerable and may be evicted; retained evidence uploads are
independent of cache availability.

## Incremental correctness

A fresh checkout changes source timestamps. A successful build records tracked
file and generated-project metadata: path, size, SHA-256 and nanosecond mtime.
On a later restore, timestamps are reused only when current file bytes match.
Changed files keep their fresh timestamps, including same-size edits. Source
contents are never overwritten. Unsafe paths, symlinks and malformed metadata
cannot be followed. Missing or invalid metadata discards only the lane's
regenerable cache and falls back to a cold build.

Run focused regressions without compiling or launching the personal app:

```sh
python3 -B -m unittest discover -s scripts/tests -p 'test_ci_build_cache*.py' -v
python3 -B -m unittest discover -s scripts/tests -p test_ci_job_partition.py -v
python3 -B -m unittest discover -s scripts/tests -p test_mobile_stage_budgets.py -v
```

Before merging a cache change, run full hosted validation from a cold cache,
then rerun the same candidate to prove cache restore and unchanged test/gate
execution. Inspect restore/save sizes and build timings rather than treating
`cache-hit` alone as evidence of faster or correct compilation. Successful main
validation then establishes shared caches for subsequent PRs. These checks do
not qualify physical devices, release signing, notarization or publication.
