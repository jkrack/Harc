#!/usr/bin/env python3
"""Minimal, fail-closed App Store Connect client for Harc TestFlight releases."""

from __future__ import annotations

import base64
import binascii
import contextlib
import dataclasses
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time
from typing import Any, Callable, Iterator
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


API_BASE = "https://api.appstoreconnect.apple.com"
DEFAULT_CONFIG = Path.home() / "Library/Application Support/HarcRelease/app-store-connect.json"
DEFAULT_KEYCHAIN_SERVICE = "com.harc.release.app-store-connect"
SECURITY_TOOL = "/usr/bin/security"
EXPECTED_BUNDLE_ID = "com.harc.HarcMobile"
EXPECTED_GROUP_NAME = "James Only - Experimental"
EXPECTED_TEAM_ID = "63TNU5M7P4"


class AppStoreConnectError(RuntimeError):
    pass


def _validated_private_key(value: bytes) -> bytes:
    key = value.strip()
    if not (
        key.startswith(b"-----BEGIN PRIVATE KEY-----")
        and key.endswith(b"-----END PRIVATE KEY-----")
    ):
        raise AppStoreConnectError("App Store Connect Keychain item is not a PEM private key")
    return key + b"\n"


def _read_keychain_private_key(service: str, account: str) -> bytes:
    result = subprocess.run(
        [SECURITY_TOOL, "find-generic-password", "-s", service, "-a", account, "-w"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        raise AppStoreConnectError(
            "App Store Connect private key is unavailable in the login Keychain "
            f"(service {service}, account {account})"
        )
    try:
        decoded = base64.b64decode(result.stdout.strip(), validate=True)
    except (ValueError, binascii.Error) as error:
        raise AppStoreConnectError(
            "App Store Connect Keychain item has an invalid stored representation"
        ) from error
    return _validated_private_key(decoded)


def _store_keychain_private_key(service: str, account: str, private_key: bytes) -> None:
    encoded = base64.b64encode(_validated_private_key(private_key))
    result = subprocess.run(
        [
            SECURITY_TOOL,
            "add-generic-password",
            "-s",
            service,
            "-a",
            account,
            "-l",
            f"Harc App Store Connect API ({account})",
            "-U",
            "-w",
        ],
        # With -w at the end, security reads the value twice for confirmation.
        # Keep both copies on stdin so the secret never appears in process arguments.
        input=encoded + b"\n" + encoded + b"\n",
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        # `security` otherwise opens /dev/tty when this action is launched from
        # Conductor and ignores the piped value in favor of interactive prompts.
        # A fresh session has no controlling terminal, so the secret is read
        # only from this pipe and never appears in process arguments.
        start_new_session=True,
    )
    if result.returncode != 0:
        detail = result.stderr.decode(errors="replace").strip()
        raise AppStoreConnectError(
            "could not save the App Store Connect key in the login Keychain"
            + (f": {detail}" if detail else "")
        )


def install_keychain_configuration(
    *, issuer_id: str, key_id: str, private_key_path: Path
) -> Path:
    issuer_id = issuer_id.strip()
    key_id = key_id.strip()
    if not issuer_id or not key_id:
        raise AppStoreConnectError("Issuer ID and Key ID are required")
    if not private_key_path.is_file() or private_key_path.is_symlink():
        raise AppStoreConnectError(
            "the selected .p8 file is unavailable or not a regular file"
        )
    try:
        private_key = private_key_path.read_bytes()
    except OSError as error:
        raise AppStoreConnectError(f"could not read the selected .p8 file: {error}") from error
    _store_keychain_private_key(DEFAULT_KEYCHAIN_SERVICE, key_id, private_key)
    if _read_keychain_private_key(DEFAULT_KEYCHAIN_SERVICE, key_id) != _validated_private_key(
        private_key
    ):
        raise AppStoreConnectError("the App Store Connect Keychain verification did not match")

    config_path = Path(os.environ.get("HARC_ASC_CONFIG", DEFAULT_CONFIG)).expanduser()
    config_path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(
        {"issuerID": issuer_id, "keyID": key_id}, indent=2, sort_keys=True
    ) + "\n"
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=f".{config_path.name}.", dir=config_path.parent
    )
    temporary = Path(temporary_name)
    try:
        os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "w") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        temporary.replace(config_path)
    except BaseException:
        temporary.unlink(missing_ok=True)
        raise
    return config_path


def _b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode("ascii")


