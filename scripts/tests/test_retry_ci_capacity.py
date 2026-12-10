import importlib.util
import pathlib
import sys
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "retry-ci-capacity.py"
WORKFLOW = ROOT / ".github" / "workflows" / "retry-ci-capacity.yml"

SPEC = importlib.util.spec_from_file_location("retry_ci_capacity", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


def run_fixture(*, attempt=1, status="completed", conclusion="failure"):
    return {
        "name": "CI",
        "status": status,
        "conclusion": conclusion,
        "run_attempt": attempt,
        "head_repository": {"full_name": "jkrack/Harc"},
        "repository": {"full_name": "jkrack/Harc"},
    }


def capacity_job(**changes):
    job = {
        "id": 42,
        "name": "build",
        "conclusion": "cancelled",
        "steps": [],
        "runner_name": "",
        "labels": ["macos-26"],
    }
    job.update(changes)
    return job


def capacity_annotations(_job):
    return [{"message": MODULE.CAPACITY_MESSAGE}]


class RetryCICapacityTests(unittest.TestCase):
    def decide(self, run, jobs, annotations=capacity_annotations, max_attempts=4):
        return MODULE.evaluate_retry(
            run,
            jobs,
            annotations,
            repository="jkrack/Harc",
            max_attempts=max_attempts,
        )

    def test_accepts_only_an_unacquired_macos_capacity_cancellation(self):
        decision = self.decide(
            run_fixture(),
            [
                {"name": "relay", "conclusion": "success"},
                capacity_job(),
                {"name": "macos", "conclusion": "skipped"},
            ],
        )
        self.assertTrue(decision.eligible)
        self.assertEqual(decision.job_names, ("build",))

    def test_rejects_a_real_test_failure(self):
        decision = self.decide(
            run_fixture(),
            [capacity_job(), {"name": "relay", "conclusion": "failure"}],
        )
        self.assertFalse(decision.eligible)
        self.assertIn("real CI failure", decision.reason)

    def test_rejects_user_or_in_job_cancellation(self):
        for job in (
            capacity_job(steps=[{"name": "checkout", "conclusion": "success"}]),
            capacity_job(runner_name="GitHub Actions 1"),
        ):
            with self.subTest(job=job):
                self.assertFalse(self.decide(run_fixture(), [job]).eligible)

    def test_rejects_missing_annotation_or_wrong_runner_label(self):
        self.assertFalse(
            self.decide(run_fixture(), [capacity_job()], lambda _job: []).eligible
        )
        self.assertFalse(
            self.decide(
                run_fixture(),
                [capacity_job(labels=["ubuntu-latest"])],
            ).eligible
        )

    def test_stops_at_the_bounded_attempt_limit(self):
        decision = self.decide(run_fixture(attempt=4), [capacity_job()])
        self.assertFalse(decision.eligible)
        self.assertIn("attempt limit", decision.reason)

    def test_rejects_untrusted_fork_or_noncompleted_run(self):
        fork = run_fixture()
        fork["head_repository"] = {"full_name": "someone/Harc"}
        self.assertFalse(self.decide(fork, [capacity_job()]).eligible)
        self.assertFalse(
            self.decide(
                run_fixture(status="in_progress", conclusion=None),
                [capacity_job()],
            ).eligible
        )

    def test_privileged_listener_uses_reviewed_default_branch_code(self):
        workflow = WORKFLOW.read_text()
        self.assertIn("actions: write", workflow)
        self.assertIn("checks: read", workflow)
        self.assertIn("ref: ${{ github.event.repository.default_branch }}", workflow)
        self.assertIn("persist-credentials: false", workflow)
        self.assertIn("--max-attempts 4", workflow)
        self.assertNotIn("github.event.workflow_run.head_sha", workflow)


if __name__ == "__main__":
    unittest.main()
