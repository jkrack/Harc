"""Exercise both Store signing blocks with synthetic plists and no signing tools."""
from datetime import datetime
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "preflight-harcmobile-app-store.sh"
TEAM = "FIXTURE123"
OTHER = "DIFFERENT1"
COMMIT = "a" * 40
STAGES = ("archived", "distribution")


class MobileSigningTeamTests(unittest.TestCase):
    def run_gate(self, stage, *, sealed=TEAM, signer=TEAM, entitlement=TEAM,
                 profile=TEAM, verified=True, commit=COMMIT):
        source = SCRIPT.read_text()
        helpers = source[source.index("pass() {"):source.index("PUBLIC_SUPPORT_URL=")]
        app = "APP" if stage == "archived" else "DISTRIBUTION_APP"
        binary = "APP_BINARY" if stage == "archived" else "DISTRIBUTION_BINARY"
        start = source.index(f'if codesign --verify --deep --strict "${app}"')
        block = source[start:source.index(f'{binary}=', start)]
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            info = {"HarcBuildSHA": commit}
            if sealed is not None:
                info["HarcSigningTeamIdentifier"] = sealed
            (root / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
            app_id = TEAM + ".com.harc.HarcMobile"
            (root / "entitlements").write_bytes(plistlib.dumps({
                "application-identifier": app_id,
                "com.apple.developer.default-data-protection": "NSFileProtectionComplete",
                "com.apple.developer.team-identifier": entitlement,
            }))
            (root / "embedded.mobileprovision").write_bytes(plistlib.dumps({
                "Entitlements": {"application-identifier": app_id, "get-task-allow": False},
                "TeamIdentifier": [profile], "UUID": "fixture",
                "ExpirationDate": datetime(2099, 1, 1),
            }))
            harness = r'''
set -u
FAILURES=0
EXPECTED_TEAM_ID="$1"
EXPECTED_SOURCE_COMMIT="$2"
export DEVELOPMENT_TEAM="$1"
codesign() {
  case "$1" in
    --verify) return "$VERIFY_STATUS" ;;
    -dvvv) printf 'Authority=Apple Distribution\nCDHash=abc\nTeamIdentifier=%s\n' "$SIGNER" ;;
    -d) cat "$4/entitlements" ;;
    *) return 1 ;;
  esac
}
security() { cat "$4"; }
''' + f'{app}="$PWD"\n' + helpers + block + '\nexit "$FAILURES"'
            return subprocess.run(["bash", "-c", harness, "fixture", TEAM, COMMIT], cwd=root,
                                  env={"PATH": "/usr/bin:/bin", "SIGNER": signer,
                                       "VERIFY_STATUS": "0" if verified else "1"},
                                  capture_output=True, text=True, timeout=10)

    def test_matching_team_passes(self):
        for stage in STAGES:
            with self.subTest(stage=stage):
                result = self.run_gate(stage)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_sealed_team_must_be_an_exact_string(self):
        for stage in STAGES:
            for value in (None, "", "$(DEVELOPMENT_TEAM)", "SHORT", TEAM + "\n",
                          {TEAM: True}, OTHER):
                with self.subTest(stage=stage, value=value):
                    result = self.run_gate(stage, sealed=value)
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn(f"OPEN  {stage} sealed signing team", result.stdout)

    def test_sealed_source_must_still_match_checkout(self):
        for stage in STAGES:
            for commit in ("b" * 40, COMMIT + "\n", {COMMIT: True}):
                with self.subTest(stage=stage, commit=commit):
                    result = self.run_gate(stage, commit=commit)
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn(f"OPEN  {stage} source commit", result.stdout)

    def test_plist_cannot_replace_signature_or_expected_team(self):
        for stage in STAGES:
            for changes in (dict(verified=False), dict(signer=OTHER), dict(entitlement=OTHER),
                            dict(profile=OTHER), dict(signer=""), dict(entitlement=""),
                            dict(profile=""), dict(entitlement={TEAM: True}), dict(profile=TEAM + "\n"),
                            dict(sealed=OTHER, signer=OTHER, entitlement=OTHER, profile=OTHER)):
                with self.subTest(stage=stage, changes=changes):
                    result = self.run_gate(stage, **changes)
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertIn(f"OPEN  {stage}", result.stdout)
