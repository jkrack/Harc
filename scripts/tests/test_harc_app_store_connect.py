import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[1] / "harc_app_store_connect.py"
sys.path.insert(0, str(SCRIPT.parent))
import harc_app_store_connect as MODULE


class AppStoreConnectTests(unittest.TestCase):
    private_key = b"-----BEGIN PRIVATE KEY-----\nfixture\n-----END PRIVATE KEY-----\n"

    def config(self):
        return MODULE.AppStoreConnectConfig(
            issuer_id="00000000-0000-0000-0000-000000000000",
            key_id="TESTKEY123",
        )

    def test_der_ecdsa_signature_becomes_fixed_width_jwt_signature(self):
        signature = bytes.fromhex("3006020101020102")
        raw = MODULE.der_ecdsa_to_raw(signature)
        self.assertEqual(len(raw), 64)
        self.assertEqual(raw[:32], b"\0" * 31 + b"\1")
        self.assertEqual(raw[32:], b"\0" * 31 + b"\2")

    def test_keychain_secret_is_sent_over_stdin_not_process_arguments(self):
        completed = mock.Mock(returncode=0, stdout=b"", stderr=b"")
        with mock.patch.object(
            MODULE.subprocess, "run", return_value=completed
        ) as run:
            MODULE._store_keychain_private_key(
                MODULE.DEFAULT_KEYCHAIN_SERVICE, "TESTKEY123", self.private_key
            )
        command = run.call_args.args[0]
        self.assertEqual(command[:2], [MODULE.XCRUN_TOOL, "swift"])
        self.assertEqual(command[-2:], [MODULE.DEFAULT_KEYCHAIN_SERVICE, "TESTKEY123"])
        self.assertNotIn(self.private_key.decode(), " ".join(command))
        encoded = MODULE.base64.b64encode(self.private_key.strip() + b"\n")
        self.assertEqual(run.call_args.kwargs["input"], encoded)
        self.assertTrue(run.call_args.kwargs["start_new_session"])

    def test_keychain_secret_is_decoded_and_validated(self):
        completed = mock.Mock(
            returncode=0,
            stdout=MODULE.base64.b64encode(self.private_key) + b"\n",
            stderr=b"",
        )
        with mock.patch.object(MODULE.subprocess, "run", return_value=completed):
            restored = MODULE._read_keychain_private_key(
                MODULE.DEFAULT_KEYCHAIN_SERVICE, "TESTKEY123"
            )
        self.assertEqual(restored, self.private_key)

    def test_config_loads_from_local_file_without_private_key_contents(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config_path = root / "app-store-connect.json"
            config_path.write_text(
                json.dumps(
                    {
                        "issuerID": "issuer",
                        "keyID": "TESTKEY123",
                    }
                )
            )
            with mock.patch.dict(
                os.environ, {"HARC_ASC_CONFIG": str(config_path)}, clear=False
            ), mock.patch.object(
                MODULE, "_read_keychain_private_key", return_value=self.private_key
            ) as read_key:
                config = MODULE.AppStoreConnectConfig.load()
            self.assertEqual(config.key_id, "TESTKEY123")
            self.assertEqual(config.group_name, "James Only - Experimental")
            read_key.assert_called_once_with(
                MODULE.DEFAULT_KEYCHAIN_SERVICE, "TESTKEY123"
            )

    def test_config_rejects_unexpected_keychain_service(self):
        config = MODULE.dataclasses.replace(
            self.config(), keychain_service="unexpected.service"
        )
        with self.assertRaisesRegex(MODULE.AppStoreConnectError, "unexpected.*service"):
            config.validate()

    def test_installer_stores_keychain_secret_and_only_nonsecret_ids_on_disk(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / "AuthKey_TESTKEY123.p8"
            key.write_bytes(self.private_key)
            config_path = root / "configuration" / "app-store-connect.json"
            with mock.patch.dict(
                os.environ, {"HARC_ASC_CONFIG": str(config_path)}, clear=False
            ), mock.patch.object(MODULE, "_store_keychain_private_key") as store, mock.patch.object(
                MODULE, "_read_keychain_private_key", return_value=self.private_key
            ):
                written = MODULE.install_keychain_configuration(
                    issuer_id="issuer", key_id="TESTKEY123", private_key_path=key
                )
            self.assertEqual(written, config_path)
            store.assert_called_once_with(
                MODULE.DEFAULT_KEYCHAIN_SERVICE, "TESTKEY123", self.private_key
            )
            self.assertEqual(
                json.loads(config_path.read_text()),
                {"issuerID": "issuer", "keyID": "TESTKEY123"},
            )
            self.assertEqual(config_path.stat().st_mode & 0o777, 0o600)

    def test_config_refuses_expanding_private_testflight_audience(self):
        changed = MODULE.dataclasses.replace(self.config(), group_name="External Beta")
        with self.assertRaisesRegex(MODULE.AppStoreConnectError, "non-private"):
            changed.validate()

    def test_check_requires_exact_app_and_internal_group(self):
        with tempfile.TemporaryDirectory():
            client = MODULE.AppStoreConnectClient(self.config())
            responses = [
                {
                    "data": [
                        {
                            "type": "apps",
                            "id": "app-1",
                            "attributes": {"bundleId": "com.harc.HarcMobile"},
                        }
                    ]
                },
                {
                    "data": [
                        {
                            "type": "betaGroups",
                            "id": "group-1",
                            "attributes": {
                                "name": "James Only - Experimental",
                                "isInternalGroup": True,
                            },
                        }
                    ]
                },
            ]
            with mock.patch.object(client, "request", side_effect=responses):
                result = client.check()
            self.assertEqual(result["appID"], "app-1")
            self.assertEqual(result["groupID"], "group-1")

    def test_existing_group_assignment_is_idempotent(self):
        with tempfile.TemporaryDirectory():
            client = MODULE.AppStoreConnectClient(self.config())
            with mock.patch.object(
                client,
                "builds_for_beta_group",
                side_effect=[
                    [{"type": "builds", "id": "build-1"}],
                    [{"type": "builds", "id": "build-1"}],
                ],
            ), mock.patch.object(client, "request") as request:
                client.add_build_to_group("build-1", "group-1")
            request.assert_not_called()

    def test_group_assignment_posts_then_verifies(self):
        with tempfile.TemporaryDirectory():
            client = MODULE.AppStoreConnectClient(self.config())
            with mock.patch.object(
                client,
                "builds_for_beta_group",
                side_effect=[[], [{"type": "builds", "id": "build-1"}]],
            ), mock.patch.object(client, "request", return_value={}) as request:
                client.add_build_to_group("build-1", "group-1")
            request.assert_called_once_with(
                "POST",
                "/v1/builds/build-1/relationships/betaGroups",
                body={"data": [{"type": "betaGroups", "id": "group-1"}]},
            )

    def test_group_membership_reads_supported_group_builds_endpoint(self):
        with tempfile.TemporaryDirectory():
            client = MODULE.AppStoreConnectClient(self.config())
            with mock.patch.object(
                client,
                "request",
                return_value={"data": [{"type": "builds", "id": "build-1"}]},
            ) as request:
                result = client.builds_for_beta_group("group-1")
            self.assertEqual(result[0]["id"], "build-1")
            request.assert_called_once_with(
                "GET", "/v1/betaGroups/group-1/builds", query={"limit": "200"}
            )

    def test_wait_for_build_requires_internal_only_audience(self):
        with tempfile.TemporaryDirectory():
            client = MODULE.AppStoreConnectClient(self.config())
            resource = {
                "id": "build-1",
                "attributes": {
                    "processingState": "VALID",
                    "expired": False,
                    "buildAudienceType": "APP_STORE_ELIGIBLE",
                },
            }
            with mock.patch.object(client, "find_build", return_value=resource):
                with self.assertRaisesRegex(
                    MODULE.AppStoreConnectError, "not restricted to internal"
                ):
                    client.wait_for_build(
                        "app-1", "1.2.3", "42", timeout_seconds=5, interval_seconds=1
                    )

    def test_upload_archive_uses_api_key_and_internal_only_export(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = self.config()
            archive = root / "Harc.xcarchive"
            archive.mkdir()
            output = root / "upload"
            completed = mock.Mock(returncode=0)
            materialized_path = None

            def capture_run(command, **_kwargs):
                nonlocal materialized_path
                materialized_path = Path(command[command.index("-authenticationKeyPath") + 1])
                self.assertTrue(materialized_path.is_file())
                self.assertEqual(materialized_path.stat().st_mode & 0o777, 0o600)
                return completed

            with mock.patch.object(
                MODULE, "_read_keychain_private_key", return_value=self.private_key
            ), mock.patch.object(MODULE.subprocess, "run", side_effect=capture_run) as run:
                MODULE.upload_archive(config, archive=archive, output_directory=output)
            with (output / "ExportOptions-AppStoreConnect.plist").open("rb") as handle:
                options = plistlib.load(handle)
            self.assertTrue(options["testFlightInternalTestingOnly"])
            self.assertFalse(options["manageAppVersionAndBuildNumber"])
            command = run.call_args.args[0]
            self.assertIn("-authenticationKeyPath", command)
            self.assertIn("-authenticationKeyID", command)
            self.assertIn("-authenticationKeyIssuerID", command)
            self.assertIsNotNone(materialized_path)
            self.assertFalse(materialized_path.exists())


if __name__ == "__main__":
    unittest.main()
