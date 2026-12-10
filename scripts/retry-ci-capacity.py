#!/usr/bin/env python3
"""Boundedly retry CI only when GitHub never acquired a hosted macOS runner."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from dataclasses import dataclass
from typing import Callable, Iterable


CAPACITY_MESSAGE = (
    "The job was not acquired by Runner of type hosted even after multiple attempts"
)
ALLOWED_CONCLUSIONS = {"success", "skipped", "cancelled"}


@dataclass(frozen=True)
class RetryDecision:
    eligible: bool
    reason: str
    job_names: tuple[str, ...] = ()


def evaluate_retry(
    run: dict,
    jobs: Iterable[dict],
    annotations_for: Callable[[dict], Iterable[dict]],
    *,
    repository: str,
    max_attempts: int,
) -> RetryDecision:
    """Return a fail-closed decision for a hosted-macOS capacity retry."""
    if run.get("name") != "CI":
        return RetryDecision(False, "the completed workflow is not CI")
    if run.get("status") != "completed":
        return RetryDecision(False, "the CI run is no longer completed")
    if run.get("conclusion") not in {"failure", "cancelled"}:
        return RetryDecision(False, "the CI conclusion is not retryable")

    attempt = run.get("run_attempt")
    if not isinstance(attempt, int) or attempt < 1:
        return RetryDecision(False, "the CI attempt number is invalid")
    if attempt >= max_attempts:
        return RetryDecision(False, f"the {max_attempts}-attempt limit was reached")

    source = (run.get("head_repository") or {}).get("full_name")
    target = (run.get("repository") or {}).get("full_name")
    if source != repository or target != repository:
        return RetryDecision(False, "the CI run is not from this trusted repository")

    jobs = list(jobs)
    unexpected = sorted(
        job.get("name", "<unnamed>")
        for job in jobs
        if job.get("conclusion") not in ALLOWED_CONCLUSIONS
    )
    if unexpected:
        return RetryDecision(
            False,
            "a real CI failure is present: " + ", ".join(unexpected),
        )

    cancelled = [job for job in jobs if job.get("conclusion") == "cancelled"]
    if not cancelled:
        return RetryDecision(False, "no cancelled CI job was found")

    capacity_jobs: list[str] = []
    for job in cancelled:
        name = job.get("name", "<unnamed>")
        labels = job.get("labels") or []
        if job.get("steps"):
            return RetryDecision(False, f"cancelled job {name} executed steps")
        if job.get("runner_name"):
            return RetryDecision(False, f"cancelled job {name} acquired a runner")
        if "macos-26" not in labels:
            return RetryDecision(False, f"cancelled job {name} was not macos-26")

        messages = {item.get("message") for item in annotations_for(job)}
        if CAPACITY_MESSAGE not in messages:
            return RetryDecision(
                False,
                f"cancelled job {name} lacks GitHub's capacity annotation",
            )
        capacity_jobs.append(name)

    return RetryDecision(
        True,
        f"retry GitHub capacity cancellation after attempt {attempt}",
        tuple(sorted(capacity_jobs)),
    )


def gh_json(endpoint: str) -> object:
    result = subprocess.run(
        ["gh", "api", endpoint],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return json.loads(result.stdout)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository", required=True, help="owner/repository")
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--max-attempts", type=int, default=4)
    parser.add_argument(
        "--execute",
        action="store_true",
        help="request the failed-job rerun after all fail-closed checks pass",
    )
    args = parser.parse_args(argv)
    if args.max_attempts < 1:
        parser.error("--max-attempts must be positive")

    base = f"repos/{args.repository}/actions/runs/{args.run_id}"
    run = gh_json(base)
    jobs_response = gh_json(f"{base}/jobs?per_page=100")
    if not isinstance(run, dict) or not isinstance(jobs_response, dict):
        raise RuntimeError("GitHub returned an unexpected Actions response")
    jobs = jobs_response.get("jobs")
    if not isinstance(jobs, list):
        raise RuntimeError("GitHub returned no CI jobs")

    def annotations_for(job: dict) -> Iterable[dict]:
        annotations = gh_json(
            f"repos/{args.repository}/check-runs/{job['id']}/annotations?per_page=100"
        )
        if not isinstance(annotations, list):
            raise RuntimeError("GitHub returned invalid check annotations")
        return annotations

    decision = evaluate_retry(
        run,
        jobs,
        annotations_for,
        repository=args.repository,
        max_attempts=args.max_attempts,
    )
    print(decision.reason)
    if not decision.eligible:
        return 0

    print("capacity jobs: " + ", ".join(decision.job_names))
    if not args.execute:
        print("dry run: no retry requested")
        return 0

    subprocess.run(
        ["gh", "api", "--method", "POST", f"{base}/rerun-failed-jobs"],
        check=True,
    )
    print("requested a failed-job retry for the exact CI run")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (RuntimeError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        print(f"capacity retry error: {error}", file=sys.stderr)
        raise SystemExit(1)
