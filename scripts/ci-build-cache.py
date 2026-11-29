#!/usr/bin/env python3
"""Reusable CI build state only; cache hits never replace builds or test evidence."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile


VERSION = 1
LANES = {
    "package": (".ci-cache/package/Build",),
    "macos": (".ci-cache/macos/DerivedData", ".ci-cache/macos/SourcePackages", ".build-daemon"),
    "mobile": (".ci-cache/mobile/DerivedData", ".ci-cache/mobile/SourcePackages"),
}
RECIPE_FILES = (
    "Package.swift", "Package.resolved", "project.yml", ".github/workflows/ci.yml",
    "scripts/ci-build-cache.py", "scripts/build-concurrency.sh",
    "scripts/build-daemon.sh", "scripts/build-mcp.sh",
    "scripts/test-mobile-configuration.sh", "scripts/test-external-trust-evidence-boundary.sh",
)
PRUNED_DIRECTORIES = {
    "Index.noindex", "IndexStore", "indexstore", "index-store", "Logs",
    "test-diagnostics", "build-diagnostics", "diagnostics",
}


class UnsafePath(ValueError):
    pass


def safe_path(root, relative, leaf_symlink=False):
    """Reject traversal and symlink parents before any read, timestamp or delete."""
    if not isinstance(relative, str):
        raise UnsafePath("path is not a string")
    name = PurePosixPath(relative)
    if name.is_absolute() or str(name) != relative:
        raise UnsafePath("noncanonical relative path")
    if not name.parts or any(part in ("", ".", "..", ".git") for part in name.parts):
        raise UnsafePath("unsafe relative path")
    target = root
    for index, part in enumerate(name.parts):
        target = target / part
        if target.is_symlink() and not (leaf_symlink and index == len(name.parts) - 1):
            raise UnsafePath("symlink in path: " + relative)
        if index < len(name.parts) - 1 and target.exists() and not target.is_dir():
            raise UnsafePath("nondirectory parent: " + relative)
    return target


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def command(root, *args):
    return subprocess.check_output(args, cwd=root, text=True, timeout=60).strip()


def generated_paths(root):
    # Read only the explicit generated info.path values, not every plist in the tree.
    text = safe_path(root, "project.yml").read_text()
    infos = re.findall(r"(?m)^    info:\s*\n      path: ([A-Za-z0-9_./-]+\.plist)\s*$", text)
    return {"Harc.xcodeproj/project.pbxproj", *infos}


def tracked_paths(root):
    raw = subprocess.check_output(["git", "ls-files", "-z"], cwd=root, timeout=30)
    return set(os.fsdecode(name) for name in raw.split(b"\0") if name)


def key_context(root, lane):
    recipe = hashlib.sha256()
    for name in RECIPE_FILES:
        path = safe_path(root, name)
        recipe.update(name.encode() + b"\0" + path.read_bytes() + b"\0")
    sdks = ["macosx"] + (["iphonesimulator"] if lane == "mobile" else [])
    sdk = {name: {flag: command(root, "xcrun", "--sdk", name, flag)
                  for flag in ("--show-sdk-version", "--show-sdk-build-version", "--show-sdk-path")}
           for name in sdks}
    return {
        "version": VERSION, "lane": lane, "system": platform.system(),
        "os": platform.mac_ver()[0], "arch": platform.machine(),
        "xcode": command(root, "xcodebuild", "-version"),
        "swift": command(root, "swift", "--version"), "sdks": sdk,
        "xcodegen": command(root, "xcodegen", "--version") if lane != "package" else None,
        "recipe": recipe.hexdigest(), "workspace": str(root),
    }


def keys(context, tree):
    if not re.fullmatch(r"[0-9a-f]{40,64}", tree):
        raise ValueError("missing source tree identity")
    fingerprint = hashlib.sha256(json.dumps(context, sort_keys=True).encode()).hexdigest()
    prefix = f"harc-ci-v{VERSION}-{context['lane']}-{fingerprint}-"
    return {"prefix": prefix, "key": prefix + tree}


def identity(root, lane):
    return keys(key_context(root, lane), command(root, "git", "rev-parse", "HEAD^{tree}"))


def selected_identity(root, lane):
    # Freeze the pre-build identity: Xcode may legitimately extend the working
    # Package.resolved with Sparkle while resolving the generated project.
    prefix = os.environ.get("HARC_CI_CACHE_PREFIX")
    if prefix is not None:
        if not re.fullmatch(rf"harc-ci-v{VERSION}-{lane}-[0-9a-f]{{64}}-", prefix):
            raise ValueError("invalid frozen cache prefix")
        return {"prefix": prefix}
    return identity(root, lane)


def manifest_path(root, lane):
    return safe_path(root, f".ci-cache/{lane}/source-mtimes.json")


def snapshot(root, lane, cache_identity=None, sources=None):
    cache_identity = cache_identity or selected_identity(root, lane)
    sources = tracked_paths(root) if sources is None else set(sources)
    generated = generated_paths(root)
    files = []
    for name in sorted(sources | generated):
        path = safe_path(root, name, leaf_symlink=True)
        if path.is_symlink():
            continue
        if not path.exists() and name in generated:
            continue
        before = path.stat()
        if not stat.S_ISREG(before.st_mode):
            raise UnsafePath("source is not a regular file: " + name)
        checksum = digest(path)
        after = path.stat()
        if (before.st_size, before.st_mtime_ns, before.st_ino) != (after.st_size, after.st_mtime_ns, after.st_ino):
            raise ValueError("source changed while snapshotting: " + name)
        files.append({"path": name, "sha256": checksum, "size": after.st_size,
                      "mtime_ns": after.st_mtime_ns})
    manifest = {"version": VERSION, "lane": lane, "prefix": cache_identity["prefix"], "files": files}
    target = manifest_path(root, lane)
    target.parent.mkdir(parents=True, exist_ok=True)
    # An old/restored predictable .tmp path must never redirect this write.
    with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, prefix=".source-mtimes-",
                                     delete=False) as stream:
        temporary = Path(stream.name)
        stream.write(json.dumps(manifest, sort_keys=True) + "\n")
    try:
        temporary.replace(target)
    finally:
        temporary.unlink(missing_ok=True)
    return {"snapshot_files": len(files)}


def remove_owned(root, relative):
    path = safe_path(root, relative, leaf_symlink=True)
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


def cold_fallback(root, lane, reason):
    # The lane root itself may be a bad link. Remove the link, never its target.
    lane_root = safe_path(root, f".ci-cache/{lane}", leaf_symlink=True)
    if lane_root.is_symlink() or lane_root.is_file():
        lane_root.unlink()
    for name in LANES[lane]:
        remove_owned(root, name)
    remove_owned(root, f".ci-cache/{lane}/source-mtimes.json")
    if lane == "package":
        remove_owned(root, ".build")
    return {"cold_fallback": True, "reason": reason, "restored_files": 0}


def clone_tree(source, destination):
    """Use APFS clone files on macOS; fixtures/non-APFS retain a safe fallback."""
    if platform.system() == "Darwin":
        result = subprocess.run(["cp", "-cR", str(source), str(destination)],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=180)
        if result.returncode == 0:
            return
        if destination.exists():
            shutil.rmtree(destination)
    shutil.copytree(source, destination, symlinks=True)


def validate_payload(roots):
    """Internal build symlinks are normal; links outside all lane roots are not."""
    for base in roots:
        if not base.is_dir():
            continue
        for directory, names, files in os.walk(base, followlinks=False):
            for name in names + files:
                path = Path(directory) / name
                if path.is_symlink():
                    target = os.readlink(path)
                    if os.path.isabs(target):
                        raise UnsafePath("absolute payload symlink")
                    normalized = Path(os.path.normpath(path.parent / target))
                    if not any(normalized.is_relative_to(root) for root in roots):
                        raise UnsafePath("payload symlink escapes lane")


def stage(root, lane, cache_identity=None, sources=None):
    if lane != "package":
        raise ValueError("stage is only valid for the package lane")
    source = safe_path(root, ".build")
    if not source.is_dir():
        raise ValueError("package build directory is missing")
    destination = safe_path(root, LANES[lane][0])
    remove_owned(root, LANES[lane][0])
    destination.parent.mkdir(parents=True, exist_ok=True)
    clone_tree(source, destination)
    prune(root, lane)
    return snapshot(root, lane, cache_identity, sources)


def restore(root, lane, cache_identity=None, sources=None):
    cache_identity = cache_identity or selected_identity(root, lane)
    try:
        roots = [safe_path(root, name) for name in LANES[lane]]
        nonempty = any(path.is_dir() and any(path.iterdir()) for path in roots)
        if not nonempty:
            return cold_fallback(root, lane, "no reusable payload")
        validate_payload(roots)
        raw = json.loads(manifest_path(root, lane).read_text())
        if not isinstance(raw, dict) or raw.get("version") != VERSION or raw.get("lane") != lane:
            raise ValueError("invalid metadata version/lane")
        if raw.get("prefix") != cache_identity["prefix"] or not isinstance(raw.get("files"), list) or not raw["files"]:
            raise ValueError("invalid metadata identity/files")
        allowed = (tracked_paths(root) if sources is None else set(sources)) | generated_paths(root)
        entries = []
        seen = set()
        # Validate the complete metadata before changing any source timestamp.
        for entry in raw["files"]:
            if not isinstance(entry, dict) or set(entry) != {"path", "sha256", "size", "mtime_ns"}:
                raise ValueError("invalid metadata entry")
            name = entry["path"]
            path = safe_path(root, name)
            if name in seen:
                raise ValueError("duplicate metadata path")
            seen.add(name)
            if not isinstance(entry["sha256"], str) or not re.fullmatch(r"[0-9a-f]{64}", entry["sha256"]):
                raise ValueError("invalid content checksum")
            if any(type(entry[key]) is not int or entry[key] < 0 for key in ("size", "mtime_ns")):
                raise ValueError("invalid file metadata")
            if entry["mtime_ns"] > 2**63 - 1:
                raise ValueError("timestamp outside signed nanosecond range")
            if name in allowed and path.exists():
                if not path.is_file():
                    raise UnsafePath("source is not a regular file")
                entries.append((path, entry))
        if lane == "package":
            remove_owned(root, ".build")
            clone_tree(roots[0], safe_path(root, ".build"))
        restored = 0
        for path, entry in entries:
            current = path.stat()
            if current.st_size == entry["size"] and digest(path) == entry["sha256"]:
                os.utime(path, ns=(current.st_atime_ns, entry["mtime_ns"]), follow_symlinks=False)
                restored += 1
        return {"cold_fallback": False, "restored_files": restored}
    except (OSError, ValueError, TypeError, KeyError) as error:
        return cold_fallback(root, lane, str(error))


def prune(root, lane):
    removed = []
    for relative in LANES[lane]:
        base = safe_path(root, relative)
        if not base.exists():
            continue
        for directory, names, files in os.walk(base, followlinks=False):
            # Dependency source checkouts are immutable build inputs, not runtime fixtures.
            if Path(directory).name in ("checkouts", "repositories"):
                names[:] = []
                continue
            for name in list(names):
                path = Path(directory) / name
                relative_parts = path.relative_to(base).parts
                compiler_index = (
                    name == "index" and Path(directory).name in ("debug", "release")
                    and not path.is_symlink() and not (path / "store").is_symlink()
                    and (path / "store").is_dir()
                    and not any(part.endswith((".app", ".bundle", ".framework", ".xctest"))
                                for part in relative_parts)
                )
                if name in PRUNED_DIRECTORIES or compiler_index or name.endswith((".xcresult", ".xctest")):
                    rel = path.relative_to(root).as_posix()
                    remove_owned(root, rel)
                    removed.append(rel)
                    names.remove(name)
                elif path.is_symlink():
                    names.remove(name)
            for name in files:
                if name.endswith((".xctestrun", ".profraw", ".log", ".xcactivitylog")):
                    rel = (Path(directory) / name).relative_to(root).as_posix()
                    remove_owned(root, rel)
                    removed.append(rel)
    return {"pruned_entries": len(removed)}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("key", "snapshot", "stage", "restore", "prune"))
    parser.add_argument("--lane", required=True, choices=LANES)
    args = parser.parse_args(argv)
    root = Path(__file__).resolve().parents[1]
    try:
        if args.command == "key":
            result = identity(root, args.lane)
            if os.environ.get("GITHUB_OUTPUT"):
                with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                    for name, value in result.items():
                        output.write(f"{name}={value}\n")
        else:
            result = globals()[args.command](root, args.lane)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"CI build cache: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
