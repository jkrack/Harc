import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/preflight-harcmobile-app-store.sh"

SCOPES = ("source", "archive", "distribution")
COLLECTED = "NSPrivacyCollectedDataTypes"
TYPE = "NSPrivacyCollectedDataType"
LINKED = TYPE + "Linked"
TRACKING = TYPE + "Tracking"
PURPOSES = TYPE + "Purposes"
REFERENCE = Path("HarcMobileAppTests/ExpectedCollectedDataTypes.json")


def sample():
    # Invented identifiers exercise the schema without proposing disclosures.
    return {TYPE: TYPE + "Fixture", LINKED: True, TRACKING: False,
            PURPOSES: [TYPE + "PurposeFixture"]}


class MobilePrivacyManifestTests(unittest.TestCase):
    def run_gate(self, manifest, scope="source", expected=None, original=None):
        source = SCRIPT.read_text()
        helpers = source[source.index("require_mobile_privacy_manifest() {"):source.index("require_nonempty() {")]
        location = {"source": "$REPO_ROOT/HarcMobileApp", "archive": "$APP",
                    "distribution": "$DISTRIBUTION_APP"}[scope]
        # Exercise each production call site, without running signing or device checks.
        prefix = f'require_mobile_privacy_manifest "{location}/PrivacyInfo.xcprivacy"'
        gate, = [line for line in source.splitlines() if line.strip().startswith(prefix)]
        with tempfile.TemporaryDirectory(prefix="harc-privacy-fixture-") as scratch:
            root = Path(scratch)
            (root / "scripts").symlink_to(ROOT / "scripts")
            (root / REFERENCE).parent.mkdir()
            (root / REFERENCE).write_text((ROOT / REFERENCE).read_text() if expected is None
                                          else json.dumps(expected))
            (root / "HarcMobileApp").mkdir()
            if isinstance(manifest, bytes):
                source_bytes = package_bytes = manifest
            else:
                source_bytes = plistlib.dumps(manifest if original is None else original)
                package_bytes = plistlib.dumps(manifest, fmt=plistlib.FMT_BINARY)
            (root / "HarcMobileApp/PrivacyInfo.xcprivacy").write_bytes(source_bytes)
            app = root / scope
            app.mkdir()
            (app / "PrivacyInfo.xcprivacy").write_bytes(package_bytes)
            harness = ("set -u\nFAILURES=0\npass() { :; }\n"
                       'fail() { echo "$*" >&2; FAILURES=$((FAILURES + 1)); }\n'
                       + helpers + gate + '\nexit "$FAILURES"\n')
            return subprocess.run(["bash", "-c", harness], capture_output=True, text=True, timeout=15,
                                  env=dict(os.environ, REPO_ROOT=str(root), APP=str(app),
                                           DISTRIBUTION_APP=str(app)))

    def valid_manifest(self):
        return plistlib.loads((ROOT / "HarcMobileApp/PrivacyInfo.xcprivacy").read_bytes())

    def test_matching_nonempty_reference_passes(self):
        manifest = self.valid_manifest()
        second = {**sample(), TYPE: TYPE + "SecondFixture", LINKED: False,
                  PURPOSES: sample()[PURPOSES] + [TYPE + "PurposeSecondFixture"]}
        for entries in ([sample()], [sample(), second]):
            manifest[COLLECTED] = entries
            for scope in SCOPES:
                with self.subTest(scope=scope, count=len(entries)):
                    result = self.run_gate(manifest, scope, expected=entries)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_unreviewed_addition_rejected_at_each_stage(self):
        manifest = {**self.valid_manifest(), COLLECTED: [sample()]}
        for scope in SCOPES:
            with self.subTest(scope=scope):
                result = self.run_gate(manifest, scope, expected=[])
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("differs from Expected", result.stderr)

    def test_invalid_xml_cannot_hide_a_declaration(self):
        xml = plistlib.dumps({**self.valid_manifest(), COLLECTED: []})
        for invalid in (
            xml.replace(b"<array/>", b"<array><bogus/></array>"),
            xml.replace(b"<key>NSPrivacyTracking</key>",
                        b"<key>NSPrivacyTracking</key><true/><key>NSPrivacyTracking</key>"),
        ):
            for scope in SCOPES:
                with self.subTest(scope=scope):
                    result = self.run_gate(invalid, scope, expected=[])
                    self.assertNotEqual(result.returncode, 0)

    def test_drift_from_reference_or_source_fails(self):
        good = {**self.valid_manifest(), COLLECTED: [sample()]}
        for entries in ([], [{**sample(), LINKED: False}],
                        [{**sample(), PURPOSES: [TYPE + "PurposeOtherFixture"]}]):
            changed = {**good, COLLECTED: entries}
            for scope in SCOPES:
                with self.subTest(scope=scope, entries=entries):
                    result = self.run_gate(changed, scope, expected=[sample()])
                    self.assertIn("differs from Expected", result.stderr)
                    self.assertNotEqual(result.returncode, 0)
                    if scope != "source":
                        result = self.run_gate(good, scope, expected=[sample()], original=changed)
                        self.assertIn("differs from source", result.stderr)
                        self.assertNotEqual(result.returncode, 0)

    def test_matching_invalid_lists_still_fail(self):
        invalid = [[{k: v for k, v in sample().items() if k != key}] for key in sample()]
        invalid += [[{**sample(), key: value}] for key, value in (
            ("extra", False), (TYPE, ""), (TYPE, 1), (TYPE, " "), (LINKED, 1), (LINKED, "true"),
            (TRACKING, True), (TRACKING, 0), (PURPOSES, "fixture"), (PURPOSES, []),
            (PURPOSES, [" "]), (PURPOSES, [1]), (PURPOSES, sample()[PURPOSES] * 2))]
        for entries in [*invalid, [sample(), sample()], ["bad"], {}]:
            with self.subTest(entries=entries):
                manifest = {**self.valid_manifest(), COLLECTED: entries}
                result = self.run_gate(manifest, expected=entries)
                self.assertNotEqual(result.returncode, 0)

    def test_numeric_booleans_rejected_even_against_valid_reference(self):
        for key, number in ((LINKED, 1), (TRACKING, 0)):
            for scope in SCOPES:
                with self.subTest(scope=scope, key=key):
                    manifest = {**self.valid_manifest(), COLLECTED: [{**sample(), key: number}]}
                    result = self.run_gate(manifest, scope, expected=[sample()])
                    self.assertNotEqual(result.returncode, 0)

    def test_store_hold_is_visible_without_blocking_local_checks(self):
        source = SCRIPT.read_text()
        identity = source[source.index('MOBILE_IDENTITY="$('):source.index('require_nonempty "$EXPECTED_VERSION"')]
        summary = source[source.index('if [[ "$FAILURES" -eq 0 ]]'):]
        project = (ROOT / "project.yml").read_text()
        version, build = subprocess.check_output(
            ["python3", "-B", ROOT / "scripts/harc_release_identity.py", "ios", ROOT], text=True).split()
        for channel in ("store", "preparation", f"private-testflight-{version}-{build}"):
            with self.subTest(channel=channel), tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                (root / "scripts").symlink_to(ROOT / "scripts")
                (root / "project.yml").write_text(re.sub(
                    r'HARC_MOBILE_DISTRIBUTION: ".*"', f'HARC_MOBILE_DISTRIBUTION: "{channel}"', project))
                for failures, report in [(0, 0), (1, 0), (1, 1)]:
                    result = subprocess.run(
                        ["bash", "-eu", "-c", identity + summary], capture_output=True, text=True,
                        env=dict(os.environ, REPO_ROOT=str(root), FAILURES=str(failures), REPORT_ONLY=str(report)))
                    self.assertEqual(result.returncode, 0 if report else failures, result.stderr)
                    self.assertEqual("HOLD  Do not submit" in result.stdout, channel == "store")
                    if channel == "store":
                        self.assertIn("retained relay metadata", result.stdout)

    def test_valid_manifest_and_optional_empty_domains_pass(self):
        manifest = self.valid_manifest()
        for with_domains in (False, True):
            if with_domains:
                manifest["NSPrivacyTrackingDomains"] = []
            for scope in SCOPES:
                with self.subTest(scope=scope, with_domains=with_domains):
                    result = self.run_gate(manifest, scope)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_privacy_declaration_types_cannot_impersonate_safe_values(self):
        for key, value in [("NSPrivacyTracking", "false"), ("NSPrivacyCollectedDataTypes", "0"),
                           ("NSPrivacyTrackingDomains", "0")]:
            with self.subTest(key=key):
                manifest = self.valid_manifest()
                manifest[key] = value
                for scope in SCOPES:
                    result = self.run_gate(manifest, scope)
                    self.assertNotEqual(result.returncode, 0, f"malformed {scope} declaration passed: {key}")

    def test_missing_unsafe_and_malformed_values_are_rejected(self):
        mutations = [
            lambda m: m.pop("NSPrivacyTracking"),
            lambda m: m.update(NSPrivacyTracking=True),
            lambda m: m.update(NSPrivacyTracking=0),
            lambda m: m.pop("NSPrivacyCollectedDataTypes"),
            lambda m: m.update(NSPrivacyCollectedDataTypes=[{}]),
            lambda m: m.update(NSPrivacyTrackingDomains=["tracker.invalid"]),
            lambda m: m.update(NSPrivacyTrackingDomains={}),
            lambda m: m.update(NSPrivacyAccessedAPITypes="2"),
            lambda m: m["NSPrivacyAccessedAPITypes"][0].update(NSPrivacyAccessedAPITypeReasons="1"),
            lambda m: m["NSPrivacyAccessedAPITypes"][0].update(NSPrivacyAccessedAPITypeReasons=["wrong"]),
            lambda m: m["NSPrivacyAccessedAPITypes"].append(m["NSPrivacyAccessedAPITypes"][0]),
        ]
        for index, mutate in enumerate(mutations):
            for scope in SCOPES:
                with self.subTest(mutation=index, scope=scope):
                    manifest = self.valid_manifest()
                    mutate(manifest)
                    result = self.run_gate(manifest, scope)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

if __name__ == "__main__":
    unittest.main()
