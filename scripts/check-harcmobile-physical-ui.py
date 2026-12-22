"""Reconcile the physical HarcMobile UI tree with the wrapper's validated counts."""
import json
import sys
from pathlib import Path


BUNDLE = "HarcMobileUITests"
REQUIRED = {
    "HarcMobileReleaseReadinessUITests/testPhysicalMicrophoneRecordingStartsAndStopsWithoutProcessExit",
    "HarcMobileReleaseReadinessUITests/testPhysicalNewRecordingOpensDistinctCaptureAndPreservesOriginal",
    "HarcMobileReleaseReadinessUITests/testPhysicalLiveActivityStopsBackgroundRecording",
    "HarcMobileReleaseReadinessUITests/testPhysicalStorageExhaustionPreservesVisibleDurablePrefix",
    "HarcMobileReleaseReadinessUITests/testPhysicalForceQuitRecoversDurablePrefixOnRelaunch",
}
# setUpWithError skips this screenshot case outside the release simulator.
STORE_SCREENSHOT = "HarcMobileAppStoreScreenshotUITests/testCaptureTruthfulReleaseSurfaces"


def check(tree_path, passed, skipped):
    cases = {}
    errors = []

    def walk(nodes, bundle=None, skipped_parent=False):
        if not isinstance(nodes, list):
            raise ValueError("expected a list of test nodes")
        for node in nodes:
            kind = node["nodeType"]
            result = node.get("result")
            current_bundle = bundle
            if kind in ("UI test bundle", "Unit test bundle"):
                if kind != "UI test bundle" or node["name"] != BUNDLE:
                    raise ValueError(f"unexpected bundle: {node['name']}")
                current_bundle = node["name"]
            if kind in ("Failure Message", "Expected Failure") or result not in (None, "Passed", "Skipped"):
                errors.append(f"{kind} did not pass: {result}")
            if kind in ("Test Case Run", "Arguments", "Repetition"):
                expected = "Skipped" if skipped_parent else "Passed"
                if result != expected:
                    errors.append(f"{kind} result {result} disagrees with {expected}")
            if kind == "Test Case":
                if current_bundle != BUNDLE:
                    raise ValueError("test case outside HarcMobileUITests")
                key = node["nodeIdentifier"].removesuffix("()")
                if not key or key in cases:
                    raise ValueError(f"empty or duplicate test identifier: {key}")
                cases[key] = result
                if result == "Skipped" and key != STORE_SCREENSHOT:
                    errors.append(f"unexpected skip: {key}")
                if result is None or (skipped_parent and result != "Skipped"):
                    errors.append(f"missing or contradictory result: {key}")
            walk(node.get("children", []), current_bundle, skipped_parent or result == "Skipped")

    try:
        walk(json.loads(tree_path.read_text())["testNodes"])
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        errors.append(f"invalid test tree: {error}")
    for key in sorted(REQUIRED):
        if cases.get(key) != "Passed":
            errors.append(f"required test missing or not passed: {key}")
    results = list(cases.values())
    if (len(cases) != passed + skipped or results.count("Passed") != passed
            or results.count("Skipped") != skipped):
        errors.append(f"test tree disagrees with summary ({passed} passed, {skipped} skipped)")
    return dict(bundle=BUNDLE, required=sorted(REQUIRED), tests=cases, passed=not errors, errors=errors)


if __name__ == "__main__":
    report = check(Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]))
    print(json.dumps(report, indent=2))
    for message in report["errors"]:
        print(f"error: {message}", file=sys.stderr)
    sys.exit(0 if report["passed"] else 1)
