#!/usr/bin/env python3
"""Offline tests for the embedded Azure builder cloud-init bootstrap."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / "Packaging" / "AzureGuestBuilder.json"


def extract_bootstrap_script() -> str:
    """Extract the write_files shell body without requiring PyYAML."""
    template = json.loads(TEMPLATE.read_text(encoding="utf-8"))
    cloud_init = template["variables"]["cloudInitData"]
    lines = cloud_init.splitlines()
    content_line = next(i for i, line in enumerate(lines) if line.strip() == "content: |")
    runcmd_line = next(i for i, line in enumerate(lines[content_line + 1 :], content_line + 1) if line.strip() == "runcmd:")
    body = []
    for line in lines[content_line + 1 : runcmd_line]:
        body.append(line[6:] if line.startswith("      ") else line)
    return "\n".join(body) + "\n"


class AzureGuestBuilderBootstrapTests(unittest.TestCase):
    def test_template_uses_persistent_os_root_workspace(self) -> None:
        template = json.loads(TEMPLATE.read_text(encoding="utf-8"))
        variables = template["variables"]
        self.assertEqual(variables["osDiskSizeGB"], 1024)
        self.assertEqual(variables["osDiskType"], "StandardSSD_LRS")
        self.assertEqual(variables["workspacePath"], "/srv/meomeoplayer")
        self.assertEqual(variables["minimumWorkspaceFreeGiB"], 400)
        self.assertEqual(variables["guestBuildProfile"], "lightweight")
        self.assertEqual(variables["guestBuildProfileVersion"], "meomeoplayer.aosp.lightweight.v1")
        self.assertEqual(template["parameters"]["guestBuildProfile"]["defaultValue"], "lightweight")
        self.assertEqual(template["parameters"]["guestBuildProfile"]["allowedValues"], ["lightweight"])
        script = extract_bootstrap_script()
        self.assertIn("WORKSPACE=/srv/meomeoplayer", script)
        self.assertIn('[[ "$MOUNT_SOURCE" == "$ROOT_SOURCE" ]]', script)
        self.assertIn("persistent OS/root filesystem", script)
        self.assertIn("MIN_FREE_GIB=400", script)
        self.assertNotIn("/mnt/meomeoplayer", script)
        self.assertNotIn("resource disk", script.lower())

    def test_lightweight_profile_tags_keep_root_store_and_adb_contract_explicit(self) -> None:
        template = json.loads(TEMPLATE.read_text(encoding="utf-8"))
        vm = next(resource for resource in template["resources"]
                  if resource["type"] == "Microsoft.Compute/virtualMachines")
        self.assertEqual(vm["tags"]["build-profile"], "lightweight")
        self.assertEqual(vm["tags"]["profile-version"], "meomeoplayer.aosp.lightweight.v1")
        metadata = template["metadata"]
        self.assertIn("root", metadata["guestBuildProfileContract"])
        self.assertIn("Play Store/GMS", metadata["guestBuildProfileContract"])
        self.assertIn("ADB", metadata["guestBuildProfileContract"])

    def test_shutdown_schedule_uses_azure_required_compute_vm_identifier(self) -> None:
        # Azure rejects an arbitrary schedule name with InvalidScheduleId,
        # even when ARM template validation succeeds before deployment.
        template = json.loads(TEMPLATE.read_text(encoding="utf-8"))
        self.assertEqual(
            template["variables"]["shutdownScheduleName"],
            "[concat('shutdown-computevm-', parameters('vmName'))]",
        )
        schedule = next(r for r in template["resources"] if r["type"] == "Microsoft.DevTestLab/schedules")
        self.assertEqual(schedule["name"], "[variables('shutdownScheduleName')]")
        self.assertEqual(schedule["properties"]["taskType"], "ComputeVmShutdownTask")

    def write_executable(self, path: Path, content: str) -> None:
        path.write_text(content, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def prepare_mock_run(
        self,
        temporary_root: Path,
        *,
        mount_target: str = "/",
        mount_source: str = "/dev/sda1",
        root_source: str = "/dev/sda1",
        free_kib: int = 600 * 1024 * 1024,
        include_universe: bool = True,
        include_legacy_sources: bool = True,
        chatty_pipe_producers: bool = False,
    ) -> tuple[Path, Path, dict[str, str]]:
        fake_bin = temporary_root / "bin"
        fake_bin.mkdir()
        workspace = temporary_root / "srv" / "meomeoplayer"
        sources_dir = temporary_root / "apt" / "sources.list.d"
        sources_dir.mkdir(parents=True)
        sources_file = temporary_root / "apt" / "sources.list"
        components = "main restricted universe multiverse" if include_universe else "main restricted"
        deb822_sources = (
            "Types: deb\nURIs: http://azure.archive.ubuntu.com/ubuntu\n"
            f"Suites: noble noble-updates\nComponents: {components}\n"
        )
        (sources_dir / "ubuntu.sources").write_text(deb822_sources, encoding="utf-8")
        if include_legacy_sources:
            sources_file.write_text(deb822_sources, encoding="utf-8")
        log_path = temporary_root / "bootstrap.log"
        storage_log = temporary_root / "storage.log"
        repo_path = temporary_root / "repo"

        self.write_executable(
            fake_bin / "apt-get",
            """#!/usr/bin/env bash
