#!/usr/bin/env python3
"""Session-fenced QA runner for the owned cross-UID root canary.

This runner has two explicit phases. ``preflight`` validates the selected
managed Android session, the fixed host APK staging directory, exact APK
SHA-256 values, signer certificate, and package identity without using ADB.
``run`` repeats the process/discovery/boot fence, requires both packages to be
absent, installs only those two exact APKs, launches only the requester, waits
for a result while the owner approves the normal MeoMeoRoot GUI consent, and
uninstalls only exact APK identities installed by this run.

The runner never accepts a shell command, PID, memory address, package name, or
root decision from the caller. It does not read memory itself, grant root, or
inspect any third-party application.
"""

from __future__ import annotations

import argparse
import dataclasses
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence


ROOT = Path(__file__).resolve().parents[2]
SYSTEMUI_SCRIPT = ROOT / "Scripts/run-guest-systemui-surface-qa.py"
_SPEC = importlib.util.spec_from_file_location("systemui_surface_qa_for_cross_uid", SYSTEMUI_SCRIPT)
if _SPEC is None or _SPEC.loader is None:
    raise RuntimeError(f"could not load QA session helpers: {SYSTEMUI_SCRIPT}")
_SESSION = importlib.util.module_from_spec(_SPEC)
sys.modules[_SPEC.name] = _SESSION
_SPEC.loader.exec_module(_SESSION)

QAError = _SESSION.QAError
FenceError = _SESSION.FenceError
SessionBinding = _SESSION.SessionBinding
atomic_write_json = _SESSION.atomic_write_json
load_session = _SESSION.load_session
same_session_identity = _SESSION.same_session_identity
verify_process = _SESSION.verify_process
verify_discovery = _SESSION.verify_discovery
prepare_output_directory = _SESSION.prepare_output_directory
utc_now = _SESSION.utc_now
BOOT_ID_RE = _SESSION.BOOT_ID_RE
MAX_COMMAND_OUTPUT_BYTES = _SESSION.MAX_COMMAND_OUTPUT_BYTES
parse_package_certificate_digests = _SESSION.parse_package_certificate_digests

