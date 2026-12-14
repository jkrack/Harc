import contextlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[1] / "conductor-release.py"
SPEC = importlib.util.spec_from_file_location("conductor_release", SCRIPT)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class ConductorReleaseTests(unittest.TestCase):
    def make_repo(self, root: Path) -> Path:
        repo = root / "repo"
        (repo / "Sources/HarcCore").mkdir(parents=True)
        (repo / "project.yml").write_text(
            'settings:\n  base:\n    MARKETING_VERSION: "1.2.3"\n'
            '    CURRENT_PROJECT_VERSION: "42"\n'
        )
        (repo / "Sources/HarcCore/Version.swift").write_text(
            'public static let fallbackVersion = "1.2.3"\n'
        )
        return repo

    def controller(self, root: Path):
        repo = self.make_repo(root)
        release = root / "release"
        release.mkdir()
        environment = {
            "HARC_RELEASE_REPO_ROOT": str(repo),
            "HARC_RELEASE_ROOT": str(release),
            "CONDUCTOR_DEFAULT_BRANCH": "main",
        }
        with mock.patch.dict(os.environ, environment, clear=False), mock.patch.object(
            MODULE, "captured", return_value="a" * 40
        ):
            return MODULE.ReleaseController()

    def test_candidate_identity_and_path_are_source_bound(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            self.assertEqual(controller.version, "1.2.3")
            self.assertEqual(controller.build, "42")
            self.assertEqual(
                controller.candidate.name, "Harc-1.2.3-42-aaaaaaaaaaaa"
            )

    def test_manifest_refuses_another_source(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            controller.candidate.mkdir()
            controller.manifest.write_text(
                json.dumps(
                    {
                        "version": "1.2.3",
                        "build": "42",
                        "sourceSHA": "b" * 40,
                    }
                )
            )
            with self.assertRaises(MODULE.ReleaseError):
                controller._write_manifest("source-gate")

    def test_manifest_records_artifact_without_losing_prior_stage(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            controller._write_manifest("source-gate")
            controller._write_manifest(
                "mac-candidate-built", {"macDMG": {"sha256": "abc"}}
            )
            data = json.loads(controller.manifest.read_text())
            self.assertEqual(set(data["stages"]), {"source-gate", "mac-candidate-built"})
            self.assertEqual(data["artifacts"]["macDMG"]["sha256"], "abc")

    def test_sha256_streams_artifact_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            artifact = Path(directory) / "candidate.dmg"
            artifact.write_bytes(b"exact-release-bytes")
            self.assertEqual(
                MODULE.sha256(artifact),
                "aa0ea7dbe08ad5147e7364d1cf0e4ff3283502a169398204752fc698cb4818e7",
            )

    def test_main_ci_uses_newest_exact_source_run(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            runs = [
                {
                    "headSha": controller.source_sha,
                    "createdAt": "2026-12-10T01:00:00Z",
                    "status": "completed",
                    "conclusion": "success",
                },
                {
                    "headSha": controller.source_sha,
                    "createdAt": "2026-12-10T02:00:00Z",
                    "status": "queued",
                    "conclusion": "",
                },
                {
                    "headSha": "b" * 40,
                    "createdAt": "2026-12-10T03:00:00Z",
                    "status": "completed",
                    "conclusion": "success",
                },
            ]
            with mock.patch.object(MODULE, "captured", return_value=json.dumps(runs)):
                selected = controller._latest_ci()
            self.assertEqual(selected["status"], "queued")

    def test_build_release_limits_external_output_roots(self):
        source = (SCRIPT.parent / "build-release.sh").read_text()
        self.assertIn("/Volumes/MacMiniSDD/HarcBuilds/*", source)
        self.assertIn("HARC_RELEASE_DERIVED", source)
        self.assertIn("resolve(strict=False)", source)

    def test_build_release_rejects_traversal_before_build(self):
        environment = dict(
            os.environ,
            HARC_RELEASE_DERIVED="build/release-derived",
            HARC_RELEASE_DIST="/Volumes/MacMiniSDD/HarcBuilds/../../private/tmp/escape",
        )
        result = subprocess.run(
            ["bash", str(SCRIPT.parent / "build-release.sh")],
            cwd=SCRIPT.parents[1],
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must resolve below", result.stderr)

    def prepare_ios_manifest(self, controller, *, api_state=None):
        archive = (
            controller.candidate
            / "ios"
            / f"HarcMobile-{controller.version}-{controller.build}.xcarchive"
        )
        archive.mkdir(parents=True)
        info = archive / "Info.plist"
        info.write_bytes(b"archive-identity")
        artifacts = {
            "iosArchive": {
                "path": str(archive),
                "infoPlistSHA256": MODULE.sha256(info),
                "state": "archived-not-uploaded",
            }
        }
        if api_state:
            artifacts["appStoreConnect"] = {"state": api_state}
        controller.manifest.write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "version": controller.version,
                    "build": controller.build,
                    "sourceSHA": controller.source_sha,
                    "defaultBranch": "main",
                    "candidateDirectory": str(controller.candidate),
                    "stages": {"ios-candidate-archived": {}},
                    "artifacts": artifacts,
                }
            )
        )
        return archive

    def test_archive_ios_uses_api_key_for_automatic_provisioning(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            controller = self.controller(root)
            private_key = root / "AuthKey_TESTKEY.p8"
            commands = []

            @contextlib.contextmanager
            def materialized_private_key():
                private_key.write_text("private-key-fixture")
                try:
                    yield private_key
                finally:
                    private_key.unlink(missing_ok=True)

            config = mock.Mock(
                key_id="TESTKEY",
                issuer_id="issuer-id",
                team_id="63TNU5M7P4",
            )
            config.materialized_private_key.side_effect = materialized_private_key

            def capture_run(command, **_kwargs):
                commands.append(command)
                if command[0] == "xcodebuild":
                    self.assertTrue(private_key.is_file())
                    archive = Path(command[command.index("-archivePath") + 1])
                    archive.mkdir(parents=True)
                    (archive / "Info.plist").write_bytes(b"archive-identity")
                return mock.Mock(returncode=0)

            with mock.patch.object(controller, "common_gate"), mock.patch.object(
                controller, "generate_project"
            ), mock.patch.object(MODULE, "run", side_effect=capture_run), mock.patch.object(
                MODULE.AppStoreConnectConfig, "load", return_value=config
            ):
                result = controller.archive_ios()

            self.assertEqual(result, 0)
            archive_command = next(
                command for command in commands if command[0] == "xcodebuild"
            )
            self.assertIn("-allowProvisioningUpdates", archive_command)
            self.assertIn("-authenticationKeyPath", archive_command)
            self.assertIn("-authenticationKeyID", archive_command)
            self.assertIn("-authenticationKeyIssuerID", archive_command)
            self.assertIn("CODE_SIGN_STYLE=Automatic", archive_command)
            self.assertIn("DEVELOPMENT_TEAM=63TNU5M7P4", archive_command)
            self.assertFalse(private_key.exists())

    def test_publish_testflight_records_and_verifies_private_group(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            archive = self.prepare_ios_manifest(controller)
            api = mock.Mock()
            api.check.return_value = {
                "appID": "app-1",
                "bundleID": "com.harc.HarcMobile",
                "groupID": "group-1",
                "groupName": "James Only - Experimental",
                "keyID": "KEY",
            }
            api.find_build.return_value = None
            api.wait_for_build.return_value = {
                "id": "build-1",
                "attributes": {
                    "processingState": "VALID",
                    "buildAudienceType": "INTERNAL_ONLY",
                },
            }
            with mock.patch.object(controller, "common_gate"), mock.patch.object(
                MODULE, "require_tool"
            ), mock.patch.object(MODULE, "run"), mock.patch.object(
                MODULE.AppStoreConnectConfig, "load", return_value=mock.Mock()
            ), mock.patch.object(
                MODULE, "AppStoreConnectClient", return_value=api
            ), mock.patch.object(MODULE, "upload_archive") as upload:
                result = controller.publish_testflight()
            self.assertEqual(result, 0)
            upload.assert_called_once()
            self.assertEqual(upload.call_args.kwargs["archive"], archive)
            api.add_build_to_group.assert_called_once_with("build-1", "group-1")
            manifest = json.loads(controller.manifest.read_text())
            self.assertEqual(
                manifest["artifacts"]["iosArchive"]["state"],
                "uploaded-private-testing",
            )
            self.assertEqual(
                manifest["artifacts"]["appStoreConnect"]["state"],
                "private-group-verified",
            )

    def test_publish_testflight_resume_never_duplicates_recorded_upload(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            self.prepare_ios_manifest(
                controller, api_state="upload-submitted-processing"
            )
            api = mock.Mock()
            api.check.return_value = {
                "appID": "app-1",
                "bundleID": "com.harc.HarcMobile",
                "groupID": "group-1",
                "groupName": "James Only - Experimental",
                "keyID": "KEY",
            }
            api.find_build.return_value = None
            api.wait_for_build.return_value = {
                "id": "build-1",
                "attributes": {
                    "processingState": "VALID",
                    "buildAudienceType": "INTERNAL_ONLY",
                },
            }
            with mock.patch.object(controller, "common_gate"), mock.patch.object(
                MODULE, "require_tool"
            ), mock.patch.object(MODULE, "run"), mock.patch.object(
                MODULE.AppStoreConnectConfig, "load", return_value=mock.Mock()
            ), mock.patch.object(
                MODULE, "AppStoreConnectClient", return_value=api
            ), mock.patch.object(MODULE, "upload_archive") as upload:
                controller.publish_testflight()
            upload.assert_not_called()
            api.wait_for_build.assert_called_once()

    def test_publish_testflight_refuses_unreceipted_existing_build(self):
        with tempfile.TemporaryDirectory() as directory:
            controller = self.controller(Path(directory))
            self.prepare_ios_manifest(controller, api_state="api-verified")
            api = mock.Mock()
            api.check.return_value = {
                "appID": "app-1",
                "bundleID": "com.harc.HarcMobile",
                "groupID": "group-1",
                "groupName": "James Only - Experimental",
                "keyID": "KEY",
            }
            api.find_build.return_value = {
                "id": "unrelated-build",
                "attributes": {
                    "processingState": "VALID",
                    "buildAudienceType": "INTERNAL_ONLY",
                },
            }
            with mock.patch.object(controller, "common_gate"), mock.patch.object(
                MODULE, "require_tool"
            ), mock.patch.object(MODULE, "run"), mock.patch.object(
                MODULE.AppStoreConnectConfig, "load", return_value=mock.Mock()
            ), mock.patch.object(
                MODULE, "AppStoreConnectClient", return_value=api
            ), mock.patch.object(MODULE, "upload_archive") as upload:
                with self.assertRaisesRegex(
                    MODULE.ReleaseError, "has no successful upload receipt"
                ):
                    controller.publish_testflight()
            upload.assert_not_called()
            api.wait_for_build.assert_not_called()


if __name__ == "__main__":
    unittest.main()
