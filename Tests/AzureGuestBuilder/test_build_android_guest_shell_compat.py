#!/usr/bin/env python3
"""Offline regression test for the AOSP nounset compatibility boundary."""

from __future__ import annotations

import os
import hashlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
BUILDER = ROOT / "Scripts" / "build-android-guest.sh"
BEGIN = "# BEGIN AOSP_NOUNSET_COMPAT"
END = "# END AOSP_NOUNSET_COMPAT"
PRODUCT_BEGIN = "# BEGIN PRODUCT_OUT_NORMALIZATION"
PRODUCT_END = "# END PRODUCT_OUT_NORMALIZATION"
SEPOLICY_BEGIN = "# BEGIN SELINUX_NEVERALLOW_GATE"
SEPOLICY_END = "# END SELINUX_NEVERALLOW_GATE"
STAGING_BEGIN = "# BEGIN OWNED_SOURCE_STAGING"
STAGING_END = "# END OWNED_SOURCE_STAGING"
TIMESTAMP_BEGIN = "# BEGIN OWNED_SOURCE_TIMESTAMPS"
TIMESTAMP_END = "# END OWNED_SOURCE_TIMESTAMPS"


def helper_from_builder() -> str:
    source = BUILDER.read_text(encoding="utf-8")
    start = source.index(BEGIN)
    end = source.index(END, start) + len(END)
    return source[start:end]


def product_normalizer_from_builder() -> str:
    source = BUILDER.read_text(encoding="utf-8")
    start = source.index(PRODUCT_BEGIN)
    end = source.index(PRODUCT_END, start) + len(PRODUCT_END)
    return source[start:end]


def sepolicy_gate_from_builder() -> str:
    source = BUILDER.read_text(encoding="utf-8")
    start = source.index(SEPOLICY_BEGIN)
    end = source.index(SEPOLICY_END, start) + len(SEPOLICY_END)
    return source[start:end]


def staging_from_builder() -> str:
    source = BUILDER.read_text(encoding="utf-8")
    start = source.index(STAGING_BEGIN)
    end = source.index(STAGING_END, start) + len(STAGING_END)
    return source[start:end]


def timestamps_from_builder() -> str:
    source = BUILDER.read_text(encoding="utf-8")
    start = source.index(TIMESTAMP_BEGIN)
    end = source.index(TIMESTAMP_END, start) + len(TIMESTAMP_END)
    return source[start:end]


def source_snapshot(path: Path) -> dict[str, tuple[int, str, str | None]]:
    """Capture mode and content without following links in an input tree."""
    snapshot: dict[str, tuple[int, str, str | None]] = {}
    for current, directories, files in os.walk(path, followlinks=False):
        current_path = Path(current)
        for name in sorted(directories + files):
            item = current_path / name
            relative = str(item.relative_to(path))
            stat_result = item.lstat()
            kind = "directory" if item.is_dir() else "file" if item.is_file() else "other"
            digest = hashlib.sha256(item.read_bytes()).hexdigest() if kind == "file" else None
            snapshot[relative] = (stat_result.st_mode & 0o7777, kind, digest)
    return snapshot


def freeze_tree_readonly(path: Path) -> None:
    for item in sorted(path.rglob("*"), key=lambda value: len(value.parts), reverse=True):
        os.chmod(item, 0o555 if item.is_dir() else 0o444)
    os.chmod(path, 0o555)


