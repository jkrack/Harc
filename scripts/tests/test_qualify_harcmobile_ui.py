import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "qualify-harcmobile-ui.sh"
BASH = os.environ.get("HARC_QUALIFICATION_TEST_BASH", "bash")
CHECKER = SCRIPT.with_name("check-harcmobile-physical-ui.py")
UI_SOURCE = SCRIPT.parents[1] / "HarcMobileUITests"
READINESS = "HarcMobileReleaseReadinessUITests"
STORE = "HarcMobileAppStoreScreenshotUITests/testCaptureTruthfulReleaseSurfaces"
PHYSICAL = [f"{READINESS}/{name}" for name in re.findall(
    r"\bfunc (testPhysical\w+)\(", (UI_SOURCE / f"{READINESS}.swift").read_text())]


def evidence(passed=PHYSICAL, skipped=(), bundle="HarcMobileUITests"):
    cases = [{"nodeType": "Test Case", "nodeIdentifier": key + "()", "result": result}
             for keys, result in ((passed, "Passed"), (skipped, "Skipped")) for key in keys]
    summary = dict(totalTestCount=len(cases), passedTests=len(passed),
                   skippedTests=len(skipped), failedTests=0)
    tree = {"testNodes": [{"nodeType": "Test Plan", "children": [
        {"nodeType": "UI test bundle", "name": bundle, "result": "Passed",
         "children": cases}]}]}
    return summary, tree