def _der_length(value: bytes, offset: int) -> tuple[int, int]:
    if offset >= len(value):
        raise AppStoreConnectError("invalid DER signature length")
    first = value[offset]
    offset += 1
    if first < 0x80:
        return first, offset
    count = first & 0x7F
    if count == 0 or count > 2 or offset + count > len(value):
        raise AppStoreConnectError("unsupported DER signature length")
    length = int.from_bytes(value[offset : offset + count], "big")
    return length, offset + count


def der_ecdsa_to_raw(signature: bytes, component_size: int = 32) -> bytes:
    """Convert OpenSSL's ASN.1 ECDSA signature to JWT's fixed-width R || S."""

    if not signature or signature[0] != 0x30:
        raise AppStoreConnectError("invalid DER ECDSA sequence")
    sequence_length, offset = _der_length(signature, 1)
    if offset + sequence_length != len(signature):
        raise AppStoreConnectError("invalid DER ECDSA sequence length")
    components: list[bytes] = []
    for _ in range(2):
        if offset >= len(signature) or signature[offset] != 0x02:
            raise AppStoreConnectError("invalid DER ECDSA integer")
        length, value_offset = _der_length(signature, offset + 1)
        value = signature[value_offset : value_offset + length]
        if len(value) != length:
            raise AppStoreConnectError("truncated DER ECDSA integer")
        value = value.lstrip(b"\0") or b"\0"
        if len(value) > component_size:
            raise AppStoreConnectError("oversized DER ECDSA integer")
        components.append(value.rjust(component_size, b"\0"))
        offset = value_offset + length
    if offset != len(signature):
        raise AppStoreConnectError("unexpected DER ECDSA trailing data")
    return b"".join(components)


@dataclasses.dataclass(frozen=True)
class AppStoreConnectConfig:
    issuer_id: str
    key_id: str
    keychain_service: str = DEFAULT_KEYCHAIN_SERVICE
    bundle_id: str = EXPECTED_BUNDLE_ID
    group_name: str = EXPECTED_GROUP_NAME
    team_id: str = EXPECTED_TEAM_ID

    @classmethod
    def load(cls) -> "AppStoreConnectConfig":
        config_path = Path(os.environ.get("HARC_ASC_CONFIG", DEFAULT_CONFIG)).expanduser()
        values: dict[str, Any] = {}
        if config_path.exists():
            try:
                values = json.loads(config_path.read_text())
            except (OSError, json.JSONDecodeError) as error:
                raise AppStoreConnectError(
                    f"invalid App Store Connect config {config_path}: {error}"
                ) from error
        elif not all(
            os.environ.get(name) for name in ("HARC_ASC_ISSUER_ID", "HARC_ASC_KEY_ID")
        ):
            raise AppStoreConnectError(
                "App Store Connect API is not configured. Create "
                f"{config_path} as documented in docs/operations/conductor-release-train.md"
            )

        def setting(environment: str, key: str, default: str | None = None) -> str:
            value = os.environ.get(environment, values.get(key, default))
            if not isinstance(value, str) or not value.strip():
                raise AppStoreConnectError(f"missing App Store Connect setting: {key}")
            return value.strip()

        key_id = setting("HARC_ASC_KEY_ID", "keyID")
        config = cls(
            issuer_id=setting("HARC_ASC_ISSUER_ID", "issuerID"),
            key_id=key_id,
            bundle_id=setting("HARC_ASC_BUNDLE_ID", "bundleID", EXPECTED_BUNDLE_ID),
            group_name=setting("HARC_ASC_GROUP_NAME", "internalGroup", EXPECTED_GROUP_NAME),
            team_id=setting("HARC_ASC_TEAM_ID", "teamID", EXPECTED_TEAM_ID),
        )
        config.validate()
        return config

    def validate(self) -> None:
        if self.bundle_id != EXPECTED_BUNDLE_ID:
            raise AppStoreConnectError(
                f"refusing unexpected App Store Connect bundle ID: {self.bundle_id}"
            )
        if self.group_name != EXPECTED_GROUP_NAME:
            raise AppStoreConnectError(
                f"refusing non-private TestFlight group: {self.group_name}"
            )
        if self.team_id != EXPECTED_TEAM_ID:
            raise AppStoreConnectError(
                f"refusing unexpected Apple team ID: {self.team_id}"
            )
        if self.keychain_service != DEFAULT_KEYCHAIN_SERVICE:
            raise AppStoreConnectError(
                f"refusing unexpected App Store Connect Keychain service: {self.keychain_service}"
            )
        _read_keychain_private_key(self.keychain_service, self.key_id)

    @contextlib.contextmanager
    def materialized_private_key(self) -> Iterator[Path]:
        private_key = _read_keychain_private_key(self.keychain_service, self.key_id)
        with tempfile.TemporaryDirectory(prefix="harc-asc-key-") as directory:
            os.chmod(directory, 0o700)
            path = Path(directory) / f"AuthKey_{self.key_id}.p8"
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(descriptor, "wb") as handle:
                handle.write(private_key)
                handle.flush()
                os.fsync(handle.fileno())
            yield path