class AOSPShellCompatibilityTests(unittest.TestCase):
    def test_owned_source_staging_preserves_frozen_inputs_and_reopens_managed_destination(self) -> None:
        staging = staging_from_builder()
        timestamps = timestamps_from_builder()
        fixture = f"""#!/usr/bin/env bash
set -Eeuo pipefail
die() {{ printf 'fixture: %s\\n' "$*" >&2; exit 1; }}
{timestamps}
{staging}
stage_owned_sources "$1" "$2" "$3" "$4" fixture-tag
"""
        with tempfile.TemporaryDirectory(prefix="meomeo-stage-permissions-") as directory:
            root = Path(directory)
            overlay = root / "overlay"
            home = root / "home"
            guest_root = root / "root"
            destination = root / "aosp" / "device" / "meomeo" / "meomeo_arm64"
            for source in (overlay, home, guest_root):
                (source / "nested").mkdir(parents=True)
                (source / "nested" / "source.txt").write_text(f"{source.name}-source\\n", encoding="utf-8")
            (home / "AndroidManifest.xml").write_text("<manifest/>\\n", encoding="utf-8")
            (guest_root / "protocol" / "meomeo_root_protocol.h").parent.mkdir()
            (guest_root / "protocol" / "meomeo_root_protocol.h").write_text("#define FIXTURE 1\\n", encoding="utf-8")
            for source in (overlay, home, guest_root):
                for item in source.rglob("*"):
                    os.chmod(item, 0o555 if item.is_dir() else 0o444)
                os.chmod(source, 0o555)
            before = {str(source): source_snapshot(source) for source in (overlay, home, guest_root)}

            script = root / "stage.sh"
            script.write_text(fixture, encoding="utf-8")
            script.chmod(0o700)
            first = subprocess.run(
                ["/bin/bash", str(script), str(destination), str(overlay), str(home), str(guest_root)],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(first.returncode, 0, first.stdout)

            # The transport freezes staged source modes between runs.  The
            # second invocation must make the marked product writable before
            # removing it, then recreate writable Home/Root trees.
            freeze_tree_readonly(destination)
            second = subprocess.run(
                ["/bin/bash", str(script), str(destination), str(overlay), str(home), str(guest_root)],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(second.returncode, 0, second.stdout)
            self.assertTrue((destination / "MeoMeoHome" / "AndroidManifest.xml").is_file())
            self.assertTrue((destination / "MeoMeoRoot" / "protocol" / "meomeo_root_protocol.h").is_file())
            self.assertIn("managed-by=MeoMeoPlayer", (destination / ".meomeoplayer-managed").read_text(encoding="utf-8"))
            for item in destination.rglob("*"):
                mode = item.stat().st_mode
                if item.is_dir():
                    self.assertTrue(mode & 0o700 == 0o700, item)
                elif item.is_file():
                    self.assertTrue(mode & 0o600 == 0o600, item)
            for source in (overlay, home, guest_root):
                self.assertEqual(source_snapshot(source), before[str(source)])

            # A symlink at the managed root is rejected even when dangling.
            symlink_destination = root / "aosp" / "device" / "meomeo" / "symlinked"
            symlink_destination.parent.mkdir(parents=True, exist_ok=True)
            symlink_destination.symlink_to(root / "missing-target", target_is_directory=True)
            rejected = subprocess.run(
                ["/bin/bash", str(script), str(symlink_destination), str(overlay), str(home), str(guest_root)],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertNotEqual(rejected.returncode, 0, rejected.stdout)
            self.assertIn("symlink", rejected.stdout)

    @unittest.skipUnless(shutil.which("ninja"), "requires Ninja for incremental dependency regression")
    def test_epoch_sources_invalidate_cached_ninja_output_after_owned_staging(self) -> None:
        builder = BUILDER.read_text(encoding="utf-8")
        start = builder.index("# BEGIN OWNED_SOURCE_TIMESTAMPS")
        end = builder.index("# END OWNED_SOURCE_TIMESTAMPS", start)
        helper = builder[start:end]
        self.assertIn('refresh_staged_source_timestamps "$staged_device_dir"', builder)
        with tempfile.TemporaryDirectory(prefix="meomeo-epoch-cache-") as directory:
            root = Path(directory)
            source = root / "transport"
            staged = root / "device"
            source.mkdir()
            staged.mkdir()
            policy = source / "policy.te"
            policy.write_text("old-policy\n", encoding="utf-8")
            os.utime(policy, ns=(0, 0))
            shutil.copy2(policy, staged / policy.name)
            (root / "build.ninja").write_text(
                "rule policy\n  command = cp $in $out\nbuild generated.conf: policy device/policy.te\n",
                encoding="utf-8",
            )

            def build() -> None:
                subprocess.run([shutil.which("ninja"), "-f", "build.ninja"], cwd=root, check=True, capture_output=True)

            build()
            policy.write_text("new-guarded-policy\n", encoding="utf-8")
            os.utime(policy, ns=(0, 0))
            shutil.copy2(policy, staged / policy.name)
            build()
            # This reproduces the real failure: changed content with epoch
            # mtime leaves Ninja's generated policy stale until staging refresh.
            self.assertEqual((root / "generated.conf").read_text(), "old-policy\n")
            subprocess.run(
                ["/bin/bash", "-c", helper + '\nrefresh_staged_source_timestamps "$1"', "fixture", str(staged)],
                check=True,
            )
            build()
            self.assertEqual((root / "generated.conf").read_text(), "new-guarded-policy\n")
            self.assertEqual(policy.stat().st_mtime_ns, 0)
            self.assertEqual((staged / policy.name).read_bytes(), policy.read_bytes())

    def test_scoped_wrapper_sources_and_calls_aosp_with_nounset_restored(self) -> None:
        helper = helper_from_builder()
        fixture = f"""#!/usr/bin/env bash
set -Eeuo pipefail
{helper}
unset AOSP_OPTIONAL_UNSET AOSP_FUNCTION_UNSET AOSP_ENV_EXPORTED AOSP_FUNCTION_EXPORTED
fake_env="$(mktemp)"
trap 'rm -f "$fake_env"' EXIT
cat > "$fake_env" <<'ENV'
# envsetup-style top-level read of an optional unset variable.
AOSP_OPTIONAL_OBSERVED="$AOSP_OPTIONAL_UNSET"
export AOSP_ENV_EXPORTED="from-envsetup"
aosp_fixture_function() {{
    AOSP_FUNCTION_OPTIONAL="$AOSP_FUNCTION_UNSET"
    export AOSP_FUNCTION_EXPORTED="from-function"
}}
ENV
# source and function calls must execute in this shell so definitions/exports persist.
aosp_with_nounset_disabled source "$fake_env"
aosp_with_nounset_disabled aosp_fixture_function
[[ "$AOSP_ENV_EXPORTED" == from-envsetup ]]
[[ "$AOSP_FUNCTION_EXPORTED" == from-function ]]
case "$-" in *u*) ;; *) exit 21 ;; esac
if aosp_with_nounset_disabled bash -c 'exit 37'; then
    exit 22
else
    status=$?
fi
[[ "$status" -eq 37 ]]
case "$-" in *u*) ;; *) exit 23 ;; esac
printf 'compat-ok\\n'
"""
        with tempfile.TemporaryDirectory(prefix="meomeo-aosp-shell-") as directory:
            script = Path(directory) / "fixture.sh"
            script.write_text(fixture, encoding="utf-8")
            script.chmod(0o700)
            result = subprocess.run(
                ["/bin/bash", str(script)],
                cwd=ROOT,
                env={**os.environ, "AOSP_OPTIONAL_UNSET": "", "AOSP_FUNCTION_UNSET": ""},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("compat-ok", result.stdout)


    def test_product_out_accepts_aosp_relative_and_canonical_absolute_but_rejects_escape(self) -> None:
        function = product_normalizer_from_builder()
        fixture = f"""#!/usr/bin/env bash
set -Eeuo pipefail
{function}
root="$1"
bad_root="$2"
expected="$root/out/target/product/emu64a"
relative="$(normalize_product_out out/target/product/emu64a "$root" emu64a)"
absolute="$(normalize_product_out "$expected" "$root" emu64a)"
[[ "$relative" == "$expected" ]]
[[ "$absolute" == "$expected" ]]
if normalize_product_out out/target/product/../escape "$root" emu64a; then exit 31; fi
if normalize_product_out /tmp/unrelated-product-output "$root" emu64a; then exit 32; fi
if normalize_product_out out/target/product/escape "$root" emu64a; then exit 33; fi
if normalize_product_out out/target/product/emu64a "$bad_root" emu64a; then exit 34; fi
printf 'product-path-ok\n'
"""
        with tempfile.TemporaryDirectory(prefix="meomeo-product-out-") as directory:
            root = Path(directory) / "aosp"
            expected = root / "out" / "target" / "product" / "emu64a"
            expected.mkdir(parents=True)
            outside = root / "outside"
            outside.mkdir()
            escape = expected.parent / "escape"
            escape.symlink_to(outside, target_is_directory=True)
            bad_root = Path(directory) / "aosp-with-out-link"
            bad_root.mkdir()
            outside_out = Path(directory) / "outside-out" / "target" / "product" / "emu64a"
            outside_out.mkdir(parents=True)
            (bad_root / "out").symlink_to(outside_out.parents[2], target_is_directory=True)
            fake_bin = Path(directory) / "bin"
            fake_bin.mkdir()
            # macOS realpath lacks GNU -e/-m; the production builder runs on
            # Linux, so provide equivalent deterministic flags for this shell
            # fixture without weakening the production command.
            fake_realpath = fake_bin / "realpath"
            fake_realpath.write_text(
                "#!/usr/bin/env python3\n"
                "import os, sys\n"
                "args = [a for a in sys.argv[1:] if a != '--']\n"
                "must_exist = '-e' in args\n"
                "args = [a for a in args if a not in ('-e', '-m')]\n"
                "path = args[-1]\n"
                "if must_exist and not os.path.exists(path): raise SystemExit(1)\n"
                "print(os.path.realpath(path))\n",
                encoding="utf-8",
            )
            fake_realpath.chmod(0o700)
            script = Path(directory) / "fixture.sh"
            script.write_text(fixture, encoding="utf-8")
            script.chmod(0o700)
            result = subprocess.run(
                ["/bin/bash", str(script), str(root), str(bad_root)],
                cwd=ROOT,
                env={**os.environ, "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("product-path-ok", result.stdout)

    def test_product_output_provenance_records_normalized_path(self) -> None:
        source = BUILDER.read_text(encoding="utf-8")
        self.assertIn("printf 'product_out_aosp=%s\\n' \"$PRODUCT_OUT_RAW\"", source)
        self.assertIn("printf 'product_out=%s\\n' \"$PRODUCT_OUT\"", source)

    def test_safety_center_receipt_is_exported_after_product_out_and_in_artifact_inventory(self) -> None:
        source = BUILDER.read_text(encoding="utf-8")
        product_ready = '[[ -d "$PRODUCT_OUT" ]] || die "build returned without creating product output directory: ${PRODUCT_OUT}"'
        export_marker = 'SAFETY_CENTER_PATCH_EXPORT="${PRODUCT_OUT}/meomeoplayer-safety-center-patch.json"'
        self.assertLess(source.index(product_ready), source.index(export_marker))
        self.assertLess(source.index(export_marker), source.index('OVERLAY_HASHES="${PRODUCT_OUT}/meomeoplayer-source.sha256"'))
        self.assertIn("printf 'safety_center_patch_report_export=%s\\n' \"$SAFETY_CENTER_PATCH_EXPORT\"", source)
        self.assertIn("printf 'safety_center_patch_report_export_sha256=%s\\n' \"$SAFETY_CENTER_PATCH_EXPORT_SHA256\"", source)

        inventory_start = source.index(': > "$ARTIFACT_HASHES"')
        inventory_end = source.index('[[ -s "$ARTIFACT_HASHES" ]]', inventory_start)
        self.assertIn("meomeoplayer-safety-center-patch.json", source[inventory_start:inventory_end])

        export_start = source.index("# Keep the exact source-patch receipt beside the exported product evidence.")
        # Keep this fixture focused on the Safety Center block.  The builder
        # now exports the volume-panel receipt immediately afterward;
        # stop before that block so its separately initialized production
        # variables are not accidentally required by this Safety Center test.
        # The Quickstep and later SystemUI blocks remain outside the fixture
        # for the same reason.
        export_end = source.index("\n\nVOLUME_PANEL_PATCH_EXPORT=", export_start)
        export_block = source[export_start:export_end]
        fixture = f"""#!/usr/bin/env bash
set -Eeuo pipefail
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
PRODUCT_OUT="$1"
SAFETY_CENTER_PATCH_REPORT="$2"
SAFETY_CENTER_PATCH_REPORT_SHA256="$(sha256sum "$SAFETY_CENTER_PATCH_REPORT" | awk '{{print $1}}')"
{export_block}
cmp -s "$SAFETY_CENTER_PATCH_REPORT" "$SAFETY_CENTER_PATCH_EXPORT"
printf '%s\\n' "$SAFETY_CENTER_PATCH_EXPORT_SHA256"
"""
        with tempfile.TemporaryDirectory(prefix="meomeo-safety-center-export-") as directory:
            root = Path(directory)
            product_out = root / "out" / "target" / "product" / "emu64a"
            product_out.mkdir(parents=True)
            report = root / "raw-report.json"
            report.write_text('{"schema":"fixture"}\\n', encoding="utf-8")
            script = root / "fixture.sh"
            script.write_text(fixture, encoding="utf-8")
            script.chmod(0o700)
            result = subprocess.run(
                ["/bin/bash", str(script), str(product_out), str(report)],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout)
            exported = product_out / "meomeoplayer-safety-center-patch.json"
            self.assertEqual(exported.read_bytes(), report.read_bytes())
            self.assertEqual(result.stdout.strip(), hashlib.sha256(exported.read_bytes()).hexdigest())

    def test_neverallow_gate_stops_before_full_image_build_and_passes_cleanly(self) -> None:
        helper = helper_from_builder()
        gate = sepolicy_gate_from_builder()
        fixture = f"""#!/usr/bin/env bash
set -Eeuo pipefail
CALL_LOG="$1"
FULL_BUILD_MARKER="$2"
JOBS=2
TARGET_PRODUCT=meomeo_arm64
TARGET_DEVICE=emu64a
log() {{ printf 'log: %s\\n' "$*" >&2; }}
die() {{ printf 'die: %s\\n' "$*" >&2; exit 1; }}
{helper}
{gate}
m() {{
    printf '%s\\n' "$*" >> "$CALL_LOG"
    if [[ "${{POLICY_RESULT:-}}" == fail ]] || {{ [[ "${{POLICY_RESULT:-}}" == full_fail ]] && [[ "$*" == *" selinux_policy" ]]; }}; then
        printf 'synthetic neverallow violation\\n' >&2
        return 17
    fi
}}
run_sepolicy_neverallows
printf 'FULL_IMAGE_BUILD\\n' > "$FULL_BUILD_MARKER"
"""
        with tempfile.TemporaryDirectory(prefix="meomeo-neverallow-") as directory:
            directory_path = Path(directory)
            script = directory_path / "fixture.sh"
            script.write_text(fixture, encoding="utf-8")
            script.chmod(0o700)

            failed_log = directory_path / "failed.calls"
            failed_marker = directory_path / "failed.image"
            failed = subprocess.run(
                ["/bin/bash", str(script), str(failed_log), str(failed_marker)],
                cwd=ROOT,
                env={**os.environ, "POLICY_RESULT": "fail"},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertNotEqual(failed.returncode, 0, failed.stdout)
            self.assertIn("//system/sepolicy:sepolicy_neverallows", failed.stdout)
            self.assertIn("exit 17", failed.stdout)
            self.assertFalse(failed_marker.exists(), failed.stdout)
            self.assertEqual(failed_log.read_text(encoding="utf-8").splitlines(), ["-j2 sepolicy_neverallows"])

            passed_log = directory_path / "passed.calls"
            passed_marker = directory_path / "passed.image"
            passed = subprocess.run(
                ["/bin/bash", str(script), str(passed_log), str(passed_marker)],
                cwd=ROOT,
                env={**os.environ, "POLICY_RESULT": "pass"},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(passed.returncode, 0, passed.stdout)
            self.assertTrue(passed_marker.exists(), passed.stdout)
            self.assertEqual(passed_log.read_text(encoding="utf-8").splitlines(), ["-j2 sepolicy_neverallows", "-j2 selinux_policy"])

            full_failed_log = directory_path / "full-failed.calls"
            full_failed_marker = directory_path / "full-failed.image"
            full_failed = subprocess.run(
                ["/bin/bash", str(script), str(full_failed_log), str(full_failed_marker)],
                cwd=ROOT,
                env={**os.environ, "POLICY_RESULT": "full_fail"},
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertNotEqual(full_failed.returncode, 0, full_failed.stdout)
            self.assertIn("//system/sepolicy:selinux_policy", full_failed.stdout)
            self.assertFalse(full_failed_marker.exists(), full_failed.stdout)
            self.assertEqual(full_failed_log.read_text(encoding="utf-8").splitlines(), ["-j2 sepolicy_neverallows", "-j2 selinux_policy"])

        source = BUILDER.read_text(encoding="utf-8")
        gate_call = source.index("run_sepolicy_neverallows\n\n# `droid`")
        image_targets = source.index("BUILD_GOALS=(")
        self.assertLess(gate_call, image_targets)
        self.assertNotIn("SELINUX_IGNORE_NEVERALLOWS", gate)
        self.assertIn("m -j\"$JOBS\" sepolicy_neverallows", gate)

    def test_aosp_calls_are_inside_compatibility_wrapper(self) -> None:
        source = BUILDER.read_text(encoding="utf-8")
        self.assertIn("aosp_with_nounset_disabled source build/envsetup.sh", source)
        self.assertIn("aosp_with_nounset_disabled lunch", source)
        self.assertIn("aosp_with_nounset_disabled m -j", source)
        self.assertGreaterEqual(source.count("aosp_with_nounset_disabled get_build_var"), 5)


if __name__ == "__main__":
    unittest.main()
