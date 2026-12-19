import pathlib
import re
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"


class CIJobPartitionTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        workflow = WORKFLOW.read_text()
        def job(name):
            # Stop at the next job, including diagnostic jobs added later.
            match = re.search(
                rf"(?ms)^  {re.escape(name)}:\n(.*?)(?=^  [\w-]+:\n|\Z)",
                workflow,
            )
            if match is None:
                raise AssertionError(f"Missing CI job: {name}")
            return match.group(1)

        cls.smoke_job = job("smoke")
        cls.package_job = job("build")
        cls.macos_job = job("macos")
        cls.mobile_job = job("mobile-configuration")
        cls.diagnostic_job = job("mobile-diagnostics")

        def macos_step(name):
            match = re.search(
                rf"(?ms)^      - name: {re.escape(name)}\n.*?(?=^      - |\Z)",
                cls.macos_job,
            )
            if match is None:
                raise AssertionError(f"Missing macOS step: {name}")
            return match.group(0)

        cls.macos_build_step = macos_step("Build macOS app and tests")
        cls.macos_test_step = macos_step("macOS app and UI regression")

    def test_package_and_macos_compilation_are_separate_jobs(self):
        self.assertIn("Build package tests", self.package_job)
        self.assertIn("Direct pinned-TLS pairing lifecycle", self.package_job)
        self.assertNotIn("Build Harc.app", self.package_job)

        self.assertIn("Build macOS app and tests", self.macos_job)
        self.assertIn("macOS app and UI regression", self.macos_job)
        self.assertNotIn("Build package tests", self.macos_job)

    def test_each_heavy_job_keeps_the_hosted_runner_bound(self):
        self.assertIn("timeout-minutes: 60", self.package_job)
        self.assertIn("timeout-minutes: 100", self.macos_job)
        self.assertIn("timeout-minutes: 65", self.macos_job)
        self.assertIn("timeout-minutes: 25", self.macos_job)
        self.assertIn("timeout-minutes: 65", self.mobile_job)
        self.assertIn("timeout-minutes: 57", self.mobile_job)

    def test_full_package_run_serializes_tests_without_filtering_coverage(self):
        step = self.package_job.split("      - name: swift test\n", 1)[1].split("      - ", 1)[0]
        self.assertIn("scripts/run-package-tests.py", step)
        self.assertIn("--diagnostics-dir .build/test-diagnostics/full", step)
        self.assertIn("swift test --skip-build --jobs 2 --no-parallel", step)
        self.assertNotRegex(step, r"--(?:filter|skip|disable-xctest|disable-swift-testing)(?:\s|=|$)")
        deadline = int(re.search(r"--timeout-seconds (\d+)", step).group(1))
        step_limit = int(re.search(r"timeout-minutes: (\d+)", step).group(1)) * 60
        self.assertLess(deadline, step_limit)

    def test_macos_builds_tests_before_execution_without_rebuilding(self):
        self.assertEqual(self.macos_job.count("build-for-testing 2>&1"), 1)
        self.assertEqual(self.macos_job.count("test-without-building 2>&1"), 1)
        for step in (self.macos_build_step, self.macos_test_step):
            self.assertEqual(step.count("-destination 'platform=macOS,arch=arm64'"), 1)
        self.assertLess(self.macos_job.index("build-for-testing 2>&1"),
                        self.macos_job.index("test-without-building 2>&1"))
        self.assertIn("Enforce macOS test execution", self.macos_job)
        self.assertIn("Verify embedded helpers", self.macos_job)
        self.assertIn(".build/mobile-configuration/build-diagnostics", self.mobile_job)

    def test_hosted_macos_demand_is_serialized_without_reusing_artifacts(self):
        self.assertNotIn("needs:", self.package_job)
        self.assertIn("needs: build", self.macos_job)
        self.assertIn("needs: macos", self.mobile_job)
        self.assertIn("Serialize the scarce hosted runner", self.macos_job)
        self.assertIn("no macOS artifact", self.mobile_job)

    def test_diagnostics_wait_only_for_their_mobile_artifact(self):
        self.assertIn("needs: mobile-configuration", self.diagnostic_job)
        self.assertIn("name: mobile-execution-diagnostic", self.diagnostic_job)
        self.assertIn("always()", self.diagnostic_job)
        self.assertIn("needs.mobile-configuration.result == 'success'", self.diagnostic_job)
        self.assertIn("needs.mobile-configuration.result == 'failure'", self.diagnostic_job)
        self.assertNotIn("needs.mobile-configuration.result == 'cancelled'", self.diagnostic_job)

    def test_full_validation_runs_for_pull_requests_and_trusted_main_cache_seeding(self):
        for job in [self.package_job, self.macos_job, self.mobile_job]:
            condition = re.search(r"(?m)^    if: (.+)$", job)
            self.assertIsNotNone(condition)
            self.assertIn("github.event_name == 'pull_request'", condition.group(1))
            self.assertIn("github.event_name == 'push'", condition.group(1))
        self.assertRegex(WORKFLOW.read_text(), r"(?m)^  push:\n    branches: \[main\]$")
        # Heavy main jobs populate caches that later pull requests may restore;
        # the quick smoke lane remains a separate push-only check.
        self.assertIn("if: github.event_name == 'push'", self.smoke_job)
        self.assertIn("github.event_name == 'pull_request'", self.diagnostic_job)

    def test_main_runs_bounded_repository_smoke_checks(self):
        self.assertIn("if: github.event_name == 'push'", self.smoke_job)
        self.assertIn("timeout-minutes: 10", self.smoke_job)
        self.assertIn("bash scripts/test-post-merge-smoke.sh", self.smoke_job)
        self.assertNotIn("needs:", self.smoke_job)

    def test_superseded_pr_runs_cancel_without_cancelling_main(self):
        workflow = WORKFLOW.read_text()
        self.assertIn("group: ci-${{ github.event.pull_request.number || github.ref }}", workflow)
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", workflow)

    def test_publication_log_parent_exists_before_tee_opens_it(self):
        mkdir = self.package_job.index("mkdir -p build/validation")
        tee = self.package_job.index(
            "tee build/validation/publication-cross-volume.log"
        )
        self.assertLess(mkdir, tee)

    def test_macos_build_and_test_allow_checked_in_package_plugins(self):
        for step in (self.macos_build_step, self.macos_test_step):
            self.assertEqual(step.count("-skipMacroValidation"), 1)
            self.assertEqual(step.count("-skipPackagePluginValidation"), 1)


if __name__ == "__main__":
    unittest.main()
