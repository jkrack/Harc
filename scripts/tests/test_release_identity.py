"""Exercise the version selectors used for packaging, without building or signing."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PROJECT = (ROOT / "project.yml").read_text()
PREFLIGHT = (ROOT / "scripts/preflight-harcmobile-app-store.sh").read_text()


class ReleaseIdentityTests(unittest.TestCase):
    def test_all_mobile_products_use_the_mobile_pair(self):
        for target in ("HarcMobile", "HarcMobileWidgets", "HarcMobileSpikes"):
            with self.subTest(target=target):
                block = PROJECT.split(f"\n  {target}:\n", 1)[1].split("\n\n", 1)[0]
                self.assertIn('MARKETING_VERSION: "$(HARC_MOBILE_MARKETING_VERSION)"', block)
                self.assertIn('CURRENT_PROJECT_VERSION: "$(HARC_MOBILE_BUILD)"', block)
                self.assertIn('CFBundleShortVersionString: "$(MARKETING_VERSION)"', block)
                self.assertIn('CFBundleVersion: "$(CURRENT_PROJECT_VERSION)"', block)
                self.assertIn('HarcBuildSHA: "$(HARC_BUILD_SHA)"', block)

    def test_checked_in_widget_plist_uses_build_settings(self):
        info = plistlib.loads((ROOT / "HarcMobileWidgets/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "$(MARKETING_VERSION)")
        self.assertEqual(info["CFBundleVersion"], "$(CURRENT_PROJECT_VERSION)")
        self.assertEqual(info["HarcBuildSHA"], "$(HARC_BUILD_SHA)")

    def test_mac_packager_does_not_collect_target_overrides(self):
        source = (ROOT / "scripts/build-release.sh").read_text()
        extraction = source[source.index('MAC_VERSION="$('):source.index('SOURCE_SHA="$(git')]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "scripts").symlink_to(ROOT / "scripts")
            (root / "project.yml").write_text(
                'settings:\n  base:\n    MARKETING_VERSION: "7.3.1"\n    CURRENT_PROJECT_VERSION: "31"\n'
                '    HARC_MOBILE_MARKETING_VERSION: "2.5"\n    HARC_MOBILE_BUILD: "93"\n'
                '    HARC_MOBILE_DISTRIBUTION: "store"\ntargets:\n  HarcMobile:\n'
                '    settings:\n      base:\n        MARKETING_VERSION: "$(HARC_MOBILE_MARKETING_VERSION)"\n')
            result = subprocess.run(["bash", "-ec", extraction + 'echo "$VERSION $BUILD"'], cwd=root,
                                    capture_output=True, text=True, check=True)
            self.assertEqual(result.stdout, "7.3.1 31\n")
            mobile = PREFLIGHT[PREFLIGHT.index('MOBILE_IDENTITY="$('):
                               PREFLIGHT.index('require_nonempty "$EXPECTED_VERSION"')]
            result = subprocess.run(["bash", "-ec", mobile + 'echo "$EXPECTED_VERSION $EXPECTED_BUILD"'],
                                    env=dict(os.environ, REPO_ROOT=str(root)), capture_output=True,
                                    text=True, check=True)
            self.assertEqual(result.stdout, "2.5 93\n")

    def test_private_distribution_cannot_be_overridden(self):
        with tempfile.TemporaryDirectory() as directory:
            source = PROJECT.replace('      ONLY_ACTIVE_ARCH: NO',
                                     '      ONLY_ACTIVE_ARCH: NO\n      HARC_MOBILE_DISTRIBUTION: "store"')
            (Path(directory) / "project.yml").write_text(source)
            result = subprocess.run(["python3", "-B", str(ROOT / "scripts/harc_release_identity.py"),
                                     "ios", directory], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)


    def test_archive_and_export_check_the_embedded_widget(self):
        self.assertIn('require_widget_identity "$APP"', PREFLIGHT)
        self.assertIn('require_widget_identity "$DISTRIBUTION_APP"', PREFLIGHT)

    def test_widget_must_match_app_identity(self):
        helpers = PREFLIGHT[PREFLIGHT.index("require_equal() {"):PREFLIGHT.index("# Keep source,")]
        widget = PREFLIGHT[PREFLIGHT.index("require_widget_identity() {"):]
        harness = ('set -u\nFAILURES=0\npass() { :; }\nfail() { FAILURES=$((FAILURES+1)); }\n'
                   + helpers + widget[:widget.index("\n}\n") + 3]
                   + 'require_widget_identity "$PWD"\nexit "$FAILURES"')
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "PlugIns/HarcMobileWidgets.appex/Info.plist"
            path.parent.mkdir(parents=True)
            good = {"CFBundleShortVersionString": "2.5", "CFBundleVersion": "93",
                    "CFBundleIdentifier": "com.harc.HarcMobile.RecordingActivity", "HarcBuildSHA": "a" * 40}

            def run():
                return subprocess.run(["bash", "-c", harness], cwd=directory, capture_output=True,
                                      env=dict(os.environ, EXPECTED_VERSION="2.5", EXPECTED_BUILD="93",
                                               EXPECTED_SOURCE_COMMIT="a" * 40)).returncode
            self.assertNotEqual(run(), 0)
            path.write_bytes(plistlib.dumps(good))
            self.assertEqual(run(), 0)
            for key in good:
                with self.subTest(key=key):
                    path.write_bytes(plistlib.dumps({**good, key: "stale"}))
                    self.assertNotEqual(run(), 0)

    @unittest.skipUnless(shutil.which("xcodegen"), "requires XcodeGen")
    def test_preflight_rejects_missing_target_binding(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "project.yml"

            def check(source):
                path.write_text(source)
                return subprocess.run(["python3", "-B", str(ROOT / "scripts/harc_release_identity.py"),
                                       "ios", directory, "--check-targets"], capture_output=True, text=True)
            result = check(PROJECT)
            self.assertEqual(result.returncode, 0, result.stderr)
            changed = PROJECT.replace('      ONLY_ACTIVE_ARCH: NO',
                                      '      ONLY_ACTIVE_ARCH: NO\n      MARKETING_VERSION: "3.2"')
            self.assertNotEqual(check(changed).returncode, 0)
            for target in ("HarcMobile", "HarcMobileWidgets", "HarcMobileSpikes"):
                with self.subTest(target=target):
                    start = PROJECT.index(f"  {target}:\n")
                    changed = PROJECT[:start] + PROJECT[start:].replace('$(HARC_MOBILE_BUILD)', '99', 1)
                    self.assertNotEqual(check(changed).returncode, 0)
