"""Cache metadata tests use disposable files and mocked tools, never builds or user state."""
import copy
import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest import mock


SPEC = importlib.util.spec_from_file_location(
    "harc_ci_build_cache", Path(__file__).parents[1] / "ci-build-cache.py")
CACHE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CACHE)


class BuildCacheTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="harc-cache-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name) / "repo"
        self.root.mkdir()
        for name in CACHE.RECIPE_FILES:
            self.write(name, "recipe input\n")
        self.write("project.yml", "targets:\n  Harc:\n    info:\n      path: HarcApp/Info.plist\n")
        self.write("source.swift", "let original = 1\n")
        self.sources = {"source.swift", "Package.resolved", "project.yml"}
        patcher = mock.patch.object(CACHE, "tracked_paths", return_value=self.sources)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write(self, name, value="object"):
        target = self.root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(value)
        return target

    def cache_identity(self, lane="package"):
        return CACHE.keys({"lane": lane, "toolchain": "fixture"}, "a" * 40)

    def payload(self, lane="package"):
        return self.write(CACHE.LANES[lane][0] + "/module.o")

    def snapshot(self, lane="package"):
        self.payload(lane)
        return CACHE.snapshot(self.root, lane, self.cache_identity(lane))

    def metadata(self, lane="package"):
        return self.root / f".ci-cache/{lane}/source-mtimes.json"

    def restore(self, lane="package"):
        return CACHE.restore(self.root, lane, self.cache_identity(lane))

    def test_matching_bytes_restore_mtime_without_restoring_source_bytes(self):
        source = self.root / "source.swift"
        old = 1_700_000_000_123_456_789
        os.utime(source, ns=(old, old))
        self.snapshot()
        newer = old + 10_000_000_000
        os.utime(source, ns=(newer, newer))
        result = self.restore()
        self.assertFalse(result["cold_fallback"])
        self.assertEqual(source.stat().st_mtime_ns, old)
        self.assertEqual(source.read_text(), "let original = 1\n")
        self.assertEqual((self.root / ".build/module.o").read_text(), "object")

    def test_same_size_edit_keeps_current_bytes_and_timestamp(self):
        self.snapshot()
        source = self.root / "source.swift"
        source.write_text("let original = 2\n")
        current = source.stat().st_mtime_ns
        self.assertFalse(self.restore()["cold_fallback"])
        self.assertEqual(source.read_text(), "let original = 2\n")
        self.assertEqual(source.stat().st_mtime_ns, current)

    def test_deleted_source_is_not_recreated_and_new_source_is_untouched(self):
        self.snapshot()
        (self.root / "source.swift").unlink()
        new = self.write("new.swift", "new source")
        self.sources.add("new.swift")
        current = new.stat().st_mtime_ns
        self.assertFalse(self.restore()["cold_fallback"])
        self.assertFalse((self.root / "source.swift").exists())
        self.assertEqual(new.stat().st_mtime_ns, current)

    def test_explicit_generated_project_and_plist_are_recorded(self):
        self.write("Harc.xcodeproj/project.pbxproj", "generated project")
        self.write("HarcApp/Info.plist", "generated plist")
        self.write("untracked-private-fixture.json", "not a cache source")
        self.snapshot()
        names = {e["path"] for e in json.loads(self.metadata().read_text())["files"]}
        self.assertIn("Harc.xcodeproj/project.pbxproj", names)
        self.assertIn("HarcApp/Info.plist", names)
        self.assertNotIn("untracked-private-fixture.json", names)

    def test_snapshot_skips_tracked_symlink_without_following_it(self):
        outside = Path(self.temporary.name) / "outside"
        outside.write_text("outside")
        (self.root / "source.swift").unlink()
        (self.root / "source.swift").symlink_to(outside)
        self.snapshot()
        names = {e["path"] for e in json.loads(self.metadata().read_text())["files"]}
        self.assertNotIn("source.swift", names)
        self.assertEqual(outside.read_text(), "outside")

    def test_snapshot_does_not_follow_predictable_temporary_file_symlink(self):
        outside = Path(self.temporary.name) / "outside"
        outside.write_text("preserve")
        self.payload()
        self.metadata().with_suffix(".tmp").symlink_to(outside)
        self.snapshot()
        self.assertEqual(outside.read_text(), "preserve")
        self.assertTrue(self.metadata().is_file())

    def test_missing_metadata_discards_only_lane_regenerable_state(self):
        self.payload()
        self.write(".build/stale.o")
        unrelated = self.write(".ci-cache/mobile/DerivedData/keep.o")
        source = (self.root / "source.swift").read_bytes()
        self.assertTrue(self.restore()["cold_fallback"])
        self.assertFalse((self.root / CACHE.LANES["package"][0]).exists())
        self.assertFalse((self.root / ".build").exists())
        self.assertTrue(unrelated.exists())
        self.assertEqual((self.root / "source.swift").read_bytes(), source)

    def test_invalid_entry_is_validated_before_any_source_timestamp_change(self):
        self.snapshot()
        metadata = json.loads(self.metadata().read_text())
        bad = copy.deepcopy(metadata["files"][0])
        bad["path"] = "../outside"
        metadata["files"].append(bad)
        self.metadata().write_text(json.dumps(metadata))
        source = self.root / "source.swift"
        now = source.stat().st_mtime_ns + 20_000_000_000
        os.utime(source, ns=(now, now))
        outside = Path(self.temporary.name) / "outside"
        outside.write_text("preserve")
        self.assertTrue(self.restore()["cold_fallback"])
        self.assertEqual(source.stat().st_mtime_ns, now)
        self.assertEqual(outside.read_text(), "preserve")

    def test_malformed_lane_identity_and_integer_types_fall_back_cold(self):
        for mutation in ("json", "lane", "prefix", "files", "bool", "negative", "wrong_path_type", "huge_time"):
            with self.subTest(mutation=mutation):
                self.snapshot()
                data = json.loads(self.metadata().read_text())
                if mutation == "lane": data["lane"] = "mobile"
                if mutation == "prefix": data["prefix"] = "other-"
                if mutation == "files": data["files"] = []
                if mutation == "bool": data["files"][0]["mtime_ns"] = True
                if mutation == "negative": data["files"][0]["size"] = -1
                if mutation == "wrong_path_type": data["files"][0]["path"] = []
                if mutation == "huge_time": data["files"][0]["mtime_ns"] = 2**100
                self.metadata().write_text("{broken" if mutation == "json" else json.dumps(data))
                self.assertTrue(self.restore()["cold_fallback"])

    def test_source_symlink_is_never_hashed_or_timestamped(self):
        self.snapshot()
        outside = Path(self.temporary.name) / "outside"
        outside.write_text("let original = 1\n")
        stamp = outside.stat().st_mtime_ns
        source = self.root / "source.swift"
        source.unlink()
        source.symlink_to(outside)
        self.assertTrue(self.restore()["cold_fallback"])
        self.assertTrue(source.is_symlink())
        self.assertEqual(outside.stat().st_mtime_ns, stamp)

    def test_metadata_symlink_is_unlinked_without_reading_or_deleting_target(self):
        self.payload()
        outside = Path(self.temporary.name) / "outside"
        outside.write_text("preserve")
        self.metadata().symlink_to(outside)
        self.assertTrue(self.restore()["cold_fallback"])
        self.assertFalse(self.metadata().is_symlink())
        self.assertEqual(outside.read_text(), "preserve")

    def test_bad_lane_root_also_clears_independent_helper_payload(self):
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        sentinel = outside / "keep"
        sentinel.write_text("preserve")
        self.write(".build-daemon/stale.o")
        (self.root / ".ci-cache").mkdir()
        (self.root / ".ci-cache/macos").symlink_to(outside, target_is_directory=True)
        self.assertTrue(self.restore("macos")["cold_fallback"])
        self.assertFalse((self.root / ".build-daemon").exists())
        self.assertFalse((self.root / ".ci-cache/macos").is_symlink())
        self.assertEqual(sentinel.read_text(), "preserve")

    def test_shared_cache_parent_symlink_fails_closed_without_outside_deletion(self):
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        sentinel = outside / "keep"
        sentinel.write_text("preserve")
        (self.root / ".ci-cache").symlink_to(outside, target_is_directory=True)
        with self.assertRaises(CACHE.UnsafePath):
            self.restore()
        self.assertEqual(sentinel.read_text(), "preserve")

    def test_empty_or_file_payload_obstructions_are_cleaned(self):
        for name in (".ci-cache/mobile", ".ci-cache/mobile/DerivedData"):
            with self.subTest(path=name):
                shutil.rmtree(self.root / ".ci-cache", ignore_errors=True)
                obstruction = self.write(name)
                self.assertTrue(self.restore("mobile")["cold_fallback"])
                self.assertFalse(obstruction.exists())

    def test_external_payload_symlink_is_rejected_without_following_it(self):
        self.snapshot()
        outside = Path(self.temporary.name) / "outside"
        outside.mkdir()
        sentinel = outside / "keep"
        sentinel.write_text("preserve")
        (self.root / CACHE.LANES["package"][0] / "escape").symlink_to(outside)
        self.assertTrue(self.restore()["cold_fallback"])
        self.assertEqual(sentinel.read_text(), "preserve")

    def test_stage_freezes_pre_boundary_package_state_and_prune_is_lane_local(self):
        self.write(".build/module.o", "pre-boundary")
        self.write(".build/test-diagnostics/private.log", "not cached")
        self.write(".build/HarcPackageTests.xctest/fixture.key", "not cached")
        self.write(".build/checkouts/dependency/Logs/source.swift", "dependency input")
        with mock.patch.object(CACHE.platform, "system", return_value="Linux"):
            CACHE.stage(self.root, "package", self.cache_identity())
        self.write(".build/module.o", "later boundary flags")
        staged = self.root / CACHE.LANES["package"][0]
        self.assertEqual((staged / "module.o").read_text(), "pre-boundary")
        self.assertFalse((staged / "test-diagnostics").exists())
        self.assertFalse((staged / "HarcPackageTests.xctest").exists())
        self.assertTrue((staged / "checkouts/dependency/Logs/source.swift").exists())
        self.assertTrue(self.metadata().is_file())
        self.write(str(staged.relative_to(self.root)) + "/Index.noindex/a")
        self.write(str(staged.relative_to(self.root)) + "/run.xctestrun")
        self.write(str(staged.relative_to(self.root)) + "/arm64-apple-macosx/debug/index/store/a")
        self.write(str(staged.relative_to(self.root)) + "/App.app/Contents/Resources/debug/index/store/keep")
        CACHE.prune(self.root, "package")
        self.assertFalse((staged / "Index.noindex").exists())
        self.assertFalse((staged / "run.xctestrun").exists())
        self.assertFalse((staged / "arm64-apple-macosx/debug/index").exists())
        self.assertTrue((staged / "App.app/Contents/Resources/debug/index/store/keep").exists())
        self.assertTrue((self.root / ".build/test-diagnostics/private.log").exists())

    def test_frozen_prefix_survives_post_build_lockfile_churn(self):
        prefix = self.cache_identity()["prefix"]
        self.payload()
        self.write("Package.resolved", "Xcode added Sparkle and originHash")
        with mock.patch.dict(os.environ, {"HARC_CI_CACHE_PREFIX": prefix}), \
                mock.patch.object(CACHE, "identity", side_effect=AssertionError("must not recompute")):
            CACHE.snapshot(self.root, "package")
            result = CACHE.restore(self.root, "package")
        self.assertFalse(result["cold_fallback"])
        self.assertEqual(json.loads(self.metadata().read_text())["prefix"], prefix)

    def test_keys_partition_strict_environment_and_keep_only_source_fallback(self):
        context = {"lane": "macos", "arch": "arm64", "os": "26", "xcode": "27A",
                   "swift": "6.2", "sdks": {"macosx": "27"}, "recipe": "pins+config",
                   "workspace": "/runner/repo", "xcodegen": "2.44"}
        baseline = CACHE.keys(context, "a" * 40)
        changed_source = CACHE.keys(context, "b" * 40)
        self.assertEqual(baseline["prefix"], changed_source["prefix"])
        self.assertNotEqual(baseline["key"], changed_source["key"])
        for field in context:
            changed = copy.deepcopy(context)
            changed[field] = "different"
            self.assertNotEqual(CACHE.keys(changed, "a" * 40)["prefix"], baseline["prefix"], field)
        with self.assertRaises(ValueError):
            CACHE.keys(context, "")

    def test_key_context_uses_recipe_bytes_and_actual_tool_outputs(self):
        def tool(_root, *args):
            return "actual:" + " ".join(args)
        with mock.patch.object(CACHE, "command", side_effect=tool):
            first = CACHE.key_context(self.root, "macos")
            self.write("Package.resolved", "different pins")
            second = CACHE.key_context(self.root, "macos")
            mobile = CACHE.key_context(self.root, "mobile")
        self.assertNotEqual(first["recipe"], second["recipe"])
        self.assertEqual(first["xcodegen"], "actual:xcodegen --version")
        self.assertIn("iphonesimulator", mobile["sdks"])
        (self.root / "Package.resolved").unlink()
        with self.assertRaises(FileNotFoundError):
            CACHE.key_context(self.root, "package")


if __name__ == "__main__":
    unittest.main()
