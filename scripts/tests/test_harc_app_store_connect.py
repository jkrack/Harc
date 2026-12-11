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
    def config(self, root: Path):
        key = root / "AuthKey_TESTKEY123.p8"
        key.write_text("private-key-fixture")
        key.chmod(0o600)
        return MODULE.AppStoreConnectConfig(
            issuer_id="00000000-0000-0000-0000-000000000000",
            key_id="TESTKEY123",
            private_key_path=key,
        )

    def test_der_ecdsa_signature_becomes_fixed_width_jwt_signature(self):
        signature = bytes.fromhex("3006020101020102")
        raw = MODULE.der_ecdsa_to_raw(signature)
        self.assertEqual(len(raw), 64)
        self.assertEqual(raw[:32], b"\0" * 31 + b"\1")
        self.assertEqual(raw[32:], b"\0" * 31 + b"\2")

    def test_config_loads_from_local_file_without_private_key_contents(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / "AuthKey_TESTKEY123.p8"
            key.write_text("fixture")
            key.chmod(0o600)
            config_path = root / "app-store-connect.json"
            config_path.write_text(
                json.dumps(
                    {
                        "issuerID": "issuer",
                        "keyID": "TESTKEY123",
                        "privateKeyPath": str(key),
                    }
                )
            )
            with mock.patch.dict(
                os.environ, {"HARC_ASC_CONFIG": str(config_path)}, clear=False
            ):
                config = MODULE.AppStoreConnectConfig.load()
            self.assertEqual(config.key_id, "TESTKEY123")
            self.assertEqual(config.group_name, "James Only - Experimental")

    def test_config_rejects_private_key_with_broad_permissions(self):
        with tempfile.TemporaryDirectory() as directory:
            config = self.config(Path(directory))
            config.private_key_path.chmod(0o644)
            with self.assertRaisesRegex(MODULE.AppStoreConnectError, "must be 600"):
                config.validate()

    def test_config_refuses_expanding_private_testflight_audience(self):
        with tempfile.TemporaryDirectory() as directory:
            config = self.config(Path(directory))
            changed = MODULE.dataclasses.replace(config, group_name="External Beta")
            with self.assertRaisesRegex(MODULE.AppStoreConnectError, "non-private"):
                changed.validate()

    def test_check_requires_exact_app_and_internal_group(self):
        with tempfile.TemporaryDirectory() as directory:
            client = MODULE.AppStoreConnectClient(self.config(Path(directory)))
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
        with tempfile.TemporaryDirectory() as directory:
            client = MODULE.AppStoreConnectClient(self.config(Path(directory)))
            with mock.patch.object(
                client,
                "beta_groups_for_build",
                side_effect=[
                    [{"type": "betaGroups", "id": "group-1"}],
                    [{"type": "betaGroups", "id": "group-1"}],
                ],
            ), mock.patch.object(client, "request") as request:
                client.add_build_to_group("build-1", "group-1")
            request.assert_not_called()

    def test_group_assignment_posts_then_verifies(self):
        with tempfile.TemporaryDirectory() as directory:
            client = MODULE.AppStoreConnectClient(self.config(Path(directory)))
            with mock.patch.object(
                client,
                "beta_groups_for_build",
                side_effect=[[], [{"type": "betaGroups", "id": "group-1"}]],
            ), mock.patch.object(client, "request", return_value={}) as request:
                client.add_build_to_group("build-1", "group-1")
            request.assert_called_once_with(
                "POST",
                "/v1/builds/build-1/relationships/betaGroups",
                body={"data": [{"type": "betaGroups", "id": "group-1"}]},
            )

    def test_wait_for_build_requires_internal_only_audience(self):
        with tempfile.TemporaryDirectory() as directory:
            client = MODULE.AppStoreConnectClient(self.config(Path(directory)))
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
            config = self.config(root)
            archive = root / "Harc.xcarchive"
            archive.mkdir()
            output = root / "upload"
            completed = mock.Mock(returncode=0)
            with mock.patch.object(MODULE.subprocess, "run", return_value=completed) as run:
                MODULE.upload_archive(config, archive=archive, output_directory=output)
            with (output / "ExportOptions-AppStoreConnect.plist").open("rb") as handle:
                options = plistlib.load(handle)
            self.assertTrue(options["testFlightInternalTestingOnly"])
            self.assertFalse(options["manageAppVersionAndBuildNumber"])
            command = run.call_args.args[0]
            self.assertIn("-authenticationKeyPath", command)
            self.assertIn("-authenticationKeyID", command)
            self.assertIn("-authenticationKeyIssuerID", command)


if __name__ == "__main__":
    unittest.main()
