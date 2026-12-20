#!/usr/bin/env python3
"""Fail-closed release stages used by Harc's Conductor Actions.

Candidate construction remains local. The explicit publish-testflight stage uses
App Store Connect API authentication to upload, wait for processing, and assign
only the approved private internal group. Sparkle publication remains separate.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from typing import Any, Iterable

sys.path.insert(0, str(Path(__file__).resolve().parent))

from harc_release_identity import read_identities  # noqa: E402
from harc_app_store_connect import (  # noqa: E402
    AppStoreConnectClient,
    AppStoreConnectConfig,
    AppStoreConnectError,
    upload_archive,
)


DEFAULT_RELEASE_ROOT = Path("/Volumes/MacMiniSDD/HarcBuilds/conductor-releases")
MIN_SOURCE_FREE_GIB = 5
MIN_RELEASE_FREE_GIB = 8


class ReleaseError(RuntimeError):
    pass


def run(
    command: Iterable[str],
    *,
    cwd: Path,
    env: dict[str, str] | None = None,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    printable = " ".join(command)
    print(f"==> {printable}", flush=True)
    return subprocess.run(
        list(command),
        cwd=cwd,
        env=env,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def captured(command: Iterable[str], *, cwd: Path) -> str:
    try:
        return run(command, cwd=cwd, capture=True).stdout.strip()
    except subprocess.CalledProcessError as error:
        detail = (error.stderr or error.stdout or "").strip()
        raise ReleaseError(detail or f"command failed: {' '.join(command)}") from error


def require_tool(name: str) -> None:
    if shutil.which(name) is None:
        raise ReleaseError(f"required tool is unavailable: {name}")


def free_gib(path: Path) -> int:
    return shutil.disk_usage(path).free // (1024**3)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


class ReleaseController:
    def __init__(self) -> None:
        default_repo = Path(__file__).resolve().parents[1]
        self.repo = Path(os.environ.get("HARC_RELEASE_REPO_ROOT", default_repo)).resolve()
        self.release_root = Path(
            os.environ.get("HARC_RELEASE_ROOT", DEFAULT_RELEASE_ROOT)
        ).resolve()
        self.default_branch = os.environ.get("CONDUCTOR_DEFAULT_BRANCH", "main")
        self.mac, self.ios = read_identities(self.repo)
        self.mac_version, self.mac_build = self.mac["version"], self.mac["build"]
        self.ios_version, self.ios_build = self.ios["version"], self.ios["build"]
        self.source_sha = captured(["git", "rev-parse", "HEAD"], cwd=self.repo)
        if not re.fullmatch(r"[0-9a-f]{40}", self.source_sha):
            raise ReleaseError("HEAD is not a full Git commit identity")
        self.candidate = self.release_root / (
            f"Harc-{self.mac_version}-{self.mac_build}-HarcMobile-{self.ios_version}-"
            f"{self.ios_build}-{self.ios['distribution']}-{self.source_sha[:12]}"
        )
        self.manifest = self.candidate / "release-manifest.json"

        self.ios_archive = (
            self.candidate / "ios" / f"HarcMobile-{self.ios_version}-{self.ios_build}.xcarchive"
        )

    def _git_status(self) -> str:
        return captured(
            ["git", "status", "--porcelain=v1", "--untracked-files=all"], cwd=self.repo
        )

    def _origin_main(self, *, fetch: bool) -> str:
        if fetch:
            run(["git", "fetch", "--quiet", "origin", self.default_branch], cwd=self.repo)
        return captured(["git", "rev-parse", f"origin/{self.default_branch}"], cwd=self.repo)

    def _latest_ci(self) -> dict[str, Any] | None:
        output = captured(
            [
                "gh",
                "run",
                "list",
                "--commit",
                self.source_sha,
                "--workflow",
                "CI",
                "--event",
                "push",
                "--limit",
                "10",
                "--json",
                "status,conclusion,databaseId,headSha,url,createdAt",
            ],
            cwd=self.repo,
        )
        runs = json.loads(output)
        exact = [item for item in runs if item.get("headSha") == self.source_sha]
        if not exact:
            return None
        exact.sort(key=lambda item: item.get("createdAt", ""), reverse=True)
        return exact[0]

    def _read_manifest(self) -> dict[str, Any]:
        identity = {
            "schemaVersion": 2,
            "macOS": self.mac,
            "iOS": self.ios,
            "sourceSHA": self.source_sha,
            "defaultBranch": self.default_branch,
            "candidateDirectory": str(self.candidate),
        }
        if not self.manifest.exists():
            return {**identity, "stages": {}, "artifacts": {}}
        data = json.loads(self.manifest.read_text())
        if any(data.get(key) != value for key, value in identity.items()):
            raise ReleaseError("existing release manifest belongs to another candidate")
        for name, expected in (("macDMG", self.mac), ("iosArchive", self.ios),
                               ("appStoreConnect", self.ios)):
            receipt = data["artifacts"].get(name)
            if receipt is not None and any(receipt.get(k) != v for k, v in expected.items()):
                raise ReleaseError(f"{name} receipt identity does not match this candidate")
        return data

    def _write_manifest(self, completed_stage: str, artifacts: dict[str, Any] | None = None) -> None:
        self.candidate.mkdir(parents=True, exist_ok=True)
        data = self._read_manifest()
        timestamp = dt.datetime.now(dt.timezone.utc).isoformat()
        data["stages"][completed_stage] = {"completedAt": timestamp}
        if artifacts:
            data["artifacts"].update(artifacts)
        temporary = self.manifest.with_suffix(".json.tmp")
        temporary.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
        temporary.replace(self.manifest)

    def status(self) -> int:
        origin = self._origin_main(fetch=False)
        clean = not self._git_status()
        print(f"Mac:       Harc {self.mac_version} ({self.mac_build})")
        print(f"iOS:       HarcMobile {self.ios_version} ({self.ios_build}) "
              f"[{self.ios['distribution']}]")
        print(f"Source:    {self.source_sha}")
        print(f"origin/{self.default_branch}: {origin}")
        print(f"Tree:      {'clean' if clean else 'DIRTY'}")
        print(f"Output:    {self.candidate}")
        release_probe = self.release_root if self.release_root.exists() else self.release_root.parent
        if release_probe.exists():
            print(f"SSD free:  {free_gib(release_probe)} GiB")
            if not self.release_root.exists():
                print("Output:    release root will be created by the first gated stage")
        else:
            print(f"SSD:       unavailable ({release_probe})")
        try:
            ci = self._latest_ci()
            if ci:
                print(
                    "Main CI:   "
                    f"{ci.get('status')}/{ci.get('conclusion') or 'pending'} "
                    f"{ci.get('url')}"
                )
            else:
                print("Main CI:   no push run found for this exact source")
        except (ReleaseError, json.JSONDecodeError) as error:
            print(f"Main CI:   unavailable ({error})")
        if self.manifest.exists():
            data = self._read_manifest()
            stages = ", ".join(sorted(data.get("stages", {}))) or "none"
            print(f"Stages:    {stages}")
        else:
            print("Stages:    none")
        try:
            api = AppStoreConnectClient(AppStoreConnectConfig.load())
            connection = api.check()
            print(
                "Apple API:  connected to "
                f"{connection['bundleID']} / {connection['groupName']}"
            )
        except AppStoreConnectError as error:
            print(f"Apple API:  unavailable ({error})")
        try:
            prs = captured(
                [
                    "gh",
                    "pr",
                    "list",
                    "--state",
                    "open",
                    "--limit",
                    "50",
                    "--json",
                    "number,title,isDraft,mergeStateStatus,url",
                ],
                cwd=self.repo,
            )
            rows = json.loads(prs)
            print(f"Open PRs:  {len(rows)} (informational; release inclusion is reviewed in chat)")
            for item in rows:
                draft = "draft" if item.get("isDraft") else item.get("mergeStateStatus", "unknown")
                print(f"  #{item['number']} [{draft}] {item['title']} — {item['url']}")
        except (ReleaseError, json.JSONDecodeError) as error:
            print(f"Open PRs:  unavailable ({error})")
        return 0

    def common_gate(self) -> None:
        if os.environ.get("CONDUCTOR_IS_LOCAL") == "0":
            raise ReleaseError("release Actions require a local Mac workspace")
        for tool in ("git", "gh", "xcodebuild", "xcodegen"):
            require_tool(tool)
        dirty = self._git_status()
        if dirty:
            raise ReleaseError(f"release source is not clean:\n{dirty}")
        origin = self._origin_main(fetch=True)
        if self.source_sha != origin:
            raise ReleaseError(
                f"HEAD {self.source_sha} is not exact origin/{self.default_branch} {origin}"
            )
        fallback = (self.repo / "Sources/HarcCore/Version.swift").read_text()
        expected = f'public static let fallbackVersion = "{self.mac_version}"'
        if expected not in fallback:
            raise ReleaseError("HarcCore fallbackVersion does not match project.yml")
        source_free = free_gib(self.repo)
        if source_free < MIN_SOURCE_FREE_GIB:
            raise ReleaseError(
                f"source volume has {source_free} GiB free; stop below {MIN_SOURCE_FREE_GIB} GiB"
            )
        if not self.release_root.parent.exists():
            raise ReleaseError(
                f"release volume is unavailable: {self.release_root.parent}"
            )
        self.release_root.mkdir(parents=True, exist_ok=True)
        release_free = free_gib(self.release_root)
        if release_free < MIN_RELEASE_FREE_GIB:
            raise ReleaseError(
                f"release volume has {release_free} GiB free; require {MIN_RELEASE_FREE_GIB} GiB"
            )
        ci = self._latest_ci()
        if not ci:
            raise ReleaseError("no main push CI run exists for the exact source SHA")
        if ci.get("status") != "completed" or ci.get("conclusion") != "success":
            raise ReleaseError(
                "latest exact-source main CI is not green: "
                f"{ci.get('status')}/{ci.get('conclusion') or 'pending'} {ci.get('url')}"
            )
        self._write_manifest("source-gate")

    def generate_project(self) -> None:
        run(["xcodegen", "generate"], cwd=self.repo)

    def preflight(self) -> int:
        self.common_gate()
        self.generate_project()
        run(
            ["swift", "test", "--jobs", "2", "--filter", "VersionTests"],
            cwd=self.repo,
        )
        run(["./scripts/preflight-harcmobile-app-store.sh"], cwd=self.repo)
        connection = AppStoreConnectClient(AppStoreConnectConfig.load()).check()
        self._write_manifest(
            "combined-preflight",
            {
                "appStoreConnectivity": {
                    **connection,
                    "state": "api-verified",
                }
            },
        )
        print("Combined Mac/iOS release preflight passed.")
        return 0

    def app_store_api_check(self) -> int:
        require_tool("openssl")
        connection = AppStoreConnectClient(AppStoreConnectConfig.load()).check()
        print("App Store Connect API authentication passed.")
        print(f"App:       {connection['bundleID']} ({connection['appID']})")
        print(f"Group:     {connection['groupName']} ({connection['groupID']})")
        print(f"Key:       {connection['keyID']}")
        return 0

    def smoke(self) -> int:
        environment = dict(os.environ, HARC_BUILD_JOBS="2")
        run(["bash", "scripts/test-post-merge-smoke.sh"], cwd=self.repo, env=environment)
        print("Post-merge smoke passed.")
        return 0

    def build_mac(self) -> int:
        self.common_gate()
        self.generate_project()
        mac_root = self.candidate / "macos"
        distribution = mac_root / "dist"
        dmg = distribution / f"Harc-{self.mac_version}.dmg"
        if dmg.exists():
            if self.manifest.exists():
                data = self._read_manifest()
                receipt = data.get("artifacts", {}).get("macDMG", {})
                if (
                    receipt.get("path") == str(dmg)
                    and receipt.get("sha256") == sha256(dmg)
                    and receipt.get("state") == "signed-unnotarized"
                ):
                    print(f"Mac candidate already built with matching receipt: {dmg}")
                    return 0
            raise ReleaseError(
                f"unrecognized Mac candidate exists and will not be overwritten: {dmg}"
            )
        mac_root.mkdir(parents=True, exist_ok=True)
        environment = dict(
            os.environ,
            HARC_BUILD_JOBS="2",
            HARC_RELEASE_DERIVED=str(mac_root / "DerivedData"),
            HARC_RELEASE_DIST=str(distribution),
        )
        run(["./scripts/build-release.sh"], cwd=self.repo, env=environment)
        if not dmg.is_file():
            raise ReleaseError(f"release build did not produce {dmg}")
        self._write_manifest(
            "mac-candidate-built",
            {
                "macDMG": {
                    **self.mac,
                    "path": str(dmg),
                    "sha256": sha256(dmg),
                    "state": "signed-unnotarized",
                }
            },
        )
        print(f"Mac candidate built (not published): {dmg}")
        return 0

    def archive_ios(self) -> int:
        self.common_gate()
        self.generate_project()
        run(["./scripts/preflight-harcmobile-app-store.sh"], cwd=self.repo)
        config = AppStoreConnectConfig.load()
        ios_root = self.candidate / "ios"
        archive = self.ios_archive
        ios_root.mkdir(parents=True, exist_ok=True)
        if not archive.exists():
            with config.materialized_private_key() as private_key_path:
                run(
                    [
                        "xcodebuild",
                        "-jobs",
                        "2",
                        "SWIFT_MAXIMUM_CONCURRENT_COMPILE_TASKS=2",
                        "-project",
                        "Harc.xcodeproj",
                        "-scheme",
                        "HarcMobile",
                        "-configuration",
                        "Release",
                        "-destination",
                        "generic/platform=iOS",
                        "-derivedDataPath",
                        str(ios_root / "DerivedData"),
                        "-clonedSourcePackagesDirPath",
                        str(ios_root / "SourcePackages"),
                        "-archivePath",
                        str(archive),
                        "-allowProvisioningUpdates",
                        "-authenticationKeyPath",
                        str(private_key_path),
                        "-authenticationKeyID",
                        config.key_id,
                        "-authenticationKeyIssuerID",
                        config.issuer_id,
                        "CODE_SIGN_STYLE=Automatic",
                        f"DEVELOPMENT_TEAM={config.team_id}",
                        f"HARC_BUILD_SHA={self.source_sha}",
                        "archive",
                    ],
                    cwd=self.repo,
                )
        run(
            ["./scripts/preflight-harcmobile-app-store.sh", "--archive", str(archive)],
            cwd=self.repo,
        )
        info = archive / "Info.plist"
        prior_receipt = self._read_manifest()["artifacts"].get("iosArchive")
        if prior_receipt and (prior_receipt.get("path") != str(archive)
                              or prior_receipt.get("infoPlistSHA256") != sha256(info)):
            raise ReleaseError("iOS archive identity changed after its manifest receipt")
        prior_state = prior_receipt.get("state") if prior_receipt else None
        self._write_manifest(
            "ios-candidate-archived",
            {
                "iosArchive": {
                    **self.ios,
                    "path": str(archive),
                    "infoPlistSHA256": sha256(info),
                    "state": prior_state or "archived-not-uploaded",
                }
            },
        )
        if prior_state in {"uploaded-private-testing", "upload-submitted-processing"}:
            print(f"iOS candidate archive reverified; TestFlight state retained: {archive}")
        else:
            print(f"iOS candidate archived and verified (not uploaded): {archive}")
        return 0

    def publish_testflight(self) -> int:
        if self.ios["distribution"] != "private-testflight":
            raise ReleaseError("candidate is not explicitly designated for private TestFlight")
        self.common_gate()
        require_tool("openssl")
        if not self.manifest.exists():
            raise ReleaseError("release manifest is missing; archive the iOS candidate first")
        manifest = self._read_manifest()
        receipt = manifest.get("artifacts", {}).get("iosArchive", {})
        archive = self.ios_archive
        info = archive / "Info.plist"
        if receipt.get("path") != str(archive) or not info.is_file():
            raise ReleaseError("release manifest does not identify the expected iOS archive")
        if receipt.get("infoPlistSHA256") != sha256(info):
            raise ReleaseError("iOS archive identity changed after its manifest receipt")
        run(
            ["./scripts/preflight-harcmobile-app-store.sh", "--archive", str(archive)],
            cwd=self.repo,
        )

        config = AppStoreConnectConfig.load()
        api = AppStoreConnectClient(config)
        connection = api.check()
        resource = api.find_build(connection["appID"], self.ios_version, self.ios_build)
        prior_api_state = (
            manifest.get("artifacts", {})
            .get("appStoreConnect", {})
            .get("state")
        )
        if resource is None:
            if prior_api_state in {"upload-submitted-processing", "private-group-verified"}:
                print(
                    "A successful upload is already recorded; waiting for Apple instead "
                    "of risking a duplicate upload."
                )
            else:
                upload_archive(
                    config,
                    archive=archive,
                    output_directory=self.candidate / "ios" / "upload",
                )
                self._write_manifest(
                    "ios-upload-submitted",
                    {
                        "appStoreConnect": {
                            **connection,
                            **self.ios,
                            "state": "upload-submitted-processing",
                        },
                        "iosArchive": {
                            **receipt,
                            "state": "upload-submitted-processing",
                        },
                    },
                )
        else:
            if prior_api_state not in {
                "upload-submitted-processing",
                "private-group-verified",
            }:
                raise ReleaseError(
                    f"App Store Connect already contains build {self.ios_version} "
                    f"({self.ios_build}), but this exact candidate has no successful upload "
                    "receipt. Increment HARC_MOBILE_BUILD and create a new "
                    "candidate instead of binding an unrelated build."
                )
            state = resource.get("attributes", {}).get("processingState", "unknown")
            print(
                f"App Store Connect already has build {self.ios_version} ({self.ios_build}); "
                f"state={state}. Upload skipped."
            )

        timeout_seconds = int(os.environ.get("HARC_ASC_PROCESSING_TIMEOUT_SECONDS", "3600"))
        interval_seconds = int(os.environ.get("HARC_ASC_PROCESSING_INTERVAL_SECONDS", "30"))
        if timeout_seconds <= 0 or interval_seconds <= 0:
            raise ReleaseError("App Store Connect processing timing must be positive")
        resource = api.wait_for_build(
            connection["appID"],
            self.ios_version,
            self.ios_build,
            timeout_seconds=timeout_seconds,
            interval_seconds=interval_seconds,
        )
        api.add_build_to_group(resource["id"], connection["groupID"])
        attributes = resource.get("attributes", {})
        self._write_manifest(
            "ios-private-testflight-available",
            {
                "appStoreConnect": {
                    **connection,
                    **self.ios,
                    "buildID": resource["id"],
                    "processingState": attributes.get("processingState"),
                    "buildAudienceType": attributes.get("buildAudienceType"),
                    "state": "private-group-verified",
                },
                "iosArchive": {
                    **receipt,
                    "state": "uploaded-private-testing",
                },
            },
        )
        print(
            f"TestFlight build {self.ios_version} ({self.ios_build}) is available to "
            f"{connection['groupName']}."
        )
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "command",
        choices=(
            "status",
            "preflight",
            "smoke",
            "build-mac",
            "archive-ios",
            "app-store-api-check",
            "publish-testflight",
        ),
    )
    args = parser.parse_args()
    try:
        controller = ReleaseController()
        return getattr(controller, args.command.replace("-", "_"))()
    except (
        AppStoreConnectError,
        ReleaseError,
        subprocess.CalledProcessError,
        OSError,
        ValueError,
        json.JSONDecodeError,
    ) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
