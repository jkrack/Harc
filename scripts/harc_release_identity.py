"""Select the explicit project-level release settings used by XcodeGen."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess


def read_identities(repo: Path) -> tuple[dict[str, str], dict[str, str]]:
    # Accept only the quoted scalars in settings.base. In particular, never
    # collect the similarly named target overrides or assume a target order.
    project = (repo / "project.yml").read_text() + "\n"
    settings = re.findall(r"^settings:\n((?:^  .*\n)+)", project, re.M)
    if len(settings) != 1:
        raise ValueError("expected one project settings block")
    base = re.findall(r"^  base:\n((?:^    .*\n)+)", settings[0], re.M)
    if len(base) != 1:
        raise ValueError("expected one project settings.base block")

    def scalar(key: str, pattern: str) -> str:
        lines = re.findall(rf"^    {key}:.*$", base[0], re.M)
        if key.startswith("HARC_MOBILE_"):
            declarations = re.findall(rf"^[ \t]*['\"]?{key}(?:\[|['\"]?\s*:)", project, re.M)
            if len(declarations) != 1:
                raise ValueError(f"expected exactly one project-level {key}")
        if len(lines) == 1:
            match = re.fullmatch(rf'    {key}: "({pattern})"', lines[0])
            if match:
                return match[1]
        raise ValueError(f"missing, ambiguous or invalid project setting {key}")

    version = r"[0-9]+(?:\.[0-9]+){1,2}"
    number = r"[1-9][0-9]*"
    mac = {"version": scalar("MARKETING_VERSION", version),
           "build": scalar("CURRENT_PROJECT_VERSION", number)}
    ios = {"version": scalar("HARC_MOBILE_MARKETING_VERSION", version),
           "build": scalar("HARC_MOBILE_BUILD", number)}
    # A private-only selection must not silently carry over to a new build.
    private = f"private-testflight-{ios['version']}-{ios['build']}"
    channel = scalar("HARC_MOBILE_DISTRIBUTION", f"preparation|store|{re.escape(private)}")
    ios["distribution"] = "private-testflight" if channel == private else channel
    return mac, ios


def check_targets(repo: Path) -> None:
    project = json.loads(subprocess.check_output(
        ["xcodegen", "dump", "--type", "json", "--no-env"], cwd=repo
    ))
    bindings = {
        "MARKETING_VERSION": "$(HARC_MOBILE_MARKETING_VERSION)",
        "CURRENT_PROJECT_VERSION": "$(HARC_MOBILE_BUILD)",
    }
    fields = set(bindings) | {"HARC_MOBILE_MARKETING_VERSION", "HARC_MOBILE_BUILD",
                              "HARC_MOBILE_DISTRIBUTION"}
    for config in project["settings"].get("configs", {}).values():
        for key in config:
            if key.split("[", 1)[0] in fields:
                raise ValueError(f"unexpected project configuration override for {key}")
    for name in ("Harc", "HarcMobile", "HarcMobileWidgets", "HarcMobileSpikes"):
        settings = project["targets"][name]["settings"]
        base = settings["base"]
        for key, reference in bindings.items():
            expected = None if name == "Harc" else reference
            if base.get(key) != expected:
                raise ValueError(f"unexpected {name} {key} binding")
        for config in [base, *settings.get("configs", {}).values()]:
            for key in config:
                field = key.split("[", 1)[0]
                if field in fields and (config is not base or key not in bindings):
                    raise ValueError(f"unexpected {name} {key} override")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=["macos", "ios"])
    parser.add_argument("repo", type=Path, nargs="?", default=Path.cwd())
    parser.add_argument("--check-targets", action="store_true")
    parser.add_argument("--with-distribution", action="store_true", help="include the iOS distribution channel")
    args = parser.parse_args()
    if args.with_distribution and args.platform != "ios":
        parser.error("--with-distribution requires ios")
    try:
        mac, ios = read_identities(args.repo)
        if args.check_targets:
            check_targets(args.repo)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    identity = mac if args.platform == "macos" else ios
    fields = [identity["version"], identity["build"]]
    if args.with_distribution:
        fields.append(identity["distribution"])
    print(*fields)