TARGET_PACKAGE = "dev.meomeoplayer.rootprobecanary"
REQUESTER_PACKAGE = "dev.meomeoplayer.rootprobe.crossuid"
REQUESTER_ACTIVITY = f"{REQUESTER_PACKAGE}/.MainActivity"
TARGET_SERVICE = f"{TARGET_PACKAGE}/.CrossUidCanaryService"
ROOT_RESULT_MARKER = "ROOT_CROSS_UID_RESULT "
KNOWN_STAGE = Path("/tmp/MeoMeoRootProbeCrossUid-20261025-r4")
KNOWN_CERTIFICATE_SHA256 = "5e4e17510fad0d41d2a3681fa273e5b20057761ef6242e8366290cee91e34f82"
KNOWN_ARTIFACTS: dict[str, dict[str, str]] = {
    TARGET_PACKAGE: {
        "filename": "MeoMeoRootProbeCrossUid-target.apk",
        "sha256": "92b971cdce8251a662ae8d89970b980433bb520a13d99dfdc96bb7a793074c1e",
    },
    REQUESTER_PACKAGE: {
        "filename": "MeoMeoRootProbeCrossUid-requester.apk",
        "sha256": "c68fd294a955505871981f6a537f5c9a6b59407c7a89676f6d066f29ba85331b",
    },
}
MAX_WAIT_SECONDS = 120.0
POLL_SECONDS = 1.0
UUID_RE = re.compile(r"^[0-9a-fA-F-]{36}$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
TOKEN32_RE = re.compile(r"^[0-9a-f]{32}$")


@dataclasses.dataclass(frozen=True)
class Artifact:
    package: str
    path: Path
    sha256: str
    certificate_sha256: str
    application_id: str
    activity: str | None

    def json(self) -> dict[str, Any]:
        return {
            "package": self.package,
            "path": str(self.path),
            "sha256": self.sha256,
            "certificate_sha256": self.certificate_sha256,
            "application_id": self.application_id,
            "activity": self.activity,
        }


@dataclasses.dataclass(frozen=True)
class VerificationTools:
    """Read-only host tools used to verify the fixed APK artifacts.

    This toolchain is deliberately separate from ``SessionBinding.sdk_root``.
    The latter is the managed runtime SDK used by the selected emulator and
    may contain only platform-tools/emulator; it is not assumed to contain
    build-tools.  A caller must provide this SDK explicitly.
    """

    sdk_root: Path
    aapt2: Path
    apksigner: Path

    def json(self) -> dict[str, str]:
        return {
            "sdk_root": str(self.sdk_root),
            "aapt2": str(self.aapt2),
            "apksigner": str(self.apksigner),
        }


@dataclasses.dataclass
class InstallState:
    package: str
    artifact: Artifact
    preflight_absent: bool = False
    install_attempted: bool = False
    installed_by_run: bool = False
    exact_identity: bool = False
    ambiguous: bool = False
    cleanup_status: str = "not-attempted"

    def json(self) -> dict[str, Any]:
        return {
            "package": self.package,
            "artifact": self.artifact.json(),
            "preflight_absent": self.preflight_absent,
            "install_attempted": self.install_attempted,
            "installed_by_run": self.installed_by_run,
            "exact_identity": self.exact_identity,
            "ambiguous": self.ambiguous,
            "cleanup_status": self.cleanup_status,
        }


class RunnerError(QAError):
    """A bounded runner failure that is safe to serialize."""


def sha256_file(path: Path) -> str:
    import hashlib

    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _absolute_non_symlink_path(path: Path, label: str) -> Path:
    candidate = path.expanduser()
    if not candidate.is_absolute():
        raise RunnerError(f"{label} must be an absolute path")
    if candidate.is_symlink():
        raise RunnerError(f"{label} must not be a symlink: {candidate}")
    try:
        resolved = candidate.resolve(strict=True)
    except OSError as exc:
        raise RunnerError(f"{label} is unavailable: {candidate}") from exc
    if resolved != candidate:
        raise RunnerError(f"{label} contains a symlinked path component: {candidate}")
    return candidate


def _tool_in_sdk(sdk_root: Path, name: str) -> Path:
    sdk_root = _absolute_non_symlink_path(sdk_root, "verification SDK root")
    build_tools = sdk_root / "build-tools"
    if build_tools.is_symlink() or not build_tools.is_dir():
        raise RunnerError(f"verification SDK build-tools directory is unavailable: {build_tools}")
    candidates = sorted(
        (path for version_dir in build_tools.iterdir()
         if version_dir.is_dir() and not version_dir.is_symlink()
         for path in [version_dir / name]
         if path.is_file() and os.access(path, os.X_OK) and not path.is_symlink()
         and path.resolve(strict=True) == path),
        key=lambda path: path.parent.name,
    )
    if not candidates:
        raise RunnerError(f"verification SDK tool is unavailable: {name}")
    return candidates[-1]


def _run_local(command: Sequence[str], *, timeout: float = 10.0) -> subprocess.CompletedProcess[str]:
    try:
        result = subprocess.run(
            list(command), capture_output=True, text=True, timeout=timeout, check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise RunnerError(f"local identity command failed: {command[0]}") from exc
    if len(result.stdout.encode()) > 512 * 1024 or len(result.stderr.encode()) > 512 * 1024:
        raise RunnerError("local identity command output exceeded bound")
    return result


def _apk_package(aapt2: Path, apk: Path) -> str:
    result = _run_local([str(aapt2), "dump", "badging", str(apk)])
    match = re.search(r"^package: name='([^']+)'", result.stdout, flags=re.MULTILINE)
    if result.returncode != 0 or match is None:
        raise RunnerError(f"could not read APK package identity: {apk}")
    return match.group(1)


def _apk_certificate(apksigner: Path, apk: Path) -> str:
    result = _run_local([str(apksigner), "verify", "--print-certs", str(apk)])
    if result.returncode != 0:
        raise RunnerError(f"APK signer verification failed: {apk}")
    digests = set(re.findall(
        r"certificate SHA-256 digest:\s*([0-9a-f]{64})",
        result.stdout.lower(), flags=re.IGNORECASE,
    ))
    if len(digests) != 1:
        raise RunnerError(f"APK signer digest is unavailable or ambiguous: {apk}")
    return next(iter(digests))


def _apk_activity(aapt2: Path, apk: Path) -> str | None:
    result = _run_local([str(aapt2), "dump", "badging", str(apk)])
    if result.returncode != 0:
        raise RunnerError(f"could not read APK badging: {apk}")
    match = re.search(r"^launchable-activity: name='([^']+)'", result.stdout, flags=re.MULTILINE)
    return match.group(1) if match else None


def resolve_verification_tools(sdk_root: Path) -> VerificationTools:
    sdk_root = _absolute_non_symlink_path(sdk_root, "verification SDK root")
    return VerificationTools(
        sdk_root=sdk_root,
        aapt2=_tool_in_sdk(sdk_root, "aapt2"),
        apksigner=_tool_in_sdk(sdk_root, "apksigner"),
    )


def load_known_artifacts(verification_tools: VerificationTools) -> dict[str, Artifact]:
    stage_candidate = KNOWN_STAGE.expanduser()
    if stage_candidate.is_symlink() or not stage_candidate.is_dir():
        raise RunnerError(
            f"fixed QA APK staging directory is unavailable or symlinked: {stage_candidate}"
        )
    stage = stage_candidate.resolve(strict=True)
    apksigner = verification_tools.apksigner
    aapt2 = verification_tools.aapt2
    artifacts: dict[str, Artifact] = {}
    for package, expected in KNOWN_ARTIFACTS.items():
        path_candidate = stage / expected["filename"]
        if path_candidate.is_symlink() or not path_candidate.is_file():
            raise RunnerError(
                f"fixed APK is unavailable or symlinked: {path_candidate}"
            )
        path = path_candidate.resolve(strict=True)
        observed_hash = sha256_file(path)
        if observed_hash != expected["sha256"]:
            raise RunnerError(
                f"fixed APK hash mismatch for {package}: expected {expected['sha256']}, "
                f"observed {observed_hash}"
            )
        application_id = _apk_package(aapt2, path)
        if application_id != package:
            raise RunnerError(f"APK package mismatch: expected {package}, got {application_id}")
        certificate = _apk_certificate(apksigner, path)
        if certificate != KNOWN_CERTIFICATE_SHA256:
            raise RunnerError(f"APK certificate mismatch for {package}")
        activity = _apk_activity(aapt2, path)
        if package == REQUESTER_PACKAGE and activity != "dev.meomeoplayer.rootprobe.crossuid.MainActivity":
            raise RunnerError("requester APK launch activity mismatch")
        if package == TARGET_PACKAGE and activity is not None:
            raise RunnerError("target APK unexpectedly exposes a launcher activity")
        artifacts[package] = Artifact(
            package=package, path=path, sha256=observed_hash,
            certificate_sha256=certificate, application_id=application_id,
            activity=activity,
        )
    return artifacts


def _package_inventory_rows(output: str, package: str) -> list[str]:
    prefix = re.compile(rf"^package:{re.escape(package)}(?:\s|$)")
    return [line.strip() for line in output.splitlines()
            if prefix.match(line.strip())]


def parse_uid_from_package_inventory(output: str, package: str) -> int | None:
    rows = _package_inventory_rows(output, package)
    if len(rows) > 1:
        raise RunnerError(f"package inventory is ambiguous for {package}")
    if not rows:
        return None
    match = re.search(r"\buid:(\d+)\b", rows[0])
    return int(match.group(1)) if match else None


def parse_package_state(
        inventory: str, paths_output: str, digest_output: str, package_dump: str,
        package: str) -> dict[str, Any]:
    inventory_rows = _package_inventory_rows(inventory, package)
    uid = parse_uid_from_package_inventory(inventory, package)
    paths = [line.split(":", 1)[1].strip() for line in paths_output.splitlines()
             if line.startswith("package:") and "/" in line]
    # A package-manager row is already evidence that the package exists.  A
    # malformed row without a UID must therefore fail identity validation, not
    # be mistaken for an absent package during the preflight gate.
    installed = bool(inventory_rows) or bool(paths)
    digest_match = re.search(r"\b([0-9a-fA-F]{64})\b", digest_output)
    observed = digest_match.group(1).lower() if digest_match else None
    signer_digests = parse_package_certificate_digests(package_dump)
    return {
        "installed": installed,
        "paths": paths,
        "uid": uid,
        "sha256": observed,
        "signer_cert_sha256": next(iter(signer_digests), None) if len(signer_digests) == 1 else None,
        "signer_digests_observed": sorted(signer_digests),
    }


def validate_installed_identity(
        state: Mapping[str, Any], artifact: Artifact) -> tuple[bool, str]:
    if not state.get("installed"):
        return False, "absent"
    if state.get("sha256") != artifact.sha256:
        return False, "sha256-mismatch"
    observed = set(state.get("signer_digests_observed") or [])
    if observed and observed != {artifact.certificate_sha256}:
        return False, "certificate-mismatch"
    if state.get("uid") is None or int(state["uid"]) <= 0:
        return False, "uid-unavailable"
    if not observed:
        # The host apksigner result is bound to the exact APK bytes above. A
        # guest `dumpsys package` implementation may omit SHA-256 signer
        # digests; missing guest metadata is acceptable, an explicit mismatch
        # is not.
        return True, "exact-host-hash-signer-bound"
    return True, "exact"


def parse_result_line(lines: Sequence[str]) -> dict[str, Any] | None:
    matches: list[dict[str, Any]] = []
    for line in lines:
        marker = line.find(ROOT_RESULT_MARKER)
        if marker < 0:
            continue
        payload = line[marker + len(ROOT_RESULT_MARKER):].strip()
        try:
            value = json.loads(payload)
        except (TypeError, json.JSONDecodeError):
            continue
        if isinstance(value, dict):
            matches.append(value)
    return matches[-1] if matches else None


def validate_result(
        result: Mapping[str, Any], target_uid: int, requester_uid: int) -> tuple[bool, str]:
    if result.get("memory_mode") != "cross-uid-owned-canary":
        return False, "memory mode is not the owned cross-UID canary"
    if result.get("target_package") != TARGET_PACKAGE:
        return False, "target package is not the owned target"
    if result.get("requester_package") != REQUESTER_PACKAGE:
        return False, "requester package is not the owned requester"
    if result.get("requester_uid") != requester_uid:
        return False, "requester UID changed or is not installed UID"
    target_uid_value = result.get("target_uid")
    if target_uid_value != target_uid:
        return False, "target UID changed or is not installed UID"
    if target_uid_value == requester_uid:
        return False, "result target/requester UIDs are not distinct"
    requester_pid = result.get("requester_pid")
    target_pid = result.get("target_pid")
    if (isinstance(requester_pid, bool) or not isinstance(requester_pid, int)
            or requester_pid <= 0):
        return False, "requester PID is unavailable"
    if (isinstance(target_pid, bool) or not isinstance(target_pid, int)
            or target_pid <= 0):
        return False, "target PID is unavailable"
    if requester_pid == target_pid:
        return False, "requester and target PIDs are not distinct"
    if result.get("target_distinct_uids") is not True or result.get("target_distinct_pids") is not True:
        return False, "result did not assert distinct UID/PID binding"
    if not TOKEN32_RE.fullmatch(str(result.get("run_id", ""))):
        return False, "run token is missing or malformed"
    session_id = str(result.get("target_session_id", ""))
    if not TOKEN32_RE.fullmatch(session_id):
        return False, "target session token is missing or malformed"
    if result.get("status") != "root":
        return False, f"root acceptance status is {result.get('status')!r}"
    if result.get("su_uid") != 0 or result.get("su_exit") != 0:
        return False, "root command did not return UID 0 with exit 0"
    if result.get("marker_match") is not True:
        return False, "marker digest did not match"
    if result.get("output_complete") is not True:
        return False, "root output drain was incomplete"
    if result.get("memory_cleanup_status") != "marker-release-confirmed":
        return False, "target marker release was not confirmed"
    return True, "cross-UID owned canary accepted"


def allowlisted_mutation(args: Sequence[str], label: str, artifact_paths: Mapping[str, Path]) -> bool:
    expected_target = str(artifact_paths[TARGET_PACKAGE])
    expected_requester = str(artifact_paths[REQUESTER_PACKAGE])
    if args == ["install", "--no-streaming", expected_target]:
        return label == "install-target"
    if args == ["install", "--no-streaming", expected_requester]:
        return label == "install-requester"
    if args == ["uninstall", TARGET_PACKAGE]:
        return label == "uninstall-target"
    if args == ["uninstall", REQUESTER_PACKAGE]:
        return label == "uninstall-requester"
    if args == ["shell", "am", "force-stop", TARGET_PACKAGE]:
        return label == "force-stop-target"
    if args == ["shell", "am", "force-stop", REQUESTER_PACKAGE]:
        return label == "force-stop-requester"
    if args == ["shell", "logcat", "-c"]:
        return label == "clear-logcat"
    if args == ["shell", "am", "start", "-W", "-n", REQUESTER_ACTIVITY]:
        return label == "start-requester"
    return False


class CrossUidQA:
    def __init__(self, binding: SessionBinding, artifacts: Mapping[str, Artifact],
                 output: Path, verification_tools: VerificationTools, *,
                 wait_seconds: float = 90.0) -> None:
        if wait_seconds <= 0 or wait_seconds > MAX_WAIT_SECONDS:
            raise RunnerError(f"wait-seconds must be between 1 and {MAX_WAIT_SECONDS}")
        self.binding = binding
        self.artifacts = dict(artifacts)
        self.output = output
        self.verification_tools = verification_tools
        self.wait_seconds = wait_seconds
        self.boot_id: str | None = None
        self.mutations: list[dict[str, Any]] = []
        self.install_states = {
            package: InstallState(package, artifact) for package, artifact in self.artifacts.items()
        }
        self.report: dict[str, Any] = {
            "schema": "meomeo.root-probe-cross-uid-qa.v1",
            "status": "prepared",
            "started_at_utc": utc_now(),
            "session": binding.identity(),
            "verification_tools": verification_tools.json(),
            "artifacts": {package: artifact.json() for package, artifact in self.artifacts.items()},
            "consent_wait": {
                "route": "MeoMeoRoot GUI",
                "auto_decision": False,
                "status": "not-started",
            },
            "mutations": self.mutations,
            "install_states": {package: state.json() for package, state in self.install_states.items()},
            "limits": [
                "The runner reads only the two owned APK identities and their bounded result log.",
                "The runner never accepts or constructs an arbitrary PID, memory address, command, path, or package from caller input.",
                "A root result proves only the owned QA target UID; it does not prove third-party or game memory access.",
                "The normal MeoMeoRoot GUI supplies consent; this runner never grants or denies it.",
                "The result is fenced to one managed session and one guest boot ID.",
                "Marker bytes and raw shell output are never retained in the report.",
            ],
        }
        self._write_report()

    def _write_report(self) -> None:
        self.report["install_states"] = {
            package: state.json() for package, state in self.install_states.items()
        }
        atomic_write_json(self.output / "run.json", self.report)

    def _raw(self, args: Sequence[str], timeout: float = 25.0) -> Any:
        command = [str(self.binding.adb_path), "-H", "127.0.0.1",
                   "-P", str(self.binding.adb_server_port), "-s", self.binding.adb_serial, *args]
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=timeout, check=False,
                env={**os.environ,
                     "ANDROID_ADB_SERVER_PORT": str(self.binding.adb_server_port),
                     "ADB_SERVER_SOCKET": f"tcp:127.0.0.1:{self.binding.adb_server_port}"},
            )
        except subprocess.TimeoutExpired as exc:
            raise RunnerError(f"ADB command timed out: {args[:3]}") from exc
        if len(result.stdout.encode()) > MAX_COMMAND_OUTPUT_BYTES or len(result.stderr.encode()) > MAX_COMMAND_OUTPUT_BYTES:
            raise RunnerError("ADB output exceeded bound")
        return result

    def fence(self) -> None:
        current = load_session(self.binding.session_path)
        if not same_session_identity(self.binding, current):
            raise FenceError("managed session identity changed")
        verify_process(current)
        verify_discovery(current)
        result = self._raw(["shell", "cat", "/proc/sys/kernel/random/boot_id"], timeout=10)
        if result.returncode != 0:
            raise FenceError("could not read guest boot ID")
        values = result.stdout.strip().splitlines()
        boot = values[0] if values else ""
        if not BOOT_ID_RE.fullmatch(boot):
            raise FenceError("guest returned an invalid boot ID")
        if self.boot_id is None:
            self.boot_id = boot
        elif self.boot_id != boot:
            raise FenceError("guest boot ID changed")

    def ready(self) -> None:
        self.fence()
        result = self._raw(["get-state"], timeout=10)
        if result.returncode != 0 or result.stdout.strip() != "device":
            raise FenceError("private ADB device is not ready")
        result = self._raw(["devices"], timeout=10)
        if result.returncode != 0 or not any(
                line.startswith(self.binding.adb_serial + "\tdevice")
                for line in result.stdout.splitlines()):
            raise FenceError("selected serial is not attached")
        result = self._raw(["shell", "getprop", "sys.boot_completed"], timeout=10)
        if result.returncode != 0 or result.stdout.strip() != "1":
            raise FenceError("guest boot is not complete")
        self.fence()
        self.report["boot_id"] = self.boot_id
        self._write_report()

    def adb(self, args: Sequence[str], *, label: str, mutate: bool = False,
            timeout: float = 25.0, check: bool = True) -> Any:
        if mutate and not allowlisted_mutation(
                args,
                label,
                {package: artifact.path for package, artifact in self.artifacts.items()},
        ):
            raise RunnerError(f"mutation is not allowlisted: {label} {list(args)}")
        self.fence()
        mutation = {
            "label": label,
            "argv": list(args),
            "mutating": mutate,
            "pre_fence": "passed",
            "dispatch": "started",
            "started_at_utc": utc_now(),
        }
        self.mutations.append(mutation)
        self._write_report()
        result = self._raw(args, timeout=timeout)
        mutation.update({
            "dispatch": "completed",
            "returncode": result.returncode,
            "finished_at_utc": utc_now(),
            "outcome": "completed" if result.returncode == 0 else "command_failed",
        })
        if mutate:
            try:
                self.fence()
                mutation["post_fence"] = "passed"
            except Exception as exc:
                mutation["post_fence"] = "failed"
                mutation["error"] = str(exc)
                self._write_report()
                raise
        self._write_report()
        if check and result.returncode != 0:
            raise RunnerError(f"ADB command failed for {label}")
        return result

    def shell(self, *args: str, label: str, check: bool = True, timeout: float = 25.0) -> str:
        return self.adb(["shell", *args], label=label, check=check, timeout=timeout).stdout

    def package_state(self, package: str) -> dict[str, Any]:
        inventory = self.adb(["shell", "pm", "list", "packages", "-U", package],
                             label=f"read-package-inventory:{package}", check=False).stdout
        paths = self.adb(["shell", "pm", "path", package],
                         label=f"read-package-path:{package}", check=False).stdout
        path_rows = [line.split(":", 1)[1].strip() for line in paths.splitlines()
                     if line.startswith("package:") and "/" in line]
        digest_output = ""
        if len(path_rows) == 1:
            digest_output = self.adb(["shell", "sha256sum", path_rows[0]],
                                     label=f"read-package-digest:{package}", check=False).stdout
        package_dump = self.adb(["shell", "dumpsys", "package", package],
                                label=f"read-package-signing:{package}", check=False).stdout
        return parse_package_state(inventory, paths, digest_output, package_dump, package)

    def require_absent(self) -> None:
        for package, state in self.install_states.items():
            observed = self.package_state(package)
            if observed["installed"]:
                raise RunnerError(f"preexisting_probe_refused: {package} must be absent")
            state.preflight_absent = True
        self._write_report()

    def install(self, package: str) -> None:
        state = self.install_states[package]
        if not state.preflight_absent:
            raise RunnerError(f"package absence was not established: {package}")
        state.install_attempted = True
        self._write_report()
        artifact = self.artifacts[package]
        role = "target" if package == TARGET_PACKAGE else "requester"
        try:
            self.adb(["install", "--no-streaming", str(artifact.path)],
                     label=f"install-{role}", mutate=True, timeout=120)
        except Exception:
            # The install command can time out after package-manager commit.
            # Reconcile only with the exact host hash and certificate; an
            # ambiguous package is never treated as run-owned or uninstalled.
            observed = self.package_state(package)
            exact, reason = validate_installed_identity(observed, artifact)
            state.exact_identity = exact
            state.installed_by_run = exact
            state.ambiguous = bool(observed.get("installed")) and not exact
            self.report.setdefault("install_reconciliation", {})[package] = {
                "observed": observed, "validation": reason,
            }
            self._write_report()
            raise
        observed = self.package_state(package)
        exact, reason = validate_installed_identity(observed, artifact)
        state.exact_identity = exact
        state.installed_by_run = exact
        state.ambiguous = not exact
        self.report.setdefault("installed", {})[package] = {
            "identity": observed,
            "expected": artifact.json(),
            "validation": reason,
        }
        self._write_report()
        if not exact:
            raise RunnerError(f"installed {package} identity is not exact: {reason}")

    def launch_and_wait(self) -> dict[str, Any]:
        self.adb(["shell", "logcat", "-c"], label="clear-logcat", mutate=True)
        self.adb(["shell", "am", "force-stop", REQUESTER_PACKAGE],
                 label="force-stop-requester", mutate=True, check=False)
        self.adb(["shell", "am", "start", "-W", "-n", REQUESTER_ACTIVITY],
                 label="start-requester", mutate=True, timeout=20)
        wait = {
            "route": "MeoMeoRoot GUI",
            "auto_decision": False,
            "status": "waiting_for_manual_consent",
            "started_at_utc": utc_now(),
            "timeout_seconds": self.wait_seconds,
            "polls": 0,
            "result_seen": False,
        }
        self.report["consent_wait"] = wait
        self._write_report()
        deadline = time.monotonic() + self.wait_seconds
        while time.monotonic() < deadline:
            self.fence()
            logcat = self.adb(
                ["shell", "logcat", "-d", "-v", "brief", "-s", "RootProbeCrossUid:I", "*:S"],
                label="poll-root-result", check=False, timeout=10,
            ).stdout.splitlines()
            wait["polls"] += 1
            result = parse_result_line(logcat)
            if result is not None:
                wait["status"] = "result_received"
                wait["result_seen"] = True
                wait["finished_at_utc"] = utc_now()
                self.report["consent_wait"] = wait
                self._write_report()
                return result
            self._write_report()
            time.sleep(POLL_SECONDS)
        wait["status"] = "timed_out_waiting_for_manual_consent_or_result"
        wait["finished_at_utc"] = utc_now()
        self.report["consent_wait"] = wait
        self._write_report()
        raise RunnerError("bounded MeoMeoRoot consent/result wait expired")

    def cleanup_package(self, package: str) -> None:
        state = self.install_states[package]
        if not state.installed_by_run or state.ambiguous or not state.exact_identity:
            if state.install_attempted:
                observed = self.package_state(package)
                if observed.get("installed"):
                    state.cleanup_status = "blocked-installed-identity-ambiguous"
                    self._write_report()
                    raise RunnerError(
                        f"refusing to leave installed package without exact run identity: {package}"
                    )
                state.cleanup_status = "skipped-absent-after-failed-install"
            else:
                state.cleanup_status = "skipped-not-exact-run-owned"
            self._write_report()
            return
        observed = self.package_state(package)
        exact, reason = validate_installed_identity(observed, state.artifact)
        if not exact:
            state.cleanup_status = f"blocked-before-uninstall:{reason}"
            self._write_report()
            raise RunnerError(f"refusing to uninstall {package}: {reason}")
        self.adb(["shell", "am", "force-stop", package],
                 label=f"force-stop-{'target' if package == TARGET_PACKAGE else 'requester'}",
                 mutate=True, check=False)
        self.adb(["uninstall", package],
                 label=f"uninstall-{'target' if package == TARGET_PACKAGE else 'requester'}",
                 mutate=True, timeout=30, check=False)
        after = self.package_state(package)
        if after["installed"]:
            state.cleanup_status = "failed-still-installed"
            self._write_report()
            raise RunnerError(f"owned package remains installed after cleanup: {package}")
        state.cleanup_status = "uninstalled-exact-run-owned"
        self._write_report()

    def run(self) -> None:
        try:
            self.ready()
            self.require_absent()
            self.install(TARGET_PACKAGE)
            self.install(REQUESTER_PACKAGE)
            target_state = self.package_state(TARGET_PACKAGE)
            requester_state = self.package_state(REQUESTER_PACKAGE)
            target_uid = target_state.get("uid")
            requester_uid = requester_state.get("uid")
            if not isinstance(target_uid, int) or not isinstance(requester_uid, int):
                raise RunnerError("installed package UID is unavailable")
            if target_uid == requester_uid:
                raise RunnerError("separately installed APKs unexpectedly share an Android UID")
            self.report["installed_uids"] = {
                "target_uid": target_uid, "requester_uid": requester_uid,
                "distinct": target_uid != requester_uid,
            }
            self._write_report()
            result = self.launch_and_wait()
            accepted, reason = validate_result(result, target_uid, requester_uid)
            self.report["probe_result"] = result
            self.report["acceptance"] = {"accepted": accepted, "reason": reason}
            self.report["status"] = "completed" if accepted else "failed_acceptance"
        except FenceError as exc:
            self.report["status"] = "blocked_session_fence"
            self.report["fatal_error"] = str(exc)
        except Exception as exc:
            self.report["status"] = "failed"
            self.report["fatal_error"] = str(exc)
        finally:
            cleanup_errors: list[str] = []
            for package in (REQUESTER_PACKAGE, TARGET_PACKAGE):
                try:
                    self.cleanup_package(package)
                except Exception as exc:
                    cleanup_errors.append(f"{package}: {exc}")
            self.report["cleanup"] = {
                "status": "clean" if not cleanup_errors else "failed",
                "errors": cleanup_errors,
            }
            if cleanup_errors and self.report.get("status") == "completed":
                self.report["status"] = "failed_cleanup"
            self.report["finished_at_utc"] = utc_now()
            self._write_report()


def preflight(session_path: Path, verification_sdk: Path, output: Path) -> None:
    output = prepare_output_directory(output)
    binding = load_session(session_path)
    command = verify_process(binding)
    discovery = verify_discovery(binding)
    verification_tools = resolve_verification_tools(verification_sdk)
    artifacts = load_known_artifacts(verification_tools)
    result = {
        "schema": "meomeo.root-probe-cross-uid-qa-preflight.v1",
        "status": "ready_for_owner_run",
        "created_at_utc": utc_now(),
        "session": binding.identity(),
        "verification_tools": verification_tools.json(),
        "process_command_prefix": command[:400],
        "discovery": discovery,
        "fixed_stage": str(KNOWN_STAGE),
        "artifacts": {package: artifact.json() for package, artifact in artifacts.items()},
        "mutations_performed": [],
        "limits": [
            "Preflight is host-only and does not use ADB, install APKs, start an activity, or mutate a guest.",
            "Run repeats the full process/discovery/boot fence before the first mutation.",
            "The owner must approve root through the normal MeoMeoRoot GUI while the bounded wait is active.",
            "APK identity uses the explicit verification SDK; ADB remains bound to the selected managed session.",
        ],
    }
    atomic_write_json(output / "preflight.json", result)
    print(json.dumps(result, indent=2))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("preflight", "run"):
        command = sub.add_parser(name)
        command.add_argument("--session", type=Path, required=True,
                             help="explicit managed Android session JSON")
        command.add_argument("--verification-sdk", type=Path, required=True,
                             help="absolute, non-symlink SDK root containing build-tools/aapt2 and apksigner")
        command.add_argument("--output", type=Path, required=True)
        if name == "run":
            command.add_argument("--wait-seconds", type=float, default=90.0)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "preflight":
        preflight(args.session, args.verification_sdk, args.output)
        return 0
    output = prepare_output_directory(args.output)
    binding = load_session(args.session)
    verification_tools = resolve_verification_tools(args.verification_sdk)
    artifacts = load_known_artifacts(verification_tools)
    runner = CrossUidQA(
        binding, artifacts, output, verification_tools, wait_seconds=args.wait_seconds,
    )
    runner.run()
    return 0 if runner.report.get("status") == "completed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