class QualifyHarcMobileUITests(unittest.TestCase):
    def run_mock_qualification(self, root, summary, tree=None, platform="physical",
                               derived_data=None, extra=(), export_failure="", startup_timeout=False):
        """Exercise the real wrapper without Xcode, devices, or app storage."""
        repo = root / "repo"
        scripts = repo / "scripts"
        scripts.mkdir(parents=True)
        for name in (SCRIPT.name, CHECKER.name, "build-concurrency.sh"):
            shutil.copyfile(SCRIPT.parent / name, scripts / name)
        for args in (("init", "--quiet"), ("add", "."),
                     ("-c", "user.name=Qualification Test", "-c",
                      "user.email=qualification@example.invalid", "-c",
                      "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                      "commit", "--quiet", "-m", "fixture")):
            subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True)
        tools = root / "tools"
        tools.mkdir()
        stubs = {
            "df": "printf 'Filesystem 1024-blocks Used Available Capacity Mounted\\nfixture 99999999 0 99999999 0%% /\\n'\n",
            "xcodebuild": r'''printf "%s\0" "$@" > "$FIXTURE_ARGUMENTS"
while [[ "$1" != -resultBundlePath ]]; do shift; done
mkdir -p "$2"
if [[ "$2" == *attempt-1.xcresult && -f "$FIXTURE_ROOT/timeout.json" ]]; then
  cp "$FIXTURE_ROOT/timeout.json" "$2/summary.json"
  echo "Timed out while enabling automation mode"
  exit 65
fi
cp "$FIXTURE_ROOT/summary.json" "$2/"
if [[ -f "$FIXTURE_ROOT/tests.json" ]]; then cp "$FIXTURE_ROOT/tests.json" "$2/"; fi
''',
            "xcrun": '''if [[ "$1" == xcresulttool ]]; then
  [[ "$2 $3" == "get test-results" && "$5" == --path && -d "$6" ]]
  cat "$6/$4.json"
  if [[ "$4" == "$EXPORT_FAILURE" ]]; then exit 1; fi
fi
''',
            "ditto": 'touch "${@: -1}"\n',
        }
        for name, body in stubs.items():
            path = tools / name
            path.write_text("#!/usr/bin/env bash\nset -eu\n" + body)
            path.chmod(0o755)
        summary_path = root / "summary.json"
        if isinstance(summary, dict):
            summary = {"result": "Passed", "skippedTests": 0,
                       "expectedFailures": 0, "testFailures": [], **summary}
        summary_path.write_text(json.dumps(summary) if summary is not None else "not JSON")
        if tree is not None:
            (root / "tests.json").write_text(json.dumps(tree) if isinstance(tree, dict) else tree)
        if startup_timeout:
            (root / "timeout.json").write_text(json.dumps({
                "result": "Failed", "passedTests": 0, "skippedTests": 0, "failedTests": 1,
                "totalTestCount": 1, "expectedFailures": 0, "testFailures": [{
                    "testName": "HarcMobileUITests-Runner",
                    "failureText": "Timed out while enabling automation mode"}]}))
        output = root / "evidence"
        arguments = [BASH, str(scripts / SCRIPT.name), "--destination-id", "fixture-device",
                     "--platform", platform, "--output-dir", str(output)]
        if platform == "physical":
            arguments += ["--development-team", "ABCDEFGHIJ"]
        if derived_data is not None:
            arguments += ["--derived-data-path", str(derived_data)]
        result = subprocess.run(
            arguments + list(extra),
            env=dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                     FIXTURE_ROOT=str(root), FIXTURE_ARGUMENTS=str(root / "arguments"),
                     EXPORT_FAILURE=export_failure, HARC_BUILD_JOBS="2"),
            capture_output=True, text=True)
        return result, output

    def assert_rejected(self, summary, tree, **options):
        with tempfile.TemporaryDirectory() as scratch:
            result, output = self.run_mock_qualification(Path(scratch), summary, tree, **options)
            receipt = (output / "qualification.txt").read_text()
            self.assertNotEqual(result.returncode, 0, receipt)
            self.assertIn("xcode_status=0\n", receipt)
            self.assertIn("selected_attempt=0\n", receipt)
            self.assertIn("qualification_status=1\n", receipt)
            self.assertIn("physical_ui_qualified=false\n", receipt)
            self.assertFalse((output / "attempt-2.txt").exists())
            self.assertFalse((output / "HarcMobileUITests.xcresult.zip").exists())

    def test_physical_requires_each_device_case_even_with_passing_summary(self):
        self.assertTrue(PHYSICAL)
        for key in PHYSICAL:
            others = [case for case in PHYSICAL if case != key]
            with self.subTest(skipped=key):
                self.assert_rejected(*evidence(others, [key]))
            with self.subTest(absent=key):
                self.assert_rejected(*evidence(others + ["Other/" + key.split("/")[1]]))
        with self.subTest(partial=True):
            self.assert_rejected(*evidence(PHYSICAL[:1]))

    def test_physical_reconciles_exported_case_results(self):
        summary, tree = evidence()
        for label, inputs in {
            "missing": (summary, None),
            "malformed": (summary, "{"),
            "empty": (summary, {"testNodes": []}),
            "wrong bundle": evidence(bundle="HarcMobileAppTests"),
            "duplicate": evidence(PHYSICAL + PHYSICAL[:1]),
            "unexpected skip": evidence(skipped=["Other/testCase"]),
            "count mismatch": (summary, evidence(PHYSICAL + ["Other/testCase"])[1]),
            "hidden skip": (summary, evidence(PHYSICAL[:-1], [PHYSICAL[-1]])[1]),
        }.items():
            with self.subTest(label=label):
                self.assert_rejected(*inputs)
        for export in ("tests", "summary"):
            with self.subTest(failed_export=export):
                self.assert_rejected(summary, tree, export_failure=export)

    def test_passed_summary_cannot_mask_nonpassing_tree(self):
        for status in ("Failed", "Expected Failure", None):
            with self.subTest(status=status):
                summary, tree = evidence()
                tree["testNodes"][0]["children"][0]["children"][0]["result"] = status
                self.assert_rejected(summary, tree)
        summary, tree = evidence()
        tree["testNodes"][0]["children"][0]["children"][0]["children"] = [
            dict(nodeType="Test Case Run", result="Skipped")]
        self.assert_rejected(summary, tree)

    def test_runner_timeout_retries_and_checks_only_the_successful_attempt(self):
        with tempfile.TemporaryDirectory() as scratch:
            result, output = self.run_mock_qualification(Path(scratch), *evidence(), startup_timeout=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("retryable_automation_startup=1\n", (output / "attempt-1.txt").read_text())
            self.assertFalse((output / "test-tree-attempt-1.json").exists())
            self.assertTrue((output / "test-tree-attempt-2.json").exists())
            receipt = (output / "qualification.txt").read_text()
            self.assertIn("selected_attempt=2\n", receipt)
            self.assertIn("physical_ui_qualified=true\n", receipt)

    def test_store_screenshot_skip_is_allowed_and_auditable(self):
        suite, method = STORE.split("/")
        self.assertIn(f"func {method}(", (UI_SOURCE / f"{suite}.swift").read_text())
        summary, tree = evidence(PHYSICAL + ["Other/testExtra"], [STORE])
        cases = tree["testNodes"][0]["children"][0]["children"]
        cases[0]["nodeIdentifier"] = PHYSICAL[0]
        cases.append(dict(nodeType="Test Suite", name=suite, result="Skipped", children=[cases.pop()]))
        with tempfile.TemporaryDirectory() as scratch:
            result, output = self.run_mock_qualification(Path(scratch), summary, tree)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("physical_ui_qualified=true\n", (output / "qualification.txt").read_text())
            self.assertEqual(json.loads((output / "test-tree-attempt-1.json").read_text()), tree)
            report = (output / "physical-ui-attempt-1.json").read_text()
            for key in PHYSICAL + [STORE]:
                self.assertIn(key, report)

    def test_diagnostics_can_succeed_without_qualifying_even_on_clean_tree(self):
        for platform, extra in (
            ("simulator", ()),
            ("physical", ("--allow-dirty-diagnostic",)),
            ("physical", ("--allow-dirty-diagnostic", "--diagnostic-test-case", PHYSICAL[0],
                          "--diagnostic-bundle-suffix", "Fixture")),
        ):
            with self.subTest(platform=platform, extra=extra), tempfile.TemporaryDirectory() as scratch:
                summary, _ = evidence(["Other/testCase"] if platform == "simulator" else PHYSICAL[:1],
                                      PHYSICAL if platform == "simulator" else [])
                result, output = self.run_mock_qualification(Path(scratch), summary,
                                                             platform=platform, extra=extra)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                receipt = (output / "qualification.txt").read_text()
                self.assertIn("physical_ui_qualified=false\n", receipt)
                self.assertIn("evidence_mode=diagnostic\n", receipt)
                self.assertFalse((output / "test-tree-attempt-1.json").exists())
                if "--diagnostic-test-case" in extra:
                    self.assertIn(f"test_selection=HarcMobileUITests/{PHYSICAL[0]}\n", receipt)
                self.assertTrue((output / "HarcMobileUITests.xcresult.zip.sha256").exists())

    def test_zero_xcode_status_cannot_accept_incomplete_or_failed_results(self):
        for summary in (None, {},
                        {"totalTestCount": 0, "passedTests": 0, "failedTests": 0},
                        {"totalTestCount": 1, "passedTests": 0, "failedTests": 0, "skippedTests": 1},
                        {"totalTestCount": 2, "passedTests": 1, "failedTests": 1},
                        {"totalTestCount": 1, "passedTests": 1},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": "invalid"},
                        {"totalTestCount": 1, "passedTests": True, "failedTests": 0},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": -1},
                        {"totalTestCount": 1, "passedTests": 2, "failedTests": 0},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": 0, "skippedTests": 1},
                        {"totalTestCount": 2, "passedTests": 1, "failedTests": 0},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": 0, "result": "Failed"},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": 0, "expectedFailures": 1},
                        {"totalTestCount": 1, "passedTests": 1, "failedTests": 0,
                         "testFailures": [{"failureText": "fixture failure"}]}):
            with self.subTest(summary=summary), tempfile.TemporaryDirectory() as scratch:
                result, output = self.run_mock_qualification(Path(scratch), summary)
                self.assertTrue((output / "attempt-1.txt").exists(), result.stderr)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                receipt = (output / "qualification.txt").read_text()
                self.assertIn("selected_attempt=0\n", receipt)
                self.assertIn("xcode_status=0\n", receipt)
                self.assertIn("qualification_status=1\n", receipt)
                # A bad summary must fail independently of the new tree gate.
                self.assertFalse((output / "test-tree-attempt-1.json").exists())
                self.assertFalse((output / "HarcMobileUITests.xcresult.zip").exists())

    def test_executed_passing_attempt_is_retained(self):
        # macOS Bash 3.2 + nounset rejects unguarded empty-array expansions.
        # Exercise both optional arrays empty and populated, preserving argv.
        for platform in ("physical", "simulator"):
            for explicit_derived_data in (False, True):
                with self.subTest(platform=platform, derived_data=explicit_derived_data), \
                        tempfile.TemporaryDirectory() as scratch:
                    root = Path(scratch)
                    derived_data = root / "Derived Data" if explicit_derived_data else None
                    inputs = evidence() if platform == "physical" else evidence(["Other/testCase"])
                    result, output = self.run_mock_qualification(root, *inputs,
                        platform=platform, derived_data=derived_data)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    receipt = (output / "qualification.txt").read_text()
                    self.assertIn("selected_attempt=1\n", receipt)
                    self.assertIn("qualification_status=0\n", receipt)
                    self.assertTrue((output / "HarcMobileUITests.xcresult.zip.sha256").exists())
                    arguments = (root / "arguments").read_bytes().decode().split("\0")[:-1]
                    self.assertNotIn("", arguments)
                    self.assertEqual("DEVELOPMENT_TEAM=ABCDEFGHIJ" in arguments, platform == "physical")
                    self.assertEqual("-derivedDataPath" in arguments, explicit_derived_data)
                    if explicit_derived_data:
                        self.assertEqual(arguments[arguments.index("-derivedDataPath") + 1], str(derived_data))

    def run_script(self, *arguments):
        return subprocess.run(
            [BASH, str(SCRIPT), *arguments],
            capture_output=True,
            text=True,
        )

    def test_derived_data_path_requires_value(self):
        result = self.run_script(
            "--destination-id",
            "fixture-device",
            "--platform",
            "simulator",
            "--output-dir",
            "/tmp/fixture-output",
            "--derived-data-path",
        )

        self.assertEqual(result.returncode, 64)
        self.assertIn("--derived-data-path requires a value", result.stderr)

    def test_existing_derived_data_path_is_rejected_before_build(self):
        with tempfile.TemporaryDirectory(prefix="harc-ui-qualification-test-") as scratch:
            root = Path(scratch)
            output = root / "evidence"
            derived_data = root / "DerivedData"
            derived_data.mkdir()

            result = self.run_script(
                "--destination-id",
                "fixture-device",
                "--platform",
                "simulator",
                "--output-dir",
                str(output),
                "--derived-data-path",
                str(derived_data),
            )

        self.assertEqual(result.returncode, 1)
        self.assertIn("derived data path already exists", result.stderr)

    def test_relative_derived_data_path_is_rejected_before_build(self):
        with tempfile.TemporaryDirectory(prefix="harc-ui-qualification-test-") as scratch:
            output = Path(scratch) / "evidence"
            result = self.run_script(
                "--destination-id",
                "fixture-device",
                "--platform",
                "simulator",
                "--output-dir",
                str(output),
                "--derived-data-path",
                "relative-derived-data",
            )

        self.assertEqual(result.returncode, 1)
        self.assertIn("derived data path must be absolute", result.stderr)


if __name__ == "__main__":
    unittest.main()