set -u
printf 'CALL apt-get\\n' >> "$AUDIT_LOG"
for arg in "$@"; do printf 'ARG:%s\\n' "$arg" >> "$AUDIT_LOG"; done
exit 0
""",
        )
        self.write_executable(
            fake_bin / "apt-cache",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == policy ]]; then
  printf 'Candidate: 1.2.3\\n'
  if [[ "${AUDIT_CHATTY_PIPE_PRODUCERS:-0}" == 1 ]]; then
    for ((index = 1; index <= 50000; index++)); do
      printf 'Version: 1.2.%s\\n' "$index"
    done
  fi
  exit 0
fi
# Make all optional packages look unavailable so the official curl fallback is exercised.
exit 1
""",
        )
        self.write_executable(
            fake_bin / "findmnt",
            """#!/usr/bin/env bash
set -u
case " $* " in
  *" -o TARGET "*) printf '%s\\n' "$AUDIT_MOUNT_TARGET" ;;
  *" -o SOURCE "*) printf '%s\\n' "$AUDIT_MOUNT_SOURCE" ;;
  *) printf '%s on %s type ext4 (rw)\\n' "$AUDIT_MOUNT_SOURCE" "$AUDIT_MOUNT_TARGET" ;;
esac
""",
        )
        self.write_executable(
            fake_bin / "df",
            """#!/usr/bin/env bash
if [[ "${1:-}" == -Pk ]]; then
  printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\n'
  printf '%s 629145600 1 %s 1%% %s\\n' "$AUDIT_MOUNT_SOURCE" "$AUDIT_FREE_KIB" "$AUDIT_MOUNT_TARGET"
else
  printf 'Filesystem      Size  Used Avail Use%% Mounted on\\n'
  printf '%s             600G    1  600G   1%% %s\\n' "$AUDIT_MOUNT_SOURCE" "$AUDIT_MOUNT_TARGET"
fi
""",
        )
        self.write_executable(
            fake_bin / "install",
            """#!/usr/bin/env bash
set -e
last="${!#}"
mkdir -p "$last"
""",
        )
        self.write_executable(fake_bin / "chown", "#!/usr/bin/env bash\nexit 0\n")
        self.write_executable(fake_bin / "chmod", "#!/usr/bin/env bash\nexit 0\n")
        self.write_executable(
            fake_bin / "curl",
            """#!/usr/bin/env bash
set -u
out=''
previous=''
for arg in "$@"; do
  printf 'CALL curl\\n' >> "$AUDIT_LOG"
  printf 'ARG:%s\\n' "$arg" >> "$AUDIT_LOG"
  if [[ "$previous" == --output ]]; then out="$arg"; fi
  previous="$arg"
done
[[ -n "$out" ]]
printf '#!/usr/bin/env bash\\n# mocked official repo launcher\\n' > "$out"
""",
        )

        script = extract_bootstrap_script()
        # Replace only the paths in the temporary copy; the repository template remains untouched.
        script = script.replace("/etc/apt/sources.list.d", str(sources_dir))
        script = script.replace("/etc/apt/sources.list", str(sources_file))
        script = script.replace("/srv/meomeoplayer", str(workspace))
        script = script.replace("/var/log/meomeo-builder-bootstrap.log", str(log_path))
        script = script.replace("/var/log/meomeo-builder-storage.log", str(storage_log))
        script = script.replace("/usr/local/bin/repo", str(repo_path))
        script_path = temporary_root / "bootstrap.sh"
        self.write_executable(script_path, script)

        env = os.environ.copy()
        env.update(
            {
                "PATH": f"{fake_bin}:/usr/bin:/bin",
                "AUDIT_LOG": str(temporary_root / "commands.log"),
                "AUDIT_MOUNT_TARGET": mount_target,
                "AUDIT_MOUNT_SOURCE": mount_source,
                "AUDIT_ROOT_SOURCE": root_source,
                "AUDIT_FREE_KIB": str(free_kib),
            }
        )
        # The fake findmnt reads the root source separately through this value by
        # returning it for the root query; keep the behavior deterministic.
        root_wrapper = fake_bin / "findmnt"
        root_wrapper.write_text(
            """#!/usr/bin/env bash
set -euo pipefail
emit() {
  printf '%s\\n' "$1"
  if [[ "${AUDIT_CHATTY_PIPE_PRODUCERS:-0}" == 1 ]]; then
    for ((index = 1; index <= 50000; index++)); do
      printf 'extra-%s\\n' "$index"
    done
  fi
}
is_root_query=false
previous=''
for arg in "$@"; do
  if [[ "$previous" == -T && "$arg" == / ]]; then
    is_root_query=true
  fi
  previous="$arg"
done
if $is_root_query; then
  emit "$AUDIT_ROOT_SOURCE"
elif [[ " $* " == *" -o TARGET "* ]]; then
  emit "$AUDIT_MOUNT_TARGET"
elif [[ " $* " == *" -o SOURCE "* ]]; then
  emit "$AUDIT_MOUNT_SOURCE"
else
  emit "$AUDIT_MOUNT_SOURCE on $AUDIT_MOUNT_TARGET type ext4 (rw)"
fi
""",
            encoding="utf-8",
        )
        root_wrapper.chmod(root_wrapper.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        return script_path, workspace, env

    def run_script(self, script_path: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["/bin/bash", str(script_path)],
            cwd=ROOT,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )

    def test_embedded_script_has_single_shell_continuations(self) -> None:
        script = extract_bootstrap_script()
        continuation_lines = [line for line in script.splitlines() if line.rstrip().endswith("\\")]
        self.assertGreaterEqual(len(continuation_lines), 8)
        for line in continuation_lines:
            self.assertEqual(len(line.rstrip()) - len(line.rstrip("\\")), 1, repr(line))
        self.assertIn("MIN_FREE_GIB=400", script)
        self.assertIn("apt-cache policy", script)
        self.assertIn("Ubuntu Universe is not enabled", script)
        self.assertNotIn("head -n 1", script)
        self.assertNotIn("mkfs", script)
        self.assertNotIn("fdisk", script)

    def test_mock_bootstrap_reaches_marker_without_real_apt_or_disk(self) -> None:
        with tempfile.TemporaryDirectory(prefix="azure-builder-success-") as directory:
            # Noble's normal image uses deb822 ubuntu.sources and may omit the
            # legacy /etc/apt/sources.list. Let the real grep handle that case.
            script, workspace, env = self.prepare_mock_run(Path(directory), include_legacy_sources=False)
            self.assertTrue(Path(directory, "apt", "sources.list.d", "ubuntu.sources").is_file())
            self.assertFalse(Path(directory, "apt", "sources.list").exists())
            result = self.run_script(script, env)
            self.assertEqual(result.returncode, 0, result.stdout)

            marker = workspace / ".meomeoplayer-azure-builder"
            self.assertTrue(marker.is_file())
            self.assertIn("managed-by=MeoMeoPlayer", marker.read_text(encoding="utf-8"))
            self.assertTrue(Path(directory, "repo").is_file())

            command_log = Path(env["AUDIT_LOG"]).read_text(encoding="utf-8").splitlines()
            stray_backslash = "ARG:" + "\\"
            self.assertNotIn(stray_backslash, command_log)
            self.assertIn("ARG:install", command_log)
            self.assertIn("ARG:https://storage.googleapis.com/git-repo-downloads/repo", command_log)
            self.assertIn("free_gib=600", Path(directory, "storage.log").read_text(encoding="utf-8"))

    def test_mock_bootstrap_rejects_resource_disk_workspace_before_apt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="azure-builder-resource-disk-") as directory:
            script, workspace, env = self.prepare_mock_run(
                Path(directory),
                mount_target="/mnt",
                mount_source="/dev/sdb1",
                root_source="/dev/sda1",
            )
            result = self.run_script(script, env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("persistent OS/root filesystem", result.stdout)
            self.assertFalse((workspace / ".meomeoplayer-azure-builder").exists())
            self.assertFalse(Path(env["AUDIT_LOG"]).exists(), "apt must not run after the storage gate fails")

    def test_mock_bootstrap_rejects_inadequate_persistent_headroom_before_apt(self) -> None:
        with tempfile.TemporaryDirectory(prefix="azure-builder-headroom-") as directory:
            script, workspace, env = self.prepare_mock_run(
                Path(directory),
                mount_target="/",
                mount_source="/dev/sda1",
                root_source="/dev/sda1",
                free_kib=399 * 1024 * 1024,
            )
            result = self.run_script(script, env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("need at least 400 GiB", result.stdout)
            self.assertFalse((workspace / ".meomeoplayer-azure-builder").exists())
            self.assertFalse(Path(env["AUDIT_LOG"]).exists(), "apt must not run below the headroom floor")

    def test_mock_bootstrap_rejects_missing_universe_before_baseline_install(self) -> None:
        with tempfile.TemporaryDirectory(prefix="azure-builder-universe-") as directory:
            script, workspace, env = self.prepare_mock_run(
                Path(directory), include_universe=False, include_legacy_sources=False
            )
            result = self.run_script(script, env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Ubuntu Universe is not enabled", result.stdout)
            self.assertFalse((workspace / ".meomeoplayer-azure-builder").exists())
            command_log = Path(env["AUDIT_LOG"]).read_text(encoding="utf-8").splitlines()
            self.assertIn("CALL apt-get", command_log, "apt metadata refresh should precede the read-only check")
            self.assertNotIn("ARG:install", command_log)

    def test_mock_bootstrap_consumes_chatty_pipe_producers_under_pipefail(self) -> None:
        with tempfile.TemporaryDirectory(prefix="azure-builder-pipefail-") as directory:
            script, workspace, env = self.prepare_mock_run(
                Path(directory), include_legacy_sources=False, chatty_pipe_producers=True
            )
            result = self.run_script(script, env)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertTrue((workspace / ".meomeoplayer-azure-builder").is_file())


if __name__ == "__main__":
    unittest.main()
