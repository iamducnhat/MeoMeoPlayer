import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[2]
HELPER_PATH = REPO_ROOT / "GuestOS/navigation/apply-quickstep-hidden-navigation.py"
PATCH_PATH = REPO_ROOT / "GuestOS/navigation/quickstep-hidden-navigation.patch"


def load_helper():
    spec = importlib.util.spec_from_file_location("quickstep_navigation_helper", HELPER_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load {HELPER_PATH}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


class QuickstepNavigationPatchTests(unittest.TestCase):
    def test_patch_has_one_guard_after_dispose_and_leaves_existing_monitor_logic(self):
        patch = PATCH_PATH.read_text(encoding="utf-8")
        self.assertEqual(patch.count("--- a/"), 1)
        self.assertEqual(patch.count("+++ b/"), 1)
        self.assertEqual(patch.count("@@"), 2)
        self.assertLess(
            patch.index("disposeEventHandlers(\"Initializing input monitor due to: \" + reason);"),
            patch.index("getResources().getBoolean(com.android.internal.R.bool.config_showNavigationBar)"),
        )
        self.assertIn("RecentsAnimationDeviceState deviceState", patch)

    def test_helper_applies_exact_guard_and_is_idempotent(self):
        helper = load_helper()
        project_relative = helper.LAUNCHER_PROJECT
        source_relative = helper.SOURCE_RELATIVE

        with tempfile.TemporaryDirectory() as temporary:
            aosp_root = Path(temporary)
            launcher_root = aosp_root / project_relative
            source_path = launcher_root / source_relative
            source_path.parent.mkdir(parents=True)
            # Keep the reviewed patch line location while avoiding a giant
            # AOSP fixture in the repository. The helper still verifies the
            # exact baseline blob and before/after hashes for this fixture.
            source_lines = [f"// fixture filler {line}\n" for line in range(1, 851)]
            source_lines.extend(
                [
                    "\n",
                    "    private void initInputMonitor(String reason) {\n",
                    '        disposeEventHandlers("Initializing input monitor due to: " + reason);\n',
                    "        RecentsAnimationDeviceState deviceState = mDeviceStateRepository.get(DEFAULT_DISPLAY);\n",
                    "        if (deviceState.isButtonNavMode()\n",
                    "                && !deviceState.supportsAssistantGestureInButtonNav()\n",
                    "                && (mTrackpadsConnected.isEmpty())) {\n",
                    "            return;\n",
                    "        }\n",
                    "    }\n",
                ]
            )
            source_path.write_text("".join(source_lines), encoding="utf-8")

            subprocess.run(["git", "-C", str(launcher_root), "init", "--quiet"], check=True)
            subprocess.run(
                ["git", "-C", str(launcher_root), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(launcher_root), "config", "user.name", "Quickstep Test"],
                check=True,
            )
            subprocess.run(["git", "-C", str(launcher_root), "add", str(source_relative)], check=True)
            subprocess.run(
                ["git", "-C", str(launcher_root), "commit", "--quiet", "-m", "fixture"],
                check=True,
            )

            before_sha = sha256(source_path)
            self.assertEqual(before_sha, hashlib.sha256(source_path.read_bytes()).hexdigest())
            baseline_blob = subprocess.check_output(
                ["git", "-C", str(launcher_root), "rev-parse", f"HEAD:{source_relative}"],
                text=True,
            ).strip()

            # Derive the fixture's expected after hash by applying the same
            # reviewed patch to a disposable copy before invoking the helper.
            expected_after_path = aosp_root / "fixture-after.java"
            shutil.copy2(source_path, expected_after_path)
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-p1",
                    "-d",
                    str(aosp_root),
                ],
                input=PATCH_PATH.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            # The patch target above is the AOSP-shaped path, so use a second
            # disposable AOSP-shaped fixture for the expected hash.
            patched_source = launcher_root / source_relative
            expected_after_sha = sha256(patched_source)
            # Restore the baseline before exercising the helper.
            source_path.write_bytes(
                subprocess.check_output(["git", "-C", str(launcher_root), "show", f"HEAD:{source_relative}"])
            )

            helper.LAUNCHER_PROJECT_REVISION = subprocess.check_output(
                ["git", "-C", str(launcher_root), "rev-parse", "HEAD"], text=True
            ).strip()
            helper.SOURCE_BLOB_SHA1 = baseline_blob
            helper.SOURCE_BEFORE_SHA256 = before_sha
            helper.SOURCE_AFTER_SHA256 = expected_after_sha

            report = aosp_root / "receipt.json"
            first = helper.apply_patch(aosp_root, report)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(json.loads(report.read_text())["runtime_verified"], False)
            first_contents = source_path.read_text(encoding="utf-8")
            self.assertIn("config_showNavigationBar", first_contents)
            self.assertLess(
                first_contents.index("disposeEventHandlers"),
                first_contents.index("config_showNavigationBar"),
            )
            self.assertIn("mTrackpadsConnected.isEmpty()", first_contents)

            second = helper.apply_patch(aosp_root, report)
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(source_path.read_text(encoding="utf-8"), first_contents)

    def test_build_script_applies_and_exports_the_source_receipt(self):
        source = (REPO_ROOT / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        sync_end = source.index("repo sync -c --no-clone-bundle --no-tags")
        helper_call = source.index('log "applying the pinned Quickstep hidden-navigation source guard"')
        build_start = source.index("\nrun_sepolicy_neverallows\n", sync_end)
        self.assertGreater(helper_call, sync_end)
        self.assertLess(helper_call, build_start)
        self.assertIn("--fuzz=0", (REPO_ROOT / "GuestOS/navigation/apply-quickstep-hidden-navigation.py").read_text())
        self.assertIn("meomeoplayer-quickstep-hidden-navigation-patch.json", source)
        self.assertIn("quickstep-navigation-patch-report-export", source)


if __name__ == "__main__":
    unittest.main()