class AppStoreConnectClient:
    def __init__(
        self,
        config: AppStoreConnectConfig,
        *,
        opener: Callable[..., Any] = urlopen,
        sleep: Callable[[float], None] = time.sleep,
    ) -> None:
        self.config = config
        self.opener = opener
        self.sleep = sleep

    def _token(self) -> str:
        now = int(time.time())
        header = {"alg": "ES256", "kid": self.config.key_id, "typ": "JWT"}
        payload = {
            "iss": self.config.issuer_id,
            "iat": now - 5,
            "exp": now + 600,
            "aud": "appstoreconnect-v1",
        }
        parts = [
            _b64url(json.dumps(header, separators=(",", ":")).encode()),
            _b64url(json.dumps(payload, separators=(",", ":")).encode()),
        ]
        signing_input = ".".join(parts).encode("ascii")
        with self.config.materialized_private_key() as private_key_path:
            result = subprocess.run(
                [
                    "openssl",
                    "dgst",
                    "-sha256",
                    "-sign",
                    str(private_key_path),
                ],
                input=signing_input,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
            )
        if result.returncode != 0:
            detail = result.stderr.decode(errors="replace").strip()
            raise AppStoreConnectError(
                f"could not sign App Store Connect JWT: {detail or 'openssl failed'}"
            )
        parts.append(_b64url(der_ecdsa_to_raw(result.stdout)))
        return ".".join(parts)

    def request(
        self,
        method: str,
        path: str,
        *,
        query: dict[str, str] | None = None,
        body: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        url = f"{API_BASE}{path}"
        if query:
            url += "?" + urlencode(query)
        encoded = None if body is None else json.dumps(body).encode()
        headers = {
            "Accept": "application/json",
            "Authorization": f"Bearer {self._token()}",
        }
        if encoded is not None:
            headers["Content-Type"] = "application/json"
        for attempt in range(5):
            request = Request(url, data=encoded, headers=headers, method=method)
            try:
                with self.opener(request, timeout=60) as response:
                    payload = response.read()
                    return json.loads(payload) if payload else {}
            except HTTPError as error:
                detail = error.read().decode(errors="replace")
                if error.code == 429 or 500 <= error.code <= 599:
                    if attempt < 4:
                        self.sleep(min(2**attempt, 8))
                        continue
                try:
                    parsed = json.loads(detail)
                    errors = parsed.get("errors", [])
                    message = "; ".join(
                        str(item.get("detail") or item.get("title") or item)
                        for item in errors
                    )
                except json.JSONDecodeError:
                    message = detail.strip()
                raise AppStoreConnectError(
                    f"App Store Connect {method} {path} failed ({error.code}): "
                    f"{message or error.reason}"
                ) from error
            except URLError as error:
                if attempt < 4:
                    self.sleep(min(2**attempt, 8))
                    continue
                raise AppStoreConnectError(
                    f"App Store Connect {method} {path} failed: {error.reason}"
                ) from error
        raise AppStoreConnectError("App Store Connect request retry limit reached")

    @staticmethod
    def _one(resources: list[dict[str, Any]], description: str) -> dict[str, Any]:
        if len(resources) != 1:
            raise AppStoreConnectError(
                f"expected exactly one {description}; found {len(resources)}"
            )
        return resources[0]

    def app(self) -> dict[str, Any]:
        response = self.request(
            "GET",
            "/v1/apps",
            query={"filter[bundleId]": self.config.bundle_id, "limit": "2"},
        )
        return self._one(response.get("data", []), f"app {self.config.bundle_id}")

    def internal_group(self, app_id: str) -> dict[str, Any]:
        response = self.request(
            "GET",
            "/v1/betaGroups",
            query={
                "filter[app]": app_id,
                "filter[name]": self.config.group_name,
                "filter[isInternalGroup]": "true",
                "limit": "2",
            },
        )
        group = self._one(
            response.get("data", []), f"internal group {self.config.group_name}"
        )
        attributes = group.get("attributes", {})
        if attributes.get("name") != self.config.group_name or not attributes.get(
            "isInternalGroup"
        ):
            raise AppStoreConnectError("App Store Connect returned the wrong beta group")
        return group

    def check(self) -> dict[str, str]:
        app = self.app()
        group = self.internal_group(app["id"])
        return {
            "appID": app["id"],
            "bundleID": self.config.bundle_id,
            "groupID": group["id"],
            "groupName": self.config.group_name,
            "keyID": self.config.key_id,
        }

    def find_build(self, app_id: str, version: str, build: str) -> dict[str, Any] | None:
        response = self.request(
            "GET",
            "/v1/builds",
            query={
                "filter[app]": app_id,
                "filter[version]": build,
                "filter[preReleaseVersion.version]": version,
                "filter[preReleaseVersion.platform]": "IOS",
                "fields[builds]": (
                    "version,uploadedDate,expirationDate,expired,processingState,"
                    "buildAudienceType,preReleaseVersion,betaGroups"
                ),
                "limit": "2",
            },
        )
        resources = response.get("data", [])
        if not resources:
            return None
        return self._one(resources, f"iOS build {version} ({build})")

    def wait_for_build(
        self,
        app_id: str,
        version: str,
        build: str,
        *,
        timeout_seconds: int,
        interval_seconds: int,
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout_seconds
        last_state = "not visible"
        while time.monotonic() < deadline:
            resource = self.find_build(app_id, version, build)
            if resource:
                attributes = resource.get("attributes", {})
                last_state = str(attributes.get("processingState", "unknown"))
                print(f"App Store Connect build state: {last_state}", flush=True)
                if last_state == "VALID":
                    if attributes.get("expired"):
                        raise AppStoreConnectError("processed TestFlight build is expired")
                    if attributes.get("buildAudienceType") != "INTERNAL_ONLY":
                        raise AppStoreConnectError(
                            "processed build is not restricted to internal TestFlight"
                        )
                    return resource
                if last_state in {"FAILED", "INVALID"}:
                    raise AppStoreConnectError(
                        f"App Store Connect rejected build {version} ({build}): {last_state}"
                    )
            self.sleep(interval_seconds)
        raise AppStoreConnectError(
            f"timed out waiting for build {version} ({build}); last state: {last_state}"
        )

    def beta_groups_for_build(self, build_id: str) -> list[dict[str, Any]]:
        response = self.request(
            "GET", f"/v1/builds/{build_id}/betaGroups", query={"limit": "200"}
        )
        return response.get("data", [])

    def add_build_to_group(self, build_id: str, group_id: str) -> None:
        existing = {item.get("id") for item in self.beta_groups_for_build(build_id)}
        if group_id not in existing:
            self.request(
                "POST",
                f"/v1/builds/{build_id}/relationships/betaGroups",
                body={"data": [{"type": "betaGroups", "id": group_id}]},
            )
        verified = {item.get("id") for item in self.beta_groups_for_build(build_id)}
        if group_id not in verified:
            raise AppStoreConnectError(
                "App Store Connect did not retain the requested beta-group relationship"
            )


def upload_archive(
    config: AppStoreConnectConfig,
    *,
    archive: Path,
    output_directory: Path,
) -> None:
    if not archive.is_dir():
        raise AppStoreConnectError(f"iOS archive is unavailable: {archive}")
    output_directory.mkdir(parents=True, exist_ok=True)
    options_path = output_directory / "ExportOptions-AppStoreConnect.plist"
    with options_path.open("wb") as handle:
        plistlib.dump(
            {
                "destination": "upload",
                "manageAppVersionAndBuildNumber": False,
                "method": "app-store-connect",
                "signingStyle": "automatic",
                "teamID": config.team_id,
                "testFlightInternalTestingOnly": True,
                "uploadSymbols": True,
            },
            handle,
        )
    print("==> Uploading the verified archive with App Store Connect API authentication")
    with config.materialized_private_key() as private_key_path:
        command = [
            "xcodebuild",
            "-exportArchive",
            "-archivePath",
            str(archive),
            "-exportPath",
            str(output_directory),
            "-exportOptionsPlist",
            str(options_path),
            "-allowProvisioningUpdates",
            "-authenticationKeyPath",
            str(private_key_path),
            "-authenticationKeyID",
            config.key_id,
            "-authenticationKeyIssuerID",
            config.issuer_id,
        ]
        result = subprocess.run(command, check=False)
    if result.returncode != 0:
        raise AppStoreConnectError("Xcode App Store Connect upload failed")
