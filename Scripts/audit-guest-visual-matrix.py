#!/usr/bin/env python3
"""Run the bounded guest visual matrix against one explicit ADB session.

The default mode is a readable offline report: required cases are marked
``incomplete`` because no runtime was inspected, while policy-blocked cases
retain their reason.  Live execution is opt-in and requires both ``--live``
and ``--allow-mutations``.  That second switch is an intentional review gate
because the worker changes only the guest's display size, density, font scale,
and night mode between captures.

The live worker is session-fenced.  It reads the private ``session.json``
record, rejects the default ADB port and guessed serials, checks the engine
epoch/process/device identity before each case, and restores the exact state
in a ``finally`` block.  It never wipes data, reconfigures the VM, grants
permissions, changes locale/RTL/dynamic-color state, or force-stops the Root
foreground service.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import math
from pathlib import Path
import platform
import re
import subprocess
import sys
import time
from typing import Any, Iterable, Mapping, Sequence
from urllib.parse import unquote, urlparse
import uuid
import xml.etree.ElementTree as ET


AUDIT_SCHEMA = "meomeoplayer.guest-visual-matrix-audit.v1"
DEFAULT_SETTLE_SECONDS = 0.7
ADB_DEFAULT_PORT = 5037
REQUIRED_PACKAGES = ("dev.meomeoplayer.home", "dev.meomeoplayer.root")
STATE_COMMANDS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("wm_size", ("wm", "size")),
    ("wm_density", ("wm", "density")),
    ("font_scale", ("settings", "get", "system", "font_scale")),
    ("ui_night_mode_setting", ("settings", "get", "secure", "ui_night_mode")),
    ("ui_night_mode_command", ("cmd", "uimode", "night")),
    ("rtl_setting", ("settings", "get", "global", "debug.force_rtl")),
    ("rtl_property", ("getprop", "debug.force_rtl")),
    ("system_locales", ("settings", "get", "system", "system_locales")),
    ("locale_command", ("cmd", "locale", "get", "--user", "0")),
    (
        "dynamic_color_overlay_packages",
        ("settings", "get", "secure", "theme_customization_overlay_packages"),
    ),
    (
        "dynamic_color_source",
        ("settings", "get", "secure", "theme_customization_color_source"),
    ),
    (
        "dynamic_color_previous",
        ("settings", "get", "secure", "theme_customization_color_source_previous"),
    ),
    (
        "dynamic_color_preview",
        ("settings", "get", "secure", "theme_customization_color_source_preview"),
    ),
)


class AuditError(RuntimeError):
    """A live audit cannot continue without making an unsafe assumption."""


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace(
        "+00:00", "Z"
    )


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise AuditError(f"cannot read JSON {path}: {exc}") from exc
    if not isinstance(value, dict):
        raise AuditError(f"JSON must be an object: {path}")
    return value


def load_planner(root: Path) -> Any:
    path = root / "Scripts" / "plan-guest-visual-matrix.py"
    spec = importlib.util.spec_from_file_location("meomeo_guest_visual_matrix_plan", path)
    if spec is None or spec.loader is None:
        raise AuditError(f"cannot import matrix planner: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_plan(
    root: Path,
    path: Path | None,
    runtime_binding_path: Path | None = None,
) -> dict[str, Any]:
    """Load a plan and, when requested, reopen its original runtime receipt.

    A live runtime plan is never trusted as a standalone JSON export.  The
    canonical planner must reread the source manifests and resource proof from
    the explicit receipt, and the saved plan's release must match byte-for-
    byte before ADB is contacted.
    """

    planner = load_planner(root)
    if runtime_binding_path is not None:
        receipt_path = runtime_binding_path.expanduser().resolve(strict=True)
        try:
            canonical = planner.build_plan(root, runtime_binding_path=receipt_path)
        except planner.MatrixPlanError as exc:
            raise AuditError(f"runtime receipt cannot be reopened: {exc}") from exc
        expected_hash = canonical.get("release", {}).get("runtime_binding_sha256")
        observed_hash = sha256_file(receipt_path)
        if expected_hash != observed_hash:
            raise AuditError("runtime receipt hash changed while reopening the canonical release")
        if path is None:
            return canonical
        plan = read_json(path.expanduser().resolve(strict=True))
        try:
            planner.validate_plan(plan)
        except planner.MatrixPlanError as exc:
            raise AuditError(f"saved plan is invalid: {exc}") from exc
        saved_release = json.loads(json.dumps(plan.get("release"), sort_keys=True))
        canonical_release = json.loads(json.dumps(canonical.get("release"), sort_keys=True))
        if saved_release != canonical_release:
            raise AuditError(
                "saved runtime plan release differs from the canonical release rebuilt "
                "from the explicit runtime receipt"
            )
        return plan
    if path is None:
        plan = planner.build_plan(root)
    else:
        plan = read_json(path.expanduser().resolve(strict=True))
        try:
            planner.validate_plan(plan)
        except planner.MatrixPlanError as exc:
            raise AuditError(f"saved plan is invalid: {exc}") from exc
    return plan


def file_url_path(raw: str) -> Path:
    parsed = urlparse(raw)
    if parsed.scheme and parsed.scheme != "file":
        raise AuditError(f"session path must be a local file URL or path: {raw!r}")
    value = unquote(parsed.path if parsed.scheme == "file" else raw)
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise AuditError(f"session path must be absolute: {raw!r}")
    return path


class SessionBinding:
    def __init__(
        self,
        session_path: Path,
        adb_path: Path,
        adb_host: str,
        adb_port: int,
        serial: str,
        identity: dict[str, Any],
        raw_session: dict[str, Any],
    ) -> None:
        self.session_path = session_path
        self.adb_path = adb_path
        self.adb_host = adb_host
        self.adb_port = adb_port
        self.serial = serial
        self.identity = identity
        self.raw_session = raw_session

    @property
    def public_identity(self) -> dict[str, Any]:
        return {
            "session_file": str(self.session_path),
            "adb_host": self.adb_host,
            "adb_server_port": self.adb_port,
            "adb_serial": self.serial,
            "deviceID": self.identity["deviceID"],
            "epoch": self.identity["epoch"],
            "processID": self.identity["processID"],
            "startedAt": self.identity["startedAt"],
        }


def bind_session(path: Path, *, require_adb: bool = True) -> SessionBinding:
    session_path = path.expanduser().resolve(strict=True)
    record = read_json(session_path)
    raw_adb = record.get("adb_path")
    if not isinstance(raw_adb, str) or not raw_adb:
        raise AuditError("session has no adb_path")
    adb_path = file_url_path(raw_adb)
    if require_adb and (not adb_path.is_file() or not adb_path.stat().st_mode & 0o111):
        raise AuditError(f"session adb_path is not executable: {adb_path}")
    raw_port = record.get("adbServerPort")
    if isinstance(raw_port, bool):
        raise AuditError("session adbServerPort is boolean")
    try:
        adb_port = int(raw_port)
    except (TypeError, ValueError) as exc:
        raise AuditError("session adbServerPort is not an integer") from exc
    if not 1 <= adb_port <= 65535 or adb_port == ADB_DEFAULT_PORT:
        raise AuditError(f"session adbServerPort is unsafe: {adb_port}")
    session = record.get("session")
    if not isinstance(session, dict):
        raise AuditError("session record has no nested session identity")
    required = ("adbSerial", "deviceID", "epoch", "processID", "startedAt")
    missing = [key for key in required if key not in session or session[key] in (None, "")]
    if missing:
        raise AuditError(f"session identity is incomplete: {', '.join(missing)}")
    serial = session["adbSerial"]
    if not isinstance(serial, str) or not serial or serial in {"emulator-5554", "unknown"}:
        # A serial may be emulator-5554 in a real session, but the project
        # requires the value to come from this record.  It is rejected only
        # when it is absent/placeholder; the exact value is not guessed.
        if serial in (None, "", "unknown"):
            raise AuditError("session adbSerial is missing or a placeholder")
    host = record.get("adbServerHost") or record.get("adb_host") or "127.0.0.1"
    if not isinstance(host, str) or not host:
        raise AuditError("session adb host is invalid")
    return SessionBinding(
        session_path=session_path,
        adb_path=adb_path,
        adb_host=host,
        adb_port=adb_port,
        serial=serial,
        identity={key: session[key] for key in required},
        raw_session=record,
    )


class CommandResult:
    def __init__(self, argv: tuple[str, ...], returncode: int, stdout: bytes, stderr: bytes) -> None:
        self.argv = argv
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr

    @property
    def stdout_text(self) -> str:
        return self.stdout.decode("utf-8", errors="replace")

    @property
    def stderr_text(self) -> str:
        return self.stderr.decode("utf-8", errors="replace")


class ADB:
    def __init__(self, binding: SessionBinding, *, timeout: float = 30.0) -> None:
        self.binding = binding
        self.timeout = timeout

    def run(self, args: Sequence[str], *, check: bool = True, timeout: float | None = None) -> CommandResult:
        argv = (
            str(self.binding.adb_path),
            "-H",
            self.binding.adb_host,
            "-P",
            str(self.binding.adb_port),
            "-s",
            self.binding.serial,
            *(str(arg) for arg in args),
        )
        try:
            completed = subprocess.run(
                argv,
                check=False,
                capture_output=True,
                timeout=self.timeout if timeout is None else timeout,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise AuditError(f"ADB command failed to execute: {' '.join(argv[:7])}: {exc}") from exc
        result = CommandResult(tuple(argv), completed.returncode, completed.stdout, completed.stderr)
        if check and result.returncode != 0:
            raise AuditError(
                f"ADB command returned {result.returncode}: {' '.join(argv[7:])}: "
                f"{result.stderr_text.strip() or result.stdout_text.strip()}"
            )
        return result

    def shell(self, args: Sequence[str], *, check: bool = True) -> CommandResult:
        return self.run(("shell", *args), check=check)

    def shell_text(self, args: Sequence[str], *, check: bool = True) -> str:
        return self.shell(args, check=check).stdout_text.strip()

    def exec_out(self, args: Sequence[str], *, check: bool = True) -> CommandResult:
        return self.run(("exec-out", *args), check=check)


def session_identity(path: Path) -> dict[str, Any]:
    record = read_json(path)
    session = record.get("session")
    if not isinstance(session, dict):
        raise AuditError("session.json nested session identity disappeared")
    return {key: session.get(key) for key in ("adbSerial", "deviceID", "epoch", "processID", "startedAt")}


def assert_session_fence(binding: SessionBinding) -> None:
    current = session_identity(binding.session_path)
    expected = {"adbSerial": binding.serial, **binding.identity}
    if current != expected:
        raise AuditError(f"session identity changed: expected {expected!r}, observed {current!r}")


def result_record(result: CommandResult) -> dict[str, Any]:
    return {
        "returncode": result.returncode,
        "stdout": result.stdout_text,
        "stderr": result.stderr_text,
    }


def capture_state(adb: ADB) -> dict[str, Any]:
    state: dict[str, Any] = {}
    for key, command in STATE_COMMANDS:
        result = adb.shell(command, check=False)
        state[key] = result_record(result)
    return state


def state_stdout(state: Mapping[str, Any], key: str) -> str:
    value = state.get(key)
    return str(value.get("stdout", "")).strip() if isinstance(value, Mapping) else ""


def state_equal(before: Mapping[str, Any], after: Mapping[str, Any], keys: Iterable[str] | None = None) -> bool:
    compare_keys = tuple(keys) if keys is not None else tuple(STATE_COMMANDS[i][0] for i in range(len(STATE_COMMANDS)))
    return all(before.get(key) == after.get(key) for key in compare_keys)


def parse_override(raw: str, label: str) -> str | None:
    match = re.search(rf"Override {re.escape(label)}:\s*(\d+x\d+|\d+)", raw, re.IGNORECASE)
    return match.group(1) if match else None


def parse_night_mode(raw: str) -> str | None:
    match = re.search(r"(?:night mode|mode)\s*[:=]\s*(yes|no)", raw, re.IGNORECASE)
    if match:
        return match.group(1).lower()
    lower = raw.lower()
    if "yes" in lower:
        return "yes"
    if "no" in lower:
        return "no"
    return None


def night_mode_backing_command(raw: str) -> tuple[str, ...]:
    """Restore the captured secure setting without inventing a replacement."""
    if raw in {"", "null"}:
        return ("settings", "delete", "secure", "ui_night_mode")
    if "\n" in raw or "\r" in raw:
        raise AuditError("captured ui_night_mode setting contains unexpected newlines")
    return ("settings", "put", "secure", "ui_night_mode", raw)


def restore_state(adb: ADB, baseline: Mapping[str, Any]) -> dict[str, Any]:
    actions: list[dict[str, Any]] = []

    size_override = parse_override(state_stdout(baseline, "wm_size"), "size")
    command = ("wm", "size", size_override) if size_override else ("wm", "size", "reset")
    actions.append(result_record(adb.shell(command, check=False)))

    density_override = parse_override(state_stdout(baseline, "wm_density"), "density")
    command = ("wm", "density", density_override) if density_override else ("wm", "density", "reset")
    actions.append(result_record(adb.shell(command, check=False)))

    font_scale = state_stdout(baseline, "font_scale")
    command = (
        ("settings", "delete", "system", "font_scale")
        if font_scale in {"", "null"}
        else ("settings", "put", "system", "font_scale", font_scale)
    )
    actions.append(result_record(adb.shell(command, check=False)))

    baseline_night_command = state_stdout(baseline, "ui_night_mode_command")
    baseline_night_setting = state_stdout(baseline, "ui_night_mode_setting")
    night_mode = parse_night_mode(baseline_night_command)
    if night_mode is None:
        night_mode = parse_night_mode(baseline_night_setting)
    if night_mode is None:
        raise AuditError("captured night mode is not recognizable; refusing unsafe restore")
    effective_restore = adb.shell(("cmd", "uimode", "night", night_mode), check=False)
    actions.append(
        {
            "step": "restore_effective_night_mode",
            "mode": night_mode,
            **result_record(effective_restore),
        }
    )
    # cmd uimode may asynchronously materialize secure ui_night_mode.  Let the
    # effective mode settle before restoring the backing value captured at the
    # start.  In particular, a captured `null` means delete the key; it does
    # not authorize writing a guessed 0/1 value.
    time.sleep(0.35)
    backing_command = night_mode_backing_command(baseline_night_setting)
    backing_restore = adb.shell(backing_command, check=False)
    actions.append(
        {
            "step": "restore_night_mode_backing",
            "captured_value": baseline_night_setting,
            "command": list(backing_command),
            **result_record(backing_restore),
        }
    )
    actions.append(result_record(adb.shell(("cmd", "statusbar", "collapse"), check=False)))
    actions.append(result_record(adb.shell(("am", "start", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"), check=False)))
    time.sleep(0.35)
    after = capture_state(adb)
    # A second read catches the delayed secure-setting write observed on the
    # high-density matrix.  Restore is accepted only after this state is stable.
    time.sleep(0.35)
    stable = capture_state(adb)
    immutable_keys = tuple(key for key, _ in STATE_COMMANDS if key not in {"wm_size", "wm_density", "font_scale", "ui_night_mode_setting", "ui_night_mode_command"})
    restore_ok = state_equal(baseline, stable, immutable_keys)
    restore_ok = restore_ok and state_stdout(baseline, "wm_size") == state_stdout(stable, "wm_size")
    restore_ok = restore_ok and state_stdout(baseline, "wm_density") == state_stdout(stable, "wm_density")
    restore_ok = restore_ok and state_stdout(baseline, "font_scale") == state_stdout(stable, "font_scale")
    restore_ok = restore_ok and state_stdout(baseline, "ui_night_mode_setting") == state_stdout(stable, "ui_night_mode_setting")
    restore_ok = restore_ok and parse_night_mode(baseline_night_command) == parse_night_mode(state_stdout(stable, "ui_night_mode_command"))
    restore_ok = restore_ok and after == stable
    return {
        "status": "pass" if restore_ok else "incomplete",
        "actions": actions,
        "state_after": after,
        "state_stable": stable,
        "night_mode_restore": {
            "effective_mode": night_mode,
            "captured_backing_value": baseline_night_setting,
            "backing_command": list(backing_command),
            "settled_between_reads": after == stable,
        },
        "exact_match": restore_ok,
    }


def capture_guest_identity(adb: ADB) -> dict[str, Any]:
    boot = adb.shell(("cat", "/proc/sys/kernel/random/boot_id"), check=False)
    fingerprint = adb.shell(("getprop", "ro.build.fingerprint"), check=False)
    home_activity = adb.shell(("cmd", "package", "resolve-activity", "--brief", "dev.meomeoplayer.home"), check=False)
    root_activity = adb.shell(("cmd", "package", "resolve-activity", "--brief", "dev.meomeoplayer.root"), check=False)
    root_service = adb.shell(("dumpsys", "activity", "services", "dev.meomeoplayer.root/.RootConsentService"), check=False)
    return {
        "boot_id": result_record(boot),
        "fingerprint": result_record(fingerprint),
        "home_activity": result_record(home_activity),
        "root_activity": result_record(root_activity),
        "root_service": result_record(root_service),
    }


def guest_identity_value(identity: Mapping[str, Any], key: str) -> str:
    value = identity.get(key)
    return str(value.get("stdout", "")).strip() if isinstance(value, Mapping) else ""


def assert_guest_fence(adb: ADB, baseline: Mapping[str, Any]) -> None:
    boot = guest_identity_value(baseline, "boot_id")
    observed = adb.shell_text(("cat", "/proc/sys/kernel/random/boot_id"), check=False)
    if not boot or observed != boot:
        raise AuditError(f"guest boot identity changed: expected {boot!r}, observed {observed!r}")
    fingerprint = guest_identity_value(baseline, "fingerprint")
    observed_fingerprint = adb.shell_text(("getprop", "ro.build.fingerprint"), check=False)
    if fingerprint and observed_fingerprint != fingerprint:
        raise AuditError("guest build fingerprint changed during matrix")


def parse_version(dumpsys: str) -> tuple[str | None, int | None]:
    name_match = re.search(r"versionName[=:]([^\s]+)", dumpsys)
    code_match = re.search(r"versionCode[=:](\d+)", dumpsys)
    return (name_match.group(1) if name_match else None, int(code_match.group(1)) if code_match else None)


def package_snapshot(adb: ADB, package: str) -> dict[str, Any]:
    dump = adb.shell(("dumpsys", "package", package), check=False)
    path_result = adb.shell(("pm", "path", package), check=False)
    if dump.returncode != 0:
        raise AuditError(
            f"dumpsys package {package} returned {dump.returncode}; refusing an unverified package"
        )
    if path_result.returncode != 0:
        raise AuditError(
            f"pm path {package} returned {path_result.returncode}; refusing an unverified package"
        )
    apk_paths = []
    for line in path_result.stdout_text.splitlines():
        prefix, separator, value = line.partition(":")
        if separator and prefix in {"package", "split"} and value.strip():
            apk_paths.append(value.strip())
    if not apk_paths:
        raise AuditError(f"pm path {package} returned no APK path")
    if len(apk_paths) != 1:
        raise AuditError(
            f"unsupported split APK layout for {package}: pm path returned {len(apk_paths)} paths"
        )
    apk_path = apk_paths[0]
    package_match = re.search(r"(?m)^\s*Package\s+\[([^\]]+)\]", dump.stdout_text)
    dumpsys_package_name = package_match.group(1).strip() if package_match else None
    if dumpsys_package_name != package:
        raise AuditError(
            f"dumpsys package identity mismatch for {package}: observed {dumpsys_package_name!r}"
        )
    apk = adb.exec_out(("cat", apk_path), check=False)
    if apk.returncode != 0 or not apk.stdout:
        raise AuditError(
            f"cannot read the single base APK for {package}: exec-out returned {apk.returncode}"
        )
    apk_bytes = len(apk.stdout)
    apk_sha = sha256_bytes(apk.stdout)
    version_name, version_code = parse_version(dump.stdout_text)
    if version_name is None or version_code is None:
        raise AuditError(f"dumpsys package {package} has no parseable version identity")
    return {
        "package": package,
        "version_name": version_name,
        "version_code": version_code,
        "apk_path": apk_path,
        "apk_bytes": apk_bytes,
        "apk_sha256": apk_sha,
        "dumpsys_returncode": dump.returncode,
        "pm_path_returncode": path_result.returncode,
        "apk_readable": apk_sha is not None,
        "pm_path_count": len(apk_paths),
        "dumpsys_package_name": dumpsys_package_name,
        "split_apk_supported": False,
    }


def _is_sha256(value: Any) -> bool:
    return (
        isinstance(value, str)
        and len(value) == 64
        and all(character in "0123456789abcdefABCDEF" for character in value)
    )


def _session_distribution_identity(binding: SessionBinding) -> dict[str, Any]:
    """Normalize the session producer's one canonical distribution record.

    The current session schema calls the inventory fingerprint
    ``distribution_identity.image_sha256``.  That field is explicitly
    normalized to the runtime receipt's ``distribution_inventory_sha256``;
    it is never treated as a raw ``system.img`` hash.  Top-level aliases and
    alternate spellings are rejected so a stale or conflicting identity cannot
    accidentally satisfy preflight.
    """

    record = binding.raw_session
    forbidden_top_level = {
        "system_image_sha256",
        "systemImageSHA256",
        "image_sha256",
        "imageSHA256",
        "distribution_inventory_sha256",
    }
    present = sorted(key for key in forbidden_top_level if key in record)
    if present:
        raise AuditError(
            "session has ambiguous top-level distribution identity aliases: "
            + ", ".join(present)
        )
    distribution = record.get("distribution_identity")
    if not isinstance(distribution, Mapping):
        raise AuditError("session has no distribution_identity object")
    required = ("release_id", "manifest_sha256", "engine_sha256", "adb_sha256", "image_sha256", "package_root")
    missing = [key for key in required if key not in distribution]
    if missing:
        raise AuditError("session distribution_identity is incomplete: " + ", ".join(missing))
    forbidden_nested = {"system_image_sha256", "systemImageSHA256", "imageSHA256", "distribution_inventory_sha256"}
    nested_aliases = sorted(key for key in forbidden_nested if key in distribution)
    if nested_aliases:
        raise AuditError(
            "session distribution_identity has ambiguous aliases: " + ", ".join(nested_aliases)
        )
    for field in ("manifest_sha256", "engine_sha256", "adb_sha256", "image_sha256"):
        if not _is_sha256(distribution.get(field)):
            raise AuditError(f"session distribution_identity {field} is not a 256-bit digest")
    for field in ("release_id", "package_root"):
        if not isinstance(distribution.get(field), str) or not distribution[field].strip():
            raise AuditError(f"session distribution_identity {field} is empty")
    return {
        "kind": "canonical_distribution_identity",
        "release_id": distribution["release_id"],
        "manifest_sha256": str(distribution["manifest_sha256"]).lower(),
        "engine_sha256": str(distribution["engine_sha256"]).lower(),
        "adb_sha256": str(distribution["adb_sha256"]).lower(),
        "distribution_inventory_sha256": str(distribution["image_sha256"]).lower(),
        "package_root": distribution["package_root"],
    }


def _recompute_session_distribution_inventory(
    binding: SessionBinding,
    distribution: Mapping[str, Any],
) -> str:
    """Recompute the Swift image-inventory digest from session metadata.

    ``AndroidRuntimeDistributionBinding.imageInventorySHA256`` hashes the
    ordered records under the session's image directory using path, kind,
    size, lowercase content digest and optional target, separated by U+001F.
    This is a metadata check; it does not reread multi-gigabyte image files.
    """

    package_root = file_url_path(distribution["package_root"])
    manifest_path = package_root / "system.json"
    image_directory_raw = binding.raw_session.get("imageDirectory")
    image_directory = file_url_path(image_directory_raw)
    try:
        relative_image_directory = image_directory.relative_to(package_root).as_posix()
    except ValueError as exc:
        raise AuditError("session imageDirectory is outside distribution package_root") from exc
    if not manifest_path.is_file():
        raise AuditError(f"session distribution manifest is unavailable: {manifest_path}")
    try:
        manifest_bytes = manifest_path.read_bytes()
        manifest = json.loads(manifest_bytes.decode("utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        raise AuditError(f"cannot read session distribution manifest: {exc}") from exc
    if sha256_bytes(manifest_bytes).lower() != str(distribution["manifest_sha256"]).lower():
        raise AuditError("session distribution manifest hash disagrees with distribution identity")
    if not isinstance(manifest, Mapping) or not isinstance(manifest.get("files"), list):
        raise AuditError("session distribution manifest has no files list")
    prefix = relative_image_directory.rstrip("/") + "/"
    records: list[str] = []
    selected = []
    for entry in manifest["files"]:
        if not isinstance(entry, Mapping) or not isinstance(entry.get("path"), str):
            raise AuditError("session distribution manifest contains an invalid file record")
        if entry["path"] == relative_image_directory or entry["path"].startswith(prefix):
            selected.append(entry)
    for entry in sorted(selected, key=lambda item: str(item["path"])):
        path = entry["path"]
        kind = entry.get("kind")
        size = entry.get("size")
        digest = entry.get("sha256")
        target = entry.get("target") or ""
        if not isinstance(kind, str) or isinstance(size, bool) or not isinstance(size, (int, float)):
            raise AuditError("session image inventory contains an invalid kind or size")
        if not _is_sha256(digest):
            raise AuditError("session image inventory contains an invalid SHA-256")
        records.append("\x1f".join((path, kind, str(size), str(digest).lower(), str(target))))
    return sha256_bytes("\n".join(records).encode("utf-8"))


def preflight_runtime_binding(
    plan: Mapping[str, Any],
    binding: SessionBinding,
    packages: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    """Verify the selected release and live package bytes before case 1.

    This helper is deliberately read-only.  ``live_report`` invokes it after
    identity/state/package snapshots and before resolving or configuring any
    matrix case.  A mismatch raises ``AuditError``; callers must not restore or
    mutate guest state for that pre-mutation failure.
    """

    release = plan.get("release")
    if not isinstance(release, Mapping):
        raise AuditError("plan has no release binding for runtime preflight")
    binding_kind = release.get("binding_kind", "image_membership")
    if binding_kind not in {"image_membership", "runtime_app_binding"}:
        raise AuditError(f"unsupported release binding kind: {binding_kind!r}")
    evidence: dict[str, Any] = {
        "status": "pass",
        "binding_kind": binding_kind,
        "packages": {},
    }
    for key, package in (("home", REQUIRED_PACKAGES[0]), ("root", REQUIRED_PACKAGES[1])):
        expected = release.get(key)
        observed = packages.get(package)
        if not isinstance(expected, Mapping):
            raise AuditError(f"release has no expected {key} package identity")
        if not isinstance(observed, Mapping):
            raise AuditError(f"preflight did not capture {package} package identity")
        checks = {
            "package": observed.get("package") == expected.get("package") == package,
            "version_name": observed.get("version_name") == expected.get("version_name"),
            "version_code": observed.get("version_code") == expected.get("version_code"),
            "dumpsys_returncode": observed.get("dumpsys_returncode") == 0,
            "pm_path_returncode": observed.get("pm_path_returncode") == 0,
            "dumpsys_package_name": observed.get("dumpsys_package_name") == package,
            "pm_path_count": observed.get("pm_path_count") == 1,
            "split_apk_supported": observed.get("split_apk_supported") is False,
            "apk_sha256": (
                _is_sha256(observed.get("apk_sha256"))
                and str(observed.get("apk_sha256")).lower() == str(expected.get("apk_sha256", "")).lower()
            ),
            "apk_readable": observed.get("apk_readable") is True,
        }
        evidence["packages"][key] = {
            "expected": {
                "package": expected.get("package"),
                "version_name": expected.get("version_name"),
                "version_code": expected.get("version_code"),
                "apk_sha256": expected.get("apk_sha256"),
            },
            "observed": {
                "package": observed.get("package"),
                "version_name": observed.get("version_name"),
                "version_code": observed.get("version_code"),
                "apk_sha256": observed.get("apk_sha256"),
                "apk_readable": observed.get("apk_readable"),
                "dumpsys_returncode": observed.get("dumpsys_returncode"),
                "pm_path_returncode": observed.get("pm_path_returncode"),
                "dumpsys_package_name": observed.get("dumpsys_package_name"),
                "pm_path_count": observed.get("pm_path_count"),
                "split_apk_supported": observed.get("split_apk_supported"),
            },
            "checks": checks,
        }
        failed = [name for name, passed in checks.items() if not passed]
        if failed:
            raise AuditError(
                f"runtime package preflight mismatch for {package}: {', '.join(failed)}; "
                "refusing the first case before any guest mutation"
            )

    if binding_kind == "runtime_app_binding":
        expected_session = release.get("session_binding")
        if not isinstance(expected_session, Mapping):
            raise AuditError("runtime release has no session_binding for preflight")
        expected_distribution = release.get("distribution_identity")
        if not isinstance(expected_distribution, Mapping):
            raise AuditError("runtime release has no distribution_identity for preflight")
        observed_distribution = _session_distribution_identity(binding)
        recomputed_inventory = _recompute_session_distribution_inventory(
            binding,
            observed_distribution,
        )
        observed_package_root = str(observed_distribution["package_root"]).replace("\\", "/").rstrip("/").rsplit("/", 1)[-1]
        expected_package_root = str(expected_distribution.get("package_root", "")).replace("\\", "/").rstrip("/").rsplit("/", 1)[-1]
        observed_session = {
            "deviceID": binding.identity.get("deviceID"),
            "epoch": binding.identity.get("epoch"),
            "distribution_identity": observed_distribution,
        }
        session_checks = {
            "deviceID": observed_session["deviceID"] == expected_session.get("deviceID"),
            "epoch": observed_session["epoch"] == expected_session.get("epoch"),
            "release_id": observed_distribution["release_id"] == expected_distribution.get("release_id") == release.get("release_id"),
            "manifest_sha256": observed_distribution["manifest_sha256"] == str(expected_distribution.get("manifest_sha256", "")).lower(),
            "engine_sha256": observed_distribution["engine_sha256"] == str(expected_distribution.get("engine_sha256", "")).lower(),
            "adb_sha256": observed_distribution["adb_sha256"] == str(expected_distribution.get("adb_sha256", "")).lower(),
            "distribution_inventory_sha256": (
                observed_distribution["distribution_inventory_sha256"] == str(expected_session.get("distribution_inventory_sha256", "")).lower()
                and observed_distribution["distribution_inventory_sha256"] == str(expected_distribution.get("distribution_inventory_sha256", "")).lower()
                and recomputed_inventory == observed_distribution["distribution_inventory_sha256"]
            ),
            "package_root": observed_package_root == expected_package_root,
        }
        evidence["session"] = {
            "expected": {
                "deviceID": expected_session.get("deviceID"),
                "epoch": expected_session.get("epoch"),
                "distribution_identity": expected_distribution,
            },
            "observed": observed_session,
            "recomputed_distribution_inventory_sha256": recomputed_inventory,
            "checks": session_checks,
        }
        failed = [name for name, passed in session_checks.items() if not passed]
        if failed:
            raise AuditError(
                "runtime session binding mismatch: "
                f"{', '.join(failed)}; refusing the first case before any guest mutation"
            )
    return evidence


def host_config(binding: SessionBinding, plan: Mapping[str, Any]) -> dict[str, Any]:
    release = plan.get("release") if isinstance(plan.get("release"), Mapping) else {}
    config = {
        "platform": platform.system(),
        "platform_release": platform.release(),
        "machine": platform.machine(),
        "python": platform.python_version(),
        "session": binding.public_identity,
        "plan_schema": plan.get("schema"),
    }
    if release.get("binding_kind", "image_membership") == "runtime_app_binding":
        config["runtime_app_binding"] = {
            "release_id": release.get("release_id"),
            "release_label": release.get("release_label"),
            "binding_schema": release.get("binding_schema"),
            "runtime_binding_file": release.get("runtime_binding_file"),
            "runtime_binding_sha256": release.get("runtime_binding_sha256"),
            "distribution_identity": release.get("distribution_identity"),
            "distribution_manifest": release.get("distribution_manifest"),
            "raw_system_image": release.get("raw_system_image"),
            "session_binding": release.get("session_binding"),
            "source_contracts": release.get("source_contracts"),
            "apps": {
                key: {
                    field: value
                    for field, value in app.items()
                    if field in {
                        "package",
                        "version_name",
                        "version_code",
                        "apk_sha256",
                        "resource_proof_path",
                        "resource_proof_file",
                        "resource_proof_sha256",
                        "signer_cert_sha256",
                        "signer_source",
                        "source_manifest_sha256",
                    }
                }
                for key in ("home", "root")
                if isinstance(app := release.get(key), Mapping)
            },
        }
    else:
        config["image_membership"] = {
            "release_label": release.get("release_label"),
            "source_image_sha256": release.get("source_image_sha256"),
            "membership_file": release.get("membership_file"),
        }
    return config


def png_dimensions(data: bytes) -> tuple[int, int]:
    if len(data) < 24 or data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise AuditError("screenshot is not a valid PNG with an IHDR")
    width = int.from_bytes(data[16:20], "big")
    height = int.from_bytes(data[20:24], "big")
    if width <= 0 or height <= 0:
        raise AuditError("screenshot has invalid dimensions")
    return width, height


def parse_bounds(raw: str | None) -> tuple[int, int, int, int] | None:
    if not isinstance(raw, str):
        return None
    match = re.fullmatch(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]", raw.strip())
    if not match:
        return None
    left, top, right, bottom = (int(value) for value in match.groups())
    if right < left or bottom < top:
        return None
    return left, top, right, bottom


def intersection_area(first: tuple[int, int, int, int], second: tuple[int, int, int, int]) -> int:
    left = max(first[0], second[0])
    top = max(first[1], second[1])
    right = min(first[2], second[2])
    bottom = min(first[3], second[3])
    return max(0, right - left) * max(0, bottom - top)


def _meaningful(element: ET.Element) -> bool:
    return any(
        element.attrib.get(key, "").strip()
        for key in ("text", "content-desc", "resource-id", "class")
    )


def audit_hierarchy(
    xml_bytes: bytes,
    width: int,
    height: int,
    *,
    density_dpi: int = 160,
    font_scale: float = 1.0,
) -> dict[str, Any]:
    """Measure bounds and accessibility geometry from a UIAutomator dump.

    UIAutomator exposes rendered bounds and labels, but it does not expose
    font ascent/descent or the final rasterized glyph metrics.  The report
    therefore records measured label bounds and explicitly leaves font
    metrics for manual visual/instrumentation review.
    """
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        return {"status": "incomplete", "parse_error": str(exc), "node_count": 0}
    nodes: list[dict[str, Any]] = []
    label_metrics: list[dict[str, Any]] = []
    touch_target_violations: list[dict[str, Any]] = []
    invalid_bounds: list[dict[str, Any]] = []
    if not isinstance(density_dpi, int) or density_dpi <= 0:
        density_dpi = 160
    if not isinstance(font_scale, (int, float)) or not math.isfinite(float(font_scale)):
        font_scale = 1.0

    def px_to_dp(value: int) -> float:
        return value * 160.0 / density_dpi

    def visit(
        element: ET.Element,
        path: tuple[int, ...],
        parent_path: tuple[int, ...],
        ancestor_visible: bool = True,
    ) -> None:
        raw_bounds = element.attrib.get("bounds")
        bounds = parse_bounds(raw_bounds)
        if raw_bounds and bounds is None:
            invalid_bounds.append({"path": "/".join(map(str, path)), "bounds": raw_bounds})
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if bounds is not None and visible:
            children = list(element)
            interactive = element.attrib.get("clickable") == "true" or element.attrib.get("focusable") == "true"
            leaf_label = _meaningful(element) and not any(_meaningful(child) for child in children)
            text = element.attrib.get("text", "").strip()
            content_desc = element.attrib.get("content-desc", "").strip()
            resource_id = element.attrib.get("resource-id", "").strip()
            label = text or content_desc or resource_id or element.attrib.get("class", "")
            width_px = max(0, bounds[2] - bounds[0])
            height_px = max(0, bounds[3] - bounds[1])
            if interactive and (
                px_to_dp(width_px) < 48.0 or px_to_dp(height_px) < 48.0
            ):
                touch_target_violations.append(
                    {
                        "path": "/".join(map(str, path)),
                        "label": label[:160],
                        "bounds": bounds,
                        "width_px": width_px,
                        "height_px": height_px,
                        "width_dp": round(px_to_dp(width_px), 3),
                        "height_dp": round(px_to_dp(height_px), 3),
                        "density_dpi": density_dpi,
                    }
                )
            if text or content_desc or resource_id:
                label_metrics.append(
                    {
                        "path": "/".join(map(str, path)),
                        "text": text or None,
                        "content_desc": content_desc or None,
                        "resource_id": resource_id or None,
                        "class": element.attrib.get("class", "") or None,
                        "bounds": bounds,
                        "width_px": width_px,
                        "height_px": height_px,
                        "width_dp": round(px_to_dp(width_px), 3),
                        "height_dp": round(px_to_dp(height_px), 3),
                        "line_count": max(
                            len((text or content_desc).splitlines()), 1
                        ),
                        "character_count": len(text or content_desc),
                        "font_scale": float(font_scale),
                    }
                )
            if interactive or leaf_label:
                nodes.append(
                    {
                        "path": "/".join(map(str, path)),
                        "parent_path": "/".join(map(str, parent_path)),
                        "bounds": bounds,
                        "clickable": interactive,
                        "label": label[:160],
                    }
                )
        for index, child in enumerate(element):
            visit(child, (*path, index), path, visible)

    visit(root, (), ())
    clipped = [
        {"path": node["path"], "label": node["label"], "bounds": node["bounds"]}
        for node in nodes
        if node["bounds"][0] < 0
        or node["bounds"][1] < 0
        or node["bounds"][2] > width
        or node["bounds"][3] > height
    ]
    overlap_pairs: list[dict[str, Any]] = []
    by_parent: dict[str, list[dict[str, Any]]] = {}
    for node in nodes:
        if node["clickable"]:
            by_parent.setdefault(node["parent_path"], []).append(node)
    for siblings in by_parent.values():
        for index, first in enumerate(siblings):
            for second in siblings[index + 1 :]:
                area = intersection_area(first["bounds"], second["bounds"])
                if area:
                    overlap_pairs.append(
                        {
                            "first": {"path": first["path"], "label": first["label"], "bounds": first["bounds"]},
                            "second": {"path": second["path"], "label": second["label"], "bounds": second["bounds"]},
                            "intersection_area_px": area,
                        }
                    )
    status = (
        "pass"
        if not invalid_bounds
        and not clipped
        and not overlap_pairs
        and not touch_target_violations
        else "incomplete"
    )
    return {
        "status": status,
        "screen": {"width_px": width, "height_px": height},
        "density_dpi": density_dpi,
        "font_scale": float(font_scale),
        "node_count": len(nodes),
        "interactive_node_count": sum(1 for node in nodes if node["clickable"]),
        "invalid_bounds": invalid_bounds,
        "clipped_nodes": clipped,
        "interactive_overlap_pairs": overlap_pairs,
        "touch_target_min_dp": 48,
        "touch_target_violations": touch_target_violations,
        "label_metrics": label_metrics,
        "font_metrics_available": False,
        "label_notes": (
            "UIAutomator provides text/content-desc and rendered bounds only; "
            "font ascent, descent, baseline and glyph clipping require manual "
            "visual review or guest instrumentation."
        ),
    }


def dump_hierarchy(
    adb: ADB,
    *,
    compressed: bool = True,
) -> tuple[bytes, dict[str, Any]]:
    """Return one current UIAutomator XML dump and its command evidence."""
    remote = f"/data/local/tmp/meomeo-visual-interaction-{uuid.uuid4().hex}.xml"
    dump_args: tuple[str, ...] = ("uiautomator", "dump")
    if compressed:
        dump_args += ("--compressed",)
    dump_args += (remote,)
    dump = adb.shell(dump_args, check=False)
    xml_result = adb.exec_out(("cat", remote), check=False)
    adb.shell(("rm", "-f", remote), check=False)
    if dump.returncode != 0 or xml_result.returncode != 0 or not xml_result.stdout:
        raise AuditError(
            "uiautomator interaction dump failed: "
            f"dump={dump.returncode}, cat={xml_result.returncode}"
        )
    return xml_result.stdout, {
        "compressed": compressed,
        "dump": result_record(dump),
        "cat": result_record(xml_result),
    }


def visible_nodes(
    xml_bytes: bytes,
    *,
    content_desc: str | None = None,
    class_suffix: str | None = None,
    clickable: bool | None = None,
    focusable: bool | None = None,
    scrollable: bool | None = None,
) -> list[tuple[tuple[int, int, int, int], ET.Element]]:
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse interaction hierarchy: {exc}") from exc
    matches: list[tuple[tuple[int, int, int, int], ET.Element]] = []

    def visit(element: ET.Element, ancestor_visible: bool) -> None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if visible:
            if content_desc is not None and element.attrib.get("content-desc", "") != content_desc:
                pass
            elif class_suffix is not None and not element.attrib.get("class", "").endswith(class_suffix):
                pass
            elif clickable is not None and (element.attrib.get("clickable") == "true") != clickable:
                pass
            elif focusable is not None and (element.attrib.get("focusable") == "true") != focusable:
                pass
            elif scrollable is not None and (element.attrib.get("scrollable") == "true") != scrollable:
                pass
            else:
                bounds = parse_bounds(element.attrib.get("bounds"))
                if bounds is not None:
                    matches.append((bounds, element))
        for child in element:
            visit(child, visible)

    visit(root, True)
    return matches


def _is_quick_settings_scroll_container(element: ET.Element) -> bool:
    """Recognize only the SystemUI QS overflow container.

    A generic ``scrollable=true`` node is not sufficient evidence here.  The
    shade also exposes scrollable-looking pager and notification nodes, and a
    broad match could send an input gesture to the wrong surface.  The
    resource id is the AOSP ``expanded_qs_scroll_view`` contract; the class
    suffix covers the corresponding ``NonInterceptingScrollView`` used by
    some SystemUI builds.
    """
    resource_id = element.attrib.get("resource-id", "")
    class_name = element.attrib.get("class", "")
    return resource_id.endswith("expanded_qs_scroll_view") or class_name.endswith(
        "NonInterceptingScrollView"
    )


def quick_settings_scroll_target(
    xml_bytes: bytes,
    screen_bounds: tuple[int, int, int, int],
) -> dict[str, Any]:
    """Find a safe, exposed Quick Settings overflow viewport.

    This helper intentionally returns a blocked result when SystemUI does not
    expose the known viewport or mark it scrollable.  Callers must not replace
    that result with a whole-screen swipe or a guessed coordinate.
    """
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse Quick Settings hierarchy: {exc}") from exc

    candidates: list[dict[str, Any]] = []

    def visit(element: ET.Element, ancestor_visible: bool) -> None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if visible and _is_quick_settings_scroll_container(element):
            bounds = parse_bounds(element.attrib.get("bounds"))
            if bounds is not None:
                width_px = max(0, bounds[2] - bounds[0])
                height_px = max(0, bounds[3] - bounds[1])
                within_screen = (
                    bounds[0] >= screen_bounds[0]
                    and bounds[1] >= screen_bounds[1]
                    and bounds[2] <= screen_bounds[2]
                    and bounds[3] <= screen_bounds[3]
                )
                candidates.append(
                    {
                        "class": element.attrib.get("class", ""),
                        "resource_id": element.attrib.get("resource-id", ""),
                        "bounds": bounds,
                        "width_px": width_px,
                        "height_px": height_px,
                        "scrollable": element.attrib.get("scrollable") == "true",
                        "within_screen": within_screen,
                        "visible_to_user": True,
                    }
                )
        for child in element:
            visit(child, visible)

    visit(root, True)
    usable = [
        candidate
        for candidate in candidates
        if candidate["scrollable"]
        and candidate["within_screen"]
        and candidate["width_px"] >= 20
        and candidate["height_px"] >= 96
    ]
    if usable:
        selected = max(
            usable,
            key=lambda candidate: candidate["width_px"] * candidate["height_px"],
        )
        return {
            "status": "ready",
            "selected": selected,
            "candidates": candidates,
            "known_container_exposed": True,
            "scrollable_node_exposed": True,
        }
    if candidates:
        reasons: list[str] = []
        if not any(candidate["scrollable"] for candidate in candidates):
            reasons.append("known container is not marked scrollable")
        if not any(candidate["within_screen"] for candidate in candidates):
            reasons.append("known container bounds are outside the screenshot")
        if not any(
            candidate["width_px"] >= 20 and candidate["height_px"] >= 96
            for candidate in candidates
        ):
            reasons.append("known container is too small for a bounded interior swipe")
        return {
            "status": "blocked",
            "reason": "; ".join(reasons) or "known container cannot be targeted safely",
            "selected": None,
            "candidates": candidates,
            "known_container_exposed": True,
            "scrollable_node_exposed": any(candidate["scrollable"] for candidate in candidates),
        }
    return {
        "status": "blocked",
        "reason": (
            "SystemUI did not expose expanded_qs_scroll_view or "
            "NonInterceptingScrollView in the current hierarchy"
        ),
        "selected": None,
        "candidates": [],
        "known_container_exposed": False,
        "scrollable_node_exposed": False,
    }


def quick_settings_scroll_content_fingerprint(
    xml_bytes: bytes,
    target: Mapping[str, Any],
) -> dict[str, Any]:
    """Hash visible descendants of the selected QS viewport.

    The fingerprint is scoped to the selected SystemUI subtree, so a changing
    clock or host status bar cannot masquerade as scroll movement.  It is
    evidence that the bounded gesture changed the exposed hierarchy; it does
    not establish that every tile is reachable.
    """
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse Quick Settings fingerprint hierarchy: {exc}") from exc
    target_bounds = tuple(target["bounds"])
    target_class = str(target.get("class", ""))
    target_resource_id = str(target.get("resource_id", ""))
    records: list[dict[str, Any]] = []

    def find_target(element: ET.Element, ancestor_visible: bool) -> ET.Element | None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if not visible:
            return None
        bounds = parse_bounds(element.attrib.get("bounds"))
        if bounds is None:
            for child in element:
                found = find_target(child, visible)
                if found is not None:
                    return found
            return None
        if (
            _is_quick_settings_scroll_container(element)
            and bounds == target_bounds
            and element.attrib.get("class", "") == target_class
            and element.attrib.get("resource-id", "") == target_resource_id
        ):
            return element
        for child in element:
            found = find_target(child, visible)
            if found is not None:
                return found
        return None

    selected_element = find_target(root, True)
    if selected_element is None:
        return {"sha256": None, "node_count": 0, "target_found": False}

    def collect(element: ET.Element, ancestor_visible: bool) -> None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if not visible:
            return
        bounds = parse_bounds(element.attrib.get("bounds"))
        if bounds is not None and intersection_area(bounds, target_bounds) > 0:
            records.append(
                {
                    "class": element.attrib.get("class", ""),
                    "resource_id": element.attrib.get("resource-id", ""),
                    "text": element.attrib.get("text", ""),
                    "content_desc": element.attrib.get("content-desc", ""),
                    "bounds": bounds,
                    "clickable": element.attrib.get("clickable") == "true",
                    "scrollable": element.attrib.get("scrollable") == "true",
                }
            )
        for child in element:
            collect(child, visible)

    collect(selected_element, True)
    encoded = json.dumps(records, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode(
        "utf-8"
    )
    return {
        "sha256": sha256_bytes(encoded),
        "node_count": len(records),
        "target_found": True,
    }


def quick_settings_container_is_interior(
    target_bounds: tuple[int, int, int, int],
    root_bounds: tuple[int, int, int, int] | None,
) -> bool:
    """Require visible separation from the hierarchy's header/footer edges."""
    if root_bounds is None:
        return False
    return (
        target_bounds[0] >= root_bounds[0]
        and target_bounds[1] > root_bounds[1]
        and target_bounds[2] <= root_bounds[2]
        and target_bounds[3] < root_bounds[3]
    )


def exact_text_nodes(
    xml_bytes: bytes,
    text: str,
    *,
    exclude_class_suffix: str | None = None,
) -> list[tuple[tuple[int, int, int, int], ET.Element]]:
    """Find visible nodes with an exact rendered text value."""
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse text hierarchy: {exc}") from exc
    matches: list[tuple[tuple[int, int, int, int], ET.Element]] = []

    def visit(element: ET.Element, ancestor_visible: bool) -> None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if visible and element.attrib.get("text", "") == text:
            if not (
                exclude_class_suffix is not None
                and element.attrib.get("class", "").endswith(exclude_class_suffix)
            ):
                bounds = parse_bounds(element.attrib.get("bounds"))
                if bounds is not None:
                    matches.append((bounds, element))
        for child in element:
            visit(child, visible)

    visit(root, True)
    return matches


def search_field_nodes(
    xml_bytes: bytes,
) -> list[tuple[tuple[int, int, int, int], ET.Element]]:
    return visible_nodes(
        xml_bytes,
        content_desc="Search apps",
        class_suffix="EditText",
        focusable=True,
    )


def edit_text_query(element: ET.Element) -> str:
    """Return the user query, treating Android's duplicated hint as empty."""
    text = element.attrib.get("text", "")
    hint = element.attrib.get("hint", "")
    if hint and text == hint:
        return ""
    return text


def home_state_observation(xml_bytes: bytes) -> dict[str, Any]:
    """Describe the launcher state required before a Home surface capture."""
    drawer_nodes = visible_nodes(xml_bytes, content_desc="App drawer")
    drawer_text_nodes = exact_text_nodes(xml_bytes, "App drawer")
    search_fields = search_field_nodes(xml_bytes)
    search_pills = visible_nodes(xml_bytes, content_desc="Search apps", clickable=True)
    return {
        "drawer_visible": bool(drawer_nodes or drawer_text_nodes),
        "search_field_visible": bool(search_fields),
        "search_pill_visible": bool(search_pills),
        "drawer_node_count": len(drawer_nodes) + len(drawer_text_nodes),
        "search_field_node_count": len(search_fields),
        "search_pill_node_count": len(search_pills),
    }


def assert_home_hierarchy(xml_bytes: bytes) -> dict[str, Any]:
    """Require an actual launcher surface, rather than a stale drawer capture."""
    observation = home_state_observation(xml_bytes)
    if observation["drawer_visible"] or observation["search_field_visible"]:
        raise AuditError(
            "Home verification found an open app drawer or Search apps EditText"
        )
    if not observation["search_pill_visible"]:
        raise AuditError("Home verification found no clickable Search apps affordance")
    return observation


def start_and_verify_home(adb: ADB) -> list[dict[str, Any]]:
    """Return Home to the launcher state and reject a stale open drawer."""
    actions: list[dict[str, Any]] = []
    home_key = adb.shell(("input", "keyevent", "KEYCODE_HOME"), check=False)
    actions.append({"step": "press_home", **result_record(home_key)})
    start = adb.shell(
        ("am", "start", "-W", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME"),
        check=False,
    )
    actions.append({"step": "launch_home", **result_record(start)})
    time.sleep(0.3)
    xml, dump_record = dump_hierarchy(adb)
    actions.append({"step": "verify_home_state", **dump_record})
    observation = assert_home_hierarchy(xml)
    actions.append({"step": "home_state_assertion", **observation})
    return actions


def tap_node(adb: ADB, bounds: tuple[int, int, int, int]) -> dict[str, Any]:
    left, top, right, bottom = bounds
    if right <= left or bottom <= top:
        raise AuditError(f"cannot tap a zero-area node: {bounds!r}")
    x = (left + right) // 2
    y = (top + bottom) // 2
    result = adb.shell(("input", "tap", str(x), str(y)), check=False)
    if result.returncode != 0:
        raise AuditError(f"input tap failed at {x},{y}: {result.stderr_text.strip()}")
    return {"command": ["input", "tap", str(x), str(y)], **result_record(result)}


def open_drawer_and_query(
    adb: ADB,
    query: str,
    *,
    expect_empty: bool,
) -> list[dict[str, Any]]:
    """Open Home's drawer, clear stale state, enter one exact query and verify it."""
    actions: list[dict[str, Any]] = []
    actions.extend(start_and_verify_home(adb))
    xml, dump_record = dump_hierarchy(adb)
    actions.append({"step": "find_home_search", **dump_record})
    search_nodes = visible_nodes(xml, content_desc="Search apps", clickable=True)
    if not search_nodes:
        raise AuditError("Home Search apps affordance was not found in the hierarchy")
    actions.append({"step": "tap_home_search", **tap_node(adb, search_nodes[0][0])})
    time.sleep(0.25)
    xml, dump_record = dump_hierarchy(adb)
    actions.append({"step": "find_drawer_search", **dump_record})
    field_nodes = search_field_nodes(xml)
    if not field_nodes:
        raise AuditError("app drawer Search apps EditText was not found")
    current_text = edit_text_query(field_nodes[0][1])
    if current_text:
        clear_nodes = visible_nodes(xml, content_desc="Clear search")
        if clear_nodes:
            actions.append({"step": "clear_stale_query", **tap_node(adb, clear_nodes[0][0])})
        else:
            # This is only a fallback for a stale field whose native clear
            # affordance has not become visible yet.  keycombination is an
            # argument-list ADB operation; it avoids shell quoting and is
            # verified by a fresh hierarchy dump before typing.
            actions.append(
                {
                    "step": "focus_stale_field_for_fallback_clear",
                    **tap_node(adb, field_nodes[0][0]),
                }
            )
            select_all = adb.shell(("input", "keycombination", "113", "29"), check=False)
            actions.append({"step": "select_stale_query", **result_record(select_all)})
            delete = adb.shell(("input", "keyevent", "KEYCODE_DEL"), check=False)
            actions.append({"step": "delete_stale_query", **result_record(delete)})
        time.sleep(0.2)
        xml, clear_dump_record = dump_hierarchy(adb)
        actions.append({"step": "verify_stale_query_cleared", **clear_dump_record})
        field_nodes = search_field_nodes(xml)
        if not field_nodes or edit_text_query(field_nodes[0][1]):
            raise AuditError("native drawer clear did not empty the stale query")
    # Reacquire the field after clearing: the TextWatcher rebuilds the filtered
    # grid, so the earlier UIAutomator node is deliberately considered stale.
    field_nodes = search_field_nodes(xml)
    if not field_nodes:
        raise AuditError("drawer Search apps EditText disappeared after clear")
    actions.append({"step": "focus_drawer_search", **tap_node(adb, field_nodes[0][0])})
    time.sleep(0.1)
    entered = adb.shell(("input", "text", query), check=False)
    if entered.returncode != 0:
        raise AuditError(f"drawer query input failed: {entered.stderr_text.strip()}")
    actions.append({"step": "enter_query", "query": query, **result_record(entered)})
    time.sleep(0.25)
    # Keep the drawer and its filtered state visible while excluding the IME
    # from the surface screenshot.  A normal Back key is reversible and does
    # not stop Home or the Root watcher.
    hide_ime = adb.shell(("input", "keyevent", "KEYCODE_BACK"), check=False)
    actions.append({"step": "dismiss_ime", **result_record(hide_ime)})
    time.sleep(0.2)
    final_xml, final_dump_record = dump_hierarchy(adb)
    actions.append({"step": "verify_query_and_result", **final_dump_record})
    final_fields = search_field_nodes(final_xml)
    observed_query = edit_text_query(final_fields[0][1]) if final_fields else None
    if observed_query != query:
        raise AuditError(
            f"drawer query mismatch: expected {query!r}, observed {observed_query!r}"
        )
    if expect_empty:
        empty_nodes = exact_text_nodes(final_xml, "No matching apps")
        if not empty_nodes:
            raise AuditError("drawer empty query has no visible 'No matching apps' state")
        validation = {
            "query": query,
            "observed_query": observed_query,
            "empty_state_visible": True,
            "settings_result_visible": False,
        }
    else:
        settings_nodes = exact_text_nodes(
            final_xml,
            "Settings",
            exclude_class_suffix="EditText",
        )
        if not settings_nodes:
            raise AuditError(
                "drawer filled query has no visible Settings result; refusing a false filled capture"
            )
        validation = {
            "query": query,
            "observed_query": observed_query,
            "empty_state_visible": False,
            "settings_result_visible": True,
            "settings_result_bounds": settings_nodes[0][0],
        }
    actions.append({"step": "drawer_state_assertion", **validation})
    return actions


def write_bytes(path: Path, data: bytes) -> dict[str, Any]:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return {"path": str(path), "bytes": len(data), "sha256": sha256_bytes(data)}


def capture_surface(
    adb: ADB,
    case_dir: Path,
    surface: str,
    *,
    identity_before: Mapping[str, Any],
    density_dpi: int = 160,
    font_scale: float = 1.0,
    hierarchy_compressed: bool = True,
) -> dict[str, Any]:
    assert_guest_fence(adb, identity_before)
    remote = f"/data/local/tmp/meomeo-visual-{uuid.uuid4().hex}.xml"
    dump_args: tuple[str, ...] = ("uiautomator", "dump")
    if hierarchy_compressed:
        dump_args += ("--compressed",)
    dump_args += (remote,)
    dump = adb.shell(dump_args, check=False)
    xml_result = adb.exec_out(("cat", remote), check=False)
    adb.shell(("rm", "-f", remote), check=False)
    screenshot = adb.exec_out(("screencap", "-p"), check=False)
    if screenshot.returncode != 0:
        raise AuditError(f"screenshot failed for {surface}: {screenshot.stderr_text.strip()}")
    width, height = png_dimensions(screenshot.stdout)
    png_record = write_bytes(case_dir / f"{surface}.png", screenshot.stdout)
    xml_record = write_bytes(case_dir / f"{surface}.xml", xml_result.stdout)
    bounds = audit_hierarchy(
        xml_result.stdout,
        width,
        height,
        density_dpi=density_dpi,
        font_scale=font_scale,
    )
    home_assertion: dict[str, Any] | None = None
    if surface == "home" and xml_result.stdout:
        home_assertion = assert_home_hierarchy(xml_result.stdout)
    capture_ok = (
        dump.returncode == 0
        and xml_result.returncode == 0
        and bool(xml_result.stdout)
        and bounds["status"] == "pass"
    )
    result = {
        "surface": surface,
        "status": "captured_pending_visual_review" if capture_ok else "incomplete",
        "automatic_visual_pass": False,
        "manual_visual_review_required": True,
        "uiautomator_dump_returncode": dump.returncode,
        "hierarchy_compressed": hierarchy_compressed,
        "screenshot": png_record,
        "hierarchy": xml_record,
        "bounds": bounds,
    }
    if home_assertion is not None:
        result["home_state_assertion"] = home_assertion
    return result


def labeled_clickable_nodes_within(
    xml_bytes: bytes,
    container_bounds: tuple[int, int, int, int],
) -> list[dict[str, Any]]:
    """Find visible clickable cells fully contained by a scroll viewport."""
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse scrolled Home hierarchy: {exc}") from exc
    left, top, right, bottom = container_bounds
    candidates: list[dict[str, Any]] = []
    ordinal = 0

    def visit(element: ET.Element, ancestor_visible: bool) -> None:
        nonlocal ordinal
        path_index = ordinal
        ordinal += 1
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if visible and element.attrib.get("clickable") == "true":
            bounds = parse_bounds(element.attrib.get("bounds"))
            if bounds is not None and (
                bounds[0] >= left
                and bounds[1] >= top
                and bounds[2] <= right
                and bounds[3] <= bottom
            ):
                labels = [
                    child.attrib.get("text", "").strip()
                    for child in element.iter()
                    if child.attrib.get("text", "").strip()
                ]
                labels.extend(
                    child.attrib.get("content-desc", "").strip()
                    for child in element.iter()
                    if child.attrib.get("content-desc", "").strip()
                )
                label = next(
                    (
                        value
                        for value in labels
                        if value not in {"Search apps", "Favorite apps", "Clear search"}
                    ),
                    "",
                )
                if label:
                    candidates.append(
                        {
                            "ordinal": path_index,
                            "label": label[:160],
                            "bounds": bounds,
                            "fully_within_scroll_view": True,
                        }
                    )
        for child in element:
            visit(child, visible)

    visit(root, True)
    return candidates


def interior_scroll_gesture(
    scroll_bounds: tuple[int, int, int, int],
    root_bounds: tuple[int, int, int, int] | None,
    density_dpi: int,
) -> dict[str, Any]:
    """Choose a content swipe away from status/navigation gesture edges."""
    if density_dpi <= 0:
        raise AuditError(f"invalid density for Home scroll gesture: {density_dpi!r}")
    left, top, right, bottom = scroll_bounds
    if root_bounds is not None:
        left = max(left, root_bounds[0])
        top = max(top, root_bounds[1])
        right = min(right, root_bounds[2])
        bottom = min(bottom, root_bounds[3])
    if right <= left or bottom <= top:
        raise AuditError(
            f"Home scroll viewport does not intersect root bounds: "
            f"scroll={scroll_bounds!r}, root={root_bounds!r}"
        )
    inset_px = max(1, math.ceil(32.0 * density_dpi / 160.0))
    safe_left = left + inset_px
    safe_top = top + inset_px
    safe_right = right - inset_px
    safe_bottom = bottom - inset_px
    if safe_right <= safe_left or safe_bottom <= safe_top:
        raise AuditError(
            f"Home scroll viewport is smaller than the 32dp edge guard: "
            f"bounds={(left, top, right, bottom)!r}, inset_px={inset_px}"
        )
    viewport_height = bottom - top
    raw_start_y = round(top + viewport_height * 0.80)
    raw_end_y = round(top + viewport_height * 0.25)
    start_y = min(safe_bottom, max(safe_top, raw_start_y))
    end_y = min(safe_bottom, max(safe_top, raw_end_y))
    if start_y <= end_y:
        raise AuditError(
            f"Home interior scroll gesture has no downward travel: "
            f"start={start_y}, end={end_y}, safe_bounds={(safe_left, safe_top, safe_right, safe_bottom)!r}"
        )
    x = (safe_left + safe_right) // 2
    safe_bounds = (safe_left, safe_top, safe_right, safe_bottom)
    return {
        "start": {"x": x, "y": start_y},
        "end": {"x": x, "y": end_y},
        "raw_start_y": raw_start_y,
        "raw_end_y": raw_end_y,
        "start_fraction": 0.80,
        "end_fraction": 0.25,
        "root_bounds": root_bounds,
        "scroll_bounds": scroll_bounds,
        "safe_bounds": safe_bounds,
        "edge_guard_dp": 32,
        "edge_guard_px": inset_px,
        "density_dpi": density_dpi,
    }


def favorite_dock_button_evidence(
    xml_bytes: bytes,
    screen_bounds: tuple[int, int, int, int],
    density_dpi: int,
) -> dict[str, Any]:
    """Measure real Favorite apps children before trusting clamped bounds."""
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse Favorite apps hierarchy: {exc}") from exc
    if density_dpi <= 0:
        raise AuditError(f"invalid density for Favorite apps evidence: {density_dpi!r}")

    containers: list[tuple[tuple[int, int, int, int], ET.Element]] = []

    def collect_containers(element: ET.Element, ancestor_visible: bool) -> None:
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        if visible and element.attrib.get("content-desc") == "Favorite apps":
            bounds = parse_bounds(element.attrib.get("bounds"))
            if bounds is not None:
                containers.append((bounds, element))
        for child in element:
            collect_containers(child, visible)

    collect_containers(root, True)
    if not containers:
        return {
            "container_visible": False,
            "container_count": 0,
            "button_candidates": [],
            "visible_button_count": 0,
            "buttons_have_min_touch_target": False,
            "children_fully_contained": False,
            "edge_clipped_suspected": False,
            "fully_in_screen": False,
            "manual_visual_review_required": True,
        }

    container_bounds, container = max(
        containers,
        key=lambda item: max(0, item[0][2] - item[0][0]) * max(0, item[0][3] - item[0][1]),
    )
    screen_left, screen_top, screen_right, screen_bottom = screen_bounds
    candidates: list[dict[str, Any]] = []
    ordinal = 0

    def collect_buttons(element: ET.Element, ancestor_visible: bool) -> None:
        nonlocal ordinal
        visible = ancestor_visible and element.attrib.get("visible-to-user", "true") != "false"
        ordinal += 1
        if visible and element.attrib.get("clickable") == "true":
            bounds = parse_bounds(element.attrib.get("bounds"))
            if bounds is not None:
                labels = [
                    value.strip()
                    for child in element.iter()
                    for value in (
                        child.attrib.get("text", ""),
                        child.attrib.get("content-desc", ""),
                    )
                    if value.strip()
                ]
                label = next((value for value in labels if value != "Favorite apps"), "")
                width_px = max(0, bounds[2] - bounds[0])
                height_px = max(0, bounds[3] - bounds[1])
                within_container = (
                    bounds[0] >= container_bounds[0]
                    and bounds[1] >= container_bounds[1]
                    and bounds[2] <= container_bounds[2]
                    and bounds[3] <= container_bounds[3]
                )
                within_screen = (
                    bounds[0] >= screen_left
                    and bounds[1] >= screen_top
                    and bounds[2] <= screen_right
                    and bounds[3] <= screen_bottom
                )
                touching_screen_edge = (
                    bounds[0] <= screen_left
                    or bounds[1] <= screen_top
                    or bounds[2] >= screen_right
                    or bounds[3] >= screen_bottom
                )
                candidates.append(
                    {
                        "ordinal": ordinal,
                        "label": label[:160],
                        "bounds": bounds,
                        "width_dp": round(width_px * 160.0 / density_dpi, 3),
                        "height_dp": round(height_px * 160.0 / density_dpi, 3),
                        "within_container": within_container,
                        "within_screen": within_screen,
                        "touching_screen_edge": touching_screen_edge,
                        "has_label": bool(label),
                    }
                )
        for child in element:
            collect_buttons(child, visible)

    for child in container:
        collect_buttons(child, True)

    # A container with an unlabeled clickable descendant is evidence of an
    # incomplete accessibility surface, so it cannot satisfy this gate.
    has_min_target = bool(candidates) and all(
        candidate["width_dp"] >= 48.0 and candidate["height_dp"] >= 48.0
        for candidate in candidates
    )
    children_fully_contained = bool(candidates) and all(
        candidate["within_container"] and candidate["within_screen"] and candidate["has_label"]
        for candidate in candidates
    )
    edge_clipped_suspected = any(
        candidate["touching_screen_edge"] for candidate in candidates
    )
    fully_in_screen = bool(candidates) and has_min_target and children_fully_contained and not edge_clipped_suspected
    return {
        "container_visible": True,
        "container_count": len(containers),
        "container_bounds": container_bounds,
        "button_candidates": candidates,
        "visible_button_count": len(candidates),
        "buttons_have_min_touch_target": has_min_target,
        "children_fully_contained": children_fully_contained,
        "edge_clipped_suspected": edge_clipped_suspected,
        "fully_in_screen": fully_in_screen,
        "manual_visual_review_required": True,
    }


def hierarchy_root_bounds(xml_bytes: bytes) -> tuple[int, int, int, int] | None:
    """Return the largest top-level node bounds from a UIAutomator hierarchy."""
    try:
        root = ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise AuditError(f"cannot parse Home hierarchy root: {exc}") from exc
    candidates = [
        bounds
        for element in root
        for bounds in (parse_bounds(element.attrib.get("bounds")),)
        if bounds is not None
    ]
    if not candidates:
        return None
    return max(
        candidates,
        key=lambda value: max(0, value[2] - value[0]) * max(0, value[3] - value[1]),
    )


def capture_home_scroll(
    adb: ADB,
    case_dir: Path,
    *,
    identity_before: Mapping[str, Any],
    density_dpi: int,
    font_scale: float,
) -> dict[str, Any]:
    """Exercise compact Home's outer ScrollView and return it to the top."""
    # The compact launcher can omit its non-focusable outer ScrollView from a
    # compressed dump.  Use the full hierarchy for both state verification and
    # the scroll probe so a missing accessibility node is recorded honestly.
    initial_xml, initial_dump = dump_hierarchy(adb, compressed=False)
    home_state = assert_home_hierarchy(initial_xml)
    root_bounds = hierarchy_root_bounds(initial_xml)
    logical_height_dp: float | None = None
    if root_bounds is not None:
        root_height_px = max(0, root_bounds[3] - root_bounds[1])
        logical_height_dp = root_height_px * 160.0 / density_dpi
    scroll_nodes = visible_nodes(initial_xml, class_suffix="ScrollView")
    if not scroll_nodes:
        if logical_height_dp is None:
            return {
                "status": "incomplete",
                "reason": (
                    "full Home hierarchy has no ScrollView and no root bounds; "
                    "cannot classify compact scroll coverage safely"
                ),
                "initial_hierarchy": initial_dump,
                "home_state_assertion": home_state,
                "logical_height_dp": None,
                "manual_visual_review_required": True,
            }
        if logical_height_dp < 360.0:
            return {
                "status": "incomplete",
                "reason": (
                    "compact Home is below 360dp logical height but the full "
                    "hierarchy contains no visible ScrollView"
                ),
                "initial_hierarchy": initial_dump,
                "home_state_assertion": home_state,
                "root_bounds": root_bounds,
                "logical_height_dp": round(logical_height_dp, 3),
                "manual_visual_review_required": True,
            }
        return {
            "status": "not_applicable_no_scroll_view",
            "reason": "Home is laid out without a scrollable outer container at this geometry",
            "initial_hierarchy": initial_dump,
            "home_state_assertion": home_state,
            "root_bounds": root_bounds,
            "logical_height_dp": round(logical_height_dp, 3),
            "manual_visual_review_required": True,
        }
    scroll_bounds = max(
        (bounds for bounds, _ in scroll_nodes),
        key=lambda value: max(0, value[2] - value[0]) * max(0, value[3] - value[1]),
    )
    left, top, right, bottom = scroll_bounds
    if right - left < 20 or bottom - top < 96:
        return {
            "status": "incomplete",
            "reason": f"Home scroll viewport is too small for a bounded swipe: {scroll_bounds!r}",
            "scroll_view_bounds": scroll_bounds,
            "initial_hierarchy": initial_dump,
            "home_state_assertion": home_state,
            "root_bounds": root_bounds,
            "logical_height_dp": round(logical_height_dp, 3) if logical_height_dp is not None else None,
        }
    try:
        gesture = interior_scroll_gesture(scroll_bounds, root_bounds, density_dpi)
    except AuditError as exc:
        return {
            "status": "incomplete",
            "reason": str(exc),
            "scroll_view_bounds": scroll_bounds,
            "initial_hierarchy": initial_dump,
            "home_state_assertion": home_state,
            "root_bounds": root_bounds,
            "logical_height_dp": round(logical_height_dp, 3) if logical_height_dp is not None else None,
        }
    x = gesture["start"]["x"]
    down_y = gesture["start"]["y"]
    up_y = gesture["end"]["y"]
    scroll_down = adb.shell(
        ("input", "swipe", str(x), str(down_y), str(x), str(up_y), "600"),
        check=False,
    )
    time.sleep(0.35)
    scrolled = capture_surface(
        adb,
        case_dir,
        "home-scrolled",
        identity_before=identity_before,
        density_dpi=density_dpi,
        font_scale=font_scale,
        hierarchy_compressed=False,
    )
    scrolled_xml = (case_dir / "home-scrolled.xml").read_bytes()
    dock_nodes = visible_nodes(scrolled_xml, content_desc="Favorite apps")
    full_cells = labeled_clickable_nodes_within(scrolled_xml, scroll_bounds)
    dock_bounds = dock_nodes[0][0] if dock_nodes else None
    screen_bounds = (
        0,
        0,
        scrolled["bounds"]["screen"]["width_px"],
        scrolled["bounds"]["screen"]["height_px"],
    )
    dock_evidence = favorite_dock_button_evidence(
        scrolled_xml,
        screen_bounds,
        density_dpi,
    )
    dock_in_screen = dock_evidence["fully_in_screen"]
    scroll_down_ok = scroll_down.returncode == 0
    restore_top = adb.shell(
        ("input", "swipe", str(x), str(up_y), str(x), str(down_y), "600"),
        check=False,
    )
    time.sleep(0.35)
    top_xml, top_dump = dump_hierarchy(adb, compressed=False)
    top_home_state = None
    try:
        top_home_state = assert_home_hierarchy(top_xml)
    except AuditError:
        # Keep the exact hierarchy evidence in the receipt; the result remains
        # incomplete and the caller can inspect the stale surface.
        top_home_state = home_state_observation(top_xml)
    restored_to_top = restore_top.returncode == 0 and top_home_state["search_pill_visible"] and not (
        top_home_state["drawer_visible"] or top_home_state["search_field_visible"]
    )
    scroll_capture_ok = (
        scroll_down_ok
        and scrolled["status"] == "captured_pending_visual_review"
        and bool(dock_nodes)
        and dock_in_screen
        and bool(full_cells)
        and restored_to_top
    )
    return {
        "status": "captured_pending_visual_review" if scroll_capture_ok else "incomplete",
        "automatic_visual_pass": False,
        "manual_visual_review_required": True,
        "scroll_view_bounds": scroll_bounds,
        "scroll_gesture": gesture,
        "home_state_assertion": home_state,
        "root_bounds": root_bounds,
        "logical_height_dp": round(logical_height_dp, 3) if logical_height_dp is not None else None,
        "scroll_view_class": "android.widget.ScrollView",
        "scroll_down": result_record(scroll_down),
        "scroll_capture": scrolled,
        "favorite_dock": {
            "visible_after_scroll": bool(dock_nodes),
            "bounds": dock_bounds,
            "fully_in_screen": dock_in_screen,
            "button_evidence": dock_evidence,
        },
        "full_cell_candidates": full_cells,
        "full_cell_not_clipped": bool(full_cells),
        "restore_to_top": {
            "gesture": result_record(restore_top),
            "hierarchy": top_dump,
            "home_state_assertion": top_home_state,
            "search_affordance_visible": top_home_state["search_pill_visible"],
            "restored_to_top": restored_to_top,
            "note": "UIAutomator has no scrollY field; top is checked through the restored Home Search affordance after the reverse gesture.",
        },
    }


def capture_quick_settings_scroll(
    adb: ADB,
    case_dir: Path,
    *,
    identity_before: Mapping[str, Any],
    density_dpi: int,
    font_scale: float,
) -> dict[str, Any]:
    """Capture bounded QS overflow evidence without guessing a swipe target.

    The regular Quick Settings capture remains the required surface.  This
    optional probe adds a pair of full hierarchy/screenshot captures only when
    SystemUI exposes the AOSP ``expanded_qs_scroll_view`` (or its
    ``NonInterceptingScrollView`` equivalent) as a visible, scrollable node.
    A successful probe demonstrates scoped hierarchy movement and leaves tile
    reachability for manual review; it never claims that all tiles are
    reachable.
    """
    before = capture_surface(
        adb,
        case_dir,
        "quick-settings-scroll-before",
        identity_before=identity_before,
        density_dpi=density_dpi,
        font_scale=font_scale,
        hierarchy_compressed=False,
    )
    before_xml = (case_dir / "quick-settings-scroll-before.xml").read_bytes()
    screen = before.get("bounds", {}).get("screen", {})
    try:
        screen_bounds = (
            0,
            0,
            int(screen["width_px"]),
            int(screen["height_px"]),
        )
    except (KeyError, TypeError, ValueError) as exc:
        return {
            "status": "blocked_qs_scroll_container",
            "automatic_visual_pass": False,
            "manual_visual_review_required": True,
            "reason": f"Quick Settings screenshot has no safe screen bounds: {exc}",
            "before_capture": before,
            "before_hierarchy": {
                "path": str(case_dir / "quick-settings-scroll-before.xml"),
                "sha256": sha256_file(case_dir / "quick-settings-scroll-before.xml"),
            },
            "tile_reachability_claim": "none",
        }
    target_info = quick_settings_scroll_target(before_xml, screen_bounds)
    base_result: dict[str, Any] = {
        "automatic_visual_pass": False,
        "manual_visual_review_required": True,
        "before_capture": before,
        "before_target": target_info,
        "screen_bounds": screen_bounds,
        "tile_reachability_claim": (
            "bounded content-change evidence only; all-tile reachability is not claimed"
        ),
    }
    if target_info["status"] != "ready":
        base_result.update(
            {
                "status": "blocked_qs_scroll_container",
                "reason": target_info.get("reason", "QS scroll container is not safely exposed"),
                "gesture": None,
            }
        )
        return base_result

    selected = target_info["selected"]
    assert isinstance(selected, Mapping)
    root_bounds = hierarchy_root_bounds(before_xml)
    target_bounds = tuple(selected["bounds"])
    container_is_interior = quick_settings_container_is_interior(target_bounds, root_bounds)
    if not container_is_interior:
        base_result.update(
            {
                "status": "blocked_qs_scroll_bounds",
                "reason": (
                    "exposed Quick Settings scroll container touches the hierarchy "
                    "root edge; header/footer separation is not safely observable"
                ),
                "gesture": None,
                "root_bounds": root_bounds,
            }
        )
        return base_result
    try:
        gesture = interior_scroll_gesture(target_bounds, root_bounds, density_dpi)
    except (AuditError, KeyError, TypeError, ValueError) as exc:
        base_result.update(
            {
                "status": "blocked_qs_scroll_bounds",
                "reason": str(exc),
                "gesture": None,
                "root_bounds": root_bounds,
            }
        )
        return base_result

    # The target is the exposed scroll viewport itself.  Its 32dp interior
    # guard keeps the gesture clear of the shade's header/footer and the guest
    # system edges; a whole-screen or pager swipe is never substituted.
    base_result.update(
        {
            "root_bounds": root_bounds,
            "gesture": gesture,
            "target_scope": {
                "resource_id": selected.get("resource_id"),
                "class": selected.get("class"),
                "bounds": target_bounds,
                "header_footer_excluded_by_container_bounds": container_is_interior,
                "system_edges_excluded_by_edge_guard": True,
            },
        }
    )
    x = gesture["start"]["x"]
    down_y = gesture["start"]["y"]
    up_y = gesture["end"]["y"]
    scroll_down = adb.shell(
        ("input", "swipe", str(x), str(down_y), str(x), str(up_y), "600"),
        check=False,
    )
    time.sleep(0.35)
    after = capture_surface(
        adb,
        case_dir,
        "quick-settings-scroll-after",
        identity_before=identity_before,
        density_dpi=density_dpi,
        font_scale=font_scale,
        hierarchy_compressed=False,
    )
    after_xml = (case_dir / "quick-settings-scroll-after.xml").read_bytes()
    after_target_info = quick_settings_scroll_target(after_xml, screen_bounds)
    before_fingerprint = quick_settings_scroll_content_fingerprint(before_xml, selected)
    after_fingerprint: dict[str, Any]
    if after_target_info["status"] == "ready":
        after_selected = after_target_info["selected"]
        assert isinstance(after_selected, Mapping)
        after_fingerprint = quick_settings_scroll_content_fingerprint(after_xml, after_selected)
    else:
        after_fingerprint = {
            "sha256": None,
            "node_count": 0,
            "target_found": False,
        }
    content_changed = (
        before_fingerprint["target_found"]
        and after_fingerprint["target_found"]
        and before_fingerprint["sha256"] != after_fingerprint["sha256"]
    )

    # Always issue the inverse bounded gesture after the after-capture.  This
    # keeps the shade at its initial surface for the caller's collapse/finally
    # path even when the evidence is incomplete.
    restore_top = adb.shell(
        ("input", "swipe", str(x), str(up_y), str(x), str(down_y), "600"),
        check=False,
    )
    time.sleep(0.35)
    restored_xml, restored_dump = dump_hierarchy(adb, compressed=False)
    restored_target_info = quick_settings_scroll_target(restored_xml, screen_bounds)
    restored_to_container = restored_target_info["status"] == "ready"
    before_capture_ok = before.get("uiautomator_dump_returncode") == 0 and before.get("screenshot") and before.get("hierarchy")
    after_capture_ok = after.get("uiautomator_dump_returncode") == 0 and after.get("screenshot") and after.get("hierarchy")
    evidence_ok = (
        scroll_down.returncode == 0
        and bool(before_capture_ok)
        and bool(after_capture_ok)
        and after_target_info["status"] == "ready"
        and content_changed
        and restore_top.returncode == 0
        and restored_to_container
    )
    base_result.update(
        {
            "status": "captured_pending_visual_review" if evidence_ok else "incomplete",
            "scroll_down": result_record(scroll_down),
            "after_capture": after,
            "after_target": after_target_info,
            "content_fingerprint": {
                "before": before_fingerprint,
                "after": after_fingerprint,
                "changed_within_selected_container": content_changed,
            },
            "scrollable_node_evidence": {
                "before": selected,
                "after": after_target_info.get("selected"),
                "bounded_gesture_returncode": scroll_down.returncode,
                "content_changed": content_changed,
            },
            "restore_to_initial_container": {
                "gesture": result_record(restore_top),
                "hierarchy": restored_dump,
                "target": restored_target_info,
                "container_reexposed": restored_to_container,
                "position_note": (
                    "UIAutomator exposes the scroll container but not scrollY; the inverse "
                    "gesture and re-exposed target are recorded, while exact tile position "
                    "remains a manual review item."
                ),
            },
        }
    )
    if not evidence_ok:
        base_result["reason"] = (
            "bounded Quick Settings swipe did not produce complete scoped evidence; "
            "tile reachability remains unproven"
        )
    return base_result


def resolve_root_activity(adb: ADB) -> str:
    result = adb.shell(("cmd", "package", "resolve-activity", "--brief", "dev.meomeoplayer.root"), check=False)
    lines = [line.strip() for line in result.stdout_text.splitlines() if line.strip()]
    for line in reversed(lines):
        if line.startswith("dev.meomeoplayer.root/"):
            return line
    raise AuditError(f"could not resolve Root activity: {result.stdout_text.strip()}")


def configure_case(adb: ADB, case: Mapping[str, Any]) -> list[dict[str, Any]]:
    display = case["display"]
    actions: list[dict[str, Any]] = []
    for command in (
        ("wm", "size", f"{display['width_px']}x{display['height_px']}"),
        ("wm", "density", str(display["density_dpi"])),
        ("settings", "put", "system", "font_scale", str(case["font_scale"])),
        ("cmd", "uimode", "night", "yes" if case["theme"] == "dark" else "no"),
    ):
        result = adb.shell(command, check=False)
        actions.append({"command": list(command), **result_record(result)})
        if result.returncode != 0:
            raise AuditError(f"case state mutation failed: {' '.join(command)}")
    return actions


def state_density_dpi(state: Mapping[str, Any]) -> int:
    raw = state_stdout(state, "wm_density")
    override = parse_override(raw, "density")
    if override is not None:
        return int(override)
    physical = re.search(r"Physical density:\s*(\d+)", raw, re.IGNORECASE)
    return int(physical.group(1)) if physical else 160


def state_font_scale(state: Mapping[str, Any]) -> float:
    raw = state_stdout(state, "font_scale")
    match = re.search(r"\d+(?:\.\d+)?", raw)
    if match is None:
        return 1.0
    value = float(match.group(0))
    return value if math.isfinite(value) and value > 0 else 1.0


def run_surface(adb: ADB, surface: str, root_activity: str | None) -> list[dict[str, Any]]:
    if surface == "home":
        actions = start_and_verify_home(adb)
    elif surface == "drawer_empty":
        actions = open_drawer_and_query(
            adb,
            "NoSuchMeoMeoApp999",
            expect_empty=True,
        )
    elif surface == "drawer_filled":
        actions = open_drawer_and_query(adb, "Settings", expect_empty=False)
    elif surface == "root":
        if root_activity is None:
            root_activity = resolve_root_activity(adb)
        result = adb.shell(("am", "start", "-W", "-n", root_activity), check=False)
        actions = [{"step": "launch_root", "activity": root_activity, **result_record(result)}]
    elif surface == "quick_settings":
        result = adb.shell(("cmd", "statusbar", "expand-settings"), check=False)
        actions = [{"step": "expand_quick_settings", **result_record(result)}]
    else:
        raise AuditError(f"unknown visual surface: {surface}")
    time.sleep(0.2)
    return actions


def finish_surface(adb: ADB, surface: str) -> None:
    if surface == "quick_settings":
        adb.shell(("cmd", "statusbar", "collapse"), check=False)
    elif surface in {"drawer_empty", "drawer_filled"}:
        # Return to Home before the next surface.  This leaves the launcher in
        # a deterministic state without force-stopping either system app.
        adb.shell(("input", "keyevent", "KEYCODE_HOME"), check=False)
        time.sleep(0.1)


def run_case(
    adb: ADB,
    case: Mapping[str, Any],
    output_root: Path,
    identity_before: Mapping[str, Any],
    baseline_state: Mapping[str, Any],
    *,
    settle_seconds: float,
) -> dict[str, Any]:
    case_id = str(case["id"])
    case_dir = output_root / "cases" / case_id
    case_dir.mkdir(parents=True, exist_ok=True)
    result: dict[str, Any] = {
        "id": case_id,
        "status": "incomplete",
        "case": case,
        "started_at": utc_now(),
        "case_directory": str(case_dir),
        "mutations": [],
        "mutation_started": False,
        "surfaces": [],
    }
    try:
        assert_guest_fence(adb, identity_before)
        # This is the mutation boundary.  A fence failure above is a
        # read-only preflight failure and must not trigger restore_state,
        # because restore_state itself writes wm/settings values.
        result["mutation_started"] = True
        result["mutations"] = configure_case(adb, case)
        time.sleep(max(0.0, settle_seconds))
        state_after_mutation = capture_state(adb)
        result["state_after_mutation"] = state_after_mutation
        density_dpi = state_density_dpi(state_after_mutation)
        font_scale = state_font_scale(state_after_mutation)
        result["measurement_context"] = {
            "density_dpi": density_dpi,
            "font_scale": font_scale,
            "touch_target_min_dp": 48,
            "font_metrics_available": False,
        }
        root_activity = None
        if "root" in case["surfaces"]:
            root_activity = resolve_root_activity(adb)
            result["root_activity"] = root_activity
        for surface in case["surfaces"]:
            setup_actions = run_surface(adb, surface, root_activity)
            try:
                surface_result = capture_surface(
                    adb,
                    case_dir,
                    surface,
                    identity_before=identity_before,
                    density_dpi=density_dpi,
                    font_scale=font_scale,
                )
                if surface == "home":
                    surface_result["home_scroll"] = capture_home_scroll(
                        adb,
                        case_dir,
                        identity_before=identity_before,
                        density_dpi=density_dpi,
                        font_scale=font_scale,
                    )
                    if surface_result["home_scroll"]["status"] == "incomplete":
                        surface_result["status"] = "incomplete"
                elif surface == "quick_settings":
                    # This is an optional overflow probe.  A blocked probe is
                    # an honest accessibility finding and does not invalidate
                    # the required shade screenshot; no guessed swipe is ever
                    # issued when SystemUI omits the known viewport.
                    surface_result["quick_settings_scroll"] = capture_quick_settings_scroll(
                        adb,
                        case_dir,
                        identity_before=identity_before,
                        density_dpi=density_dpi,
                        font_scale=font_scale,
                    )
                surface_result["setup_actions"] = setup_actions
                result["surfaces"].append(surface_result)
            finally:
                finish_surface(adb, surface)
        surface_ok = bool(result["surfaces"]) and all(
            item["status"] == "captured_pending_visual_review"
            for item in result["surfaces"]
        )
        result["status"] = "captured_pending_visual_review" if surface_ok else "incomplete"
    except (AuditError, OSError) as exc:
        result["status"] = "incomplete"
        result["error"] = str(exc)
    finally:
        if result["mutation_started"]:
            try:
                result["restore"] = restore_state(adb, baseline_state)
            except (AuditError, OSError) as exc:
                result["restore"] = {
                    "status": "incomplete",
                    "exact_match": False,
                    "error": str(exc),
                }
            if result.get("restore", {}).get("status") != "pass":
                result["status"] = "incomplete"
                result["abort_after_restore_failure"] = True
        else:
            result["restore"] = {
                "status": "not_run_pre_mutation_failure",
                "exact_match": None,
                "reason": "guest fence failed before any guest state mutation",
            }
    result["ended_at"] = utc_now()
    return result


def blocked_case_result(case: Mapping[str, Any], *, include_guest_only: bool) -> dict[str, Any]:
    status = str(case["status"])
    if status == "blocked_orientation_transport" and include_guest_only:
        return {
            "id": case["id"],
            "status": "guest_only_pending",
            "case": case,
            "reason": "guest-only portrait capture is opt-in; host presentation remains blocked",
            "surfaces": [],
        }
    return {
        "id": case["id"],
        "status": status,
        "case": case,
        "reason": case.get("reason", "blocked by matrix contract"),
        "surfaces": [],
    }


def initial_report(plan: Mapping[str, Any], *, mode: str) -> dict[str, Any]:
    return {
        "schema": AUDIT_SCHEMA,
        "status": "incomplete",
        "mode": mode,
        "started_at": utc_now(),
        "plan_schema": plan.get("schema"),
        "plan_sha256": sha256_bytes((json.dumps(plan, sort_keys=True) + "\n").encode("utf-8")),
        "cases": [],
        "gates": {
            "required_cases": "incomplete",
            "visual_review": "required",
            "blocked_cases": "not_a_pass",
            "host_presentation": "not_claimed",
            "physical_240_fps": "not_claimed",
        },
    }


def write_report(path: Path, report: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def offline_report(plan: Mapping[str, Any]) -> dict[str, Any]:
    report = initial_report(plan, mode="offline-plan")
    report["reason"] = "live execution was not requested; no guest or ADB was touched"
    for case in plan["cases"]:
        if case["status"] == "required":
            report["cases"].append(
                {
                    "id": case["id"],
                    "status": "incomplete",
                    "case": case,
                    "reason": "live execution was not requested",
                    "surfaces": [],
                }
            )
        else:
            report["cases"].append(blocked_case_result(case, include_guest_only=False))
    report["ended_at"] = utc_now()
    report["counts"] = {
        "required_pass": 0,
        "required_incomplete": sum(1 for case in report["cases"] if case["status"] == "incomplete"),
        "blocked": sum(1 for case in report["cases"] if str(case["status"]).startswith("blocked_")),
    }
    return report


def live_report(
    plan: Mapping[str, Any],
    binding: SessionBinding,
    output_root: Path,
    *,
    include_guest_only: bool,
    settle_seconds: float,
    selected_case_ids: set[str] | None,
) -> dict[str, Any]:
    report = initial_report(plan, mode="live-session-fenced")
    report["host_config"] = host_config(binding, plan)
    report["session"] = binding.public_identity
    adb = ADB(binding)
    baseline_state: dict[str, Any] | None = None
    baseline_identity: dict[str, Any] | None = None
    mutations_started = False
    try:
        assert_session_fence(binding)
        baseline_identity = capture_guest_identity(adb)
        baseline_state = capture_state(adb)
        package_records = {
            package: package_snapshot(adb, package) for package in REQUIRED_PACKAGES
        }
        report["preflight"] = {
            "session_fence": "pass",
            "guest_identity": baseline_identity,
            "state_before": baseline_state,
            "packages": package_records,
        }
        # This is the last read-only gate before the first case.  In
        # particular, a runtime_app_binding mismatch must not trigger the
        # outer finally restore, because restore_state itself writes wm/settings
        # values.  The exact evidence is retained only when all checks pass.
        report["preflight"]["runtime_binding"] = preflight_runtime_binding(
            plan,
            binding,
            package_records,
        )
        root_activity = resolve_root_activity(adb)
        report["preflight"]["root_activity"] = root_activity
        for case in plan["cases"]:
            if selected_case_ids is not None and case["id"] not in selected_case_ids:
                report["cases"].append(
                    {
                        "id": case["id"],
                        "status": "not_selected",
                        "case": case,
                        "surfaces": [],
                    }
                )
                continue
            status = case["status"]
            if status != "required":
                if status == "blocked_orientation_transport" and include_guest_only:
                    # Guest-only portrait execution is still opt-in, and its
                    # result is always partial rather than a host pass.
                    guest_case = dict(case)
                    guest_case["surfaces"] = list(case["guest_only_surfaces"])
                    result = run_case(
                        adb,
                        guest_case,
                        output_root,
                        baseline_identity,
                        baseline_state,
                        settle_seconds=settle_seconds,
                    )
                    mutations_started = mutations_started or bool(result.get("mutation_started"))
                    if not result.get("abort_after_restore_failure"):
                        result["status"] = (
                            "partial_guest_only"
                            if result["status"] == "captured_pending_visual_review"
                            else "incomplete"
                        )
                    result["host_presentation"] = "blocked_orientation_transport"
                    report["cases"].append(result)
                    if result.get("abort_after_restore_failure"):
                        report["gates"]["required_cases"] = "incomplete"
                        break
                else:
                    report["cases"].append(blocked_case_result(case, include_guest_only=False))
                write_report(output_root / "audit-report.json", report)
                continue
            # run_case reports the mutation boundary after the guest fence has
            # passed.  A fence failure remains read-only and must not make the
            # outer finally write a restore state.
            case_result = run_case(
                adb,
                case,
                output_root,
                baseline_identity,
                baseline_state,
                settle_seconds=settle_seconds,
            )
            mutations_started = mutations_started or bool(case_result.get("mutation_started"))
            report["cases"].append(case_result)
            write_report(output_root / "audit-report.json", report)
            if report["cases"][-1].get("abort_after_restore_failure"):
                report["gates"]["required_cases"] = "incomplete"
                for remaining in plan["cases"]:
                    if remaining["id"] not in {item.get("id") for item in report["cases"]}:
                        report["cases"].append(
                            {
                                "id": remaining["id"],
                                "status": "incomplete" if remaining["status"] == "required" else remaining["status"],
                                "case": remaining,
                                "reason": "aborted after restore guard failure",
                                "surfaces": [],
                            }
                        )
                break
        seen_case_ids = {item.get("id") for item in report["cases"]}
        for remaining in plan["cases"]:
            if remaining["id"] not in seen_case_ids:
                report["cases"].append(
                    {
                        "id": remaining["id"],
                        "status": "incomplete" if remaining["status"] == "required" else remaining["status"],
                        "case": remaining,
                        "reason": "aborted before this case because a restore guard failed",
                        "surfaces": [],
                    }
                )
        required = [item for item in report["cases"] if item.get("case", {}).get("status") == "required"]
        if required and all(
            item["status"] == "captured_pending_visual_review" for item in required
        ):
            report["gates"]["required_cases"] = "pending_visual_review"
        else:
            report["gates"]["required_cases"] = "incomplete"
    except (AuditError, OSError) as exc:
        report["preflight_error"] = str(exc)
        report["gates"]["required_cases"] = "incomplete"
        for case in plan["cases"]:
            if case["id"] not in {item.get("id") for item in report["cases"]}:
                report["cases"].append(
                    {
                        "id": case["id"],
                        "status": "incomplete" if case["status"] == "required" else case["status"],
                        "case": case,
                        "reason": "preflight failed before this case" if case["status"] == "required" else case.get("reason"),
                        "surfaces": [],
                    }
                )
    finally:
        if baseline_state is not None and mutations_started:
            try:
                report["restore"] = restore_state(adb, baseline_state)
            except (AuditError, OSError) as exc:
                report["restore"] = {"status": "incomplete", "exact_match": False, "error": str(exc)}
            if report.get("restore", {}).get("status") != "pass":
                report["gates"]["required_cases"] = "incomplete"
        elif baseline_state is not None:
            report["restore"] = {
                "status": "not_run_pre_mutation_failure",
                "exact_match": None,
                "reason": "preflight failed before any guest state mutation",
            }
        report["ended_at"] = utc_now()
        report["counts"] = {
            "pass": sum(1 for item in report["cases"] if item.get("status") == "pass"),
            "captured_pending_visual_review": sum(
                1
                for item in report["cases"]
                if item.get("status") == "captured_pending_visual_review"
            ),
            "partial_guest_only": sum(1 for item in report["cases"] if item.get("status") == "partial_guest_only"),
            "incomplete": sum(1 for item in report["cases"] if item.get("status") == "incomplete"),
            "blocked": sum(1 for item in report["cases"] if str(item.get("status", "")).startswith("blocked_")),
        }
        report["status"] = (
            "pass"
            if report["gates"]["required_cases"] == "pass"
            and report.get("restore", {}).get("status") == "pass"
            and report["gates"].get("visual_review") == "pass"
            else "incomplete"
        )
        write_report(output_root / "audit-report.json", report)
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--plan", type=Path, help="validated matrix JSON; default builds it offline")
    parser.add_argument(
        "--runtime-binding",
        type=Path,
        help="original runtime_app_binding receipt; required to reopen a live runtime release",
    )
    parser.add_argument("--session", type=Path, help="explicit runtime session.json for --live")
    parser.add_argument("--output", type=Path, help="report directory in live mode or report JSON path offline")
    parser.add_argument("--live", action="store_true", help="enable guest/ADB execution")
    parser.add_argument("--allow-mutations", action="store_true", help="explicit review gate for display/theme mutations")
    parser.add_argument("--include-guest-only-portrait", action="store_true", help="capture portrait through ADB but retain partial status")
    parser.add_argument("--case-id", action="append", help="run only this case; may be repeated")
    parser.add_argument("--settle-seconds", type=float, default=DEFAULT_SETTLE_SECONDS)
    args = parser.parse_args(argv)
    if args.settle_seconds < 0 or not math.isfinite(args.settle_seconds):
        parser.error("--settle-seconds must be a finite non-negative number")
    root = args.root.expanduser().resolve(strict=True)
    try:
        plan = load_plan(root, args.plan, args.runtime_binding)
    except AuditError as exc:
        print(f"audit-guest-visual-matrix: error: {exc}", file=sys.stderr)
        return 2
    if not args.live:
        report = offline_report(plan)
        encoded = json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if args.output:
            destination = args.output.expanduser()
            if destination.suffix == ".json":
                destination.parent.mkdir(parents=True, exist_ok=True)
            else:
                destination.mkdir(parents=True, exist_ok=True)
                destination = destination / "audit-report.json"
            destination.write_text(encoded, encoding="utf-8")
        else:
            sys.stdout.write(encoded)
        return 0
    if not args.allow_mutations:
        print("audit-guest-visual-matrix: --live requires --allow-mutations after plan review", file=sys.stderr)
        return 2
    if plan.get("release", {}).get("binding_kind") == "runtime_app_binding" and args.runtime_binding is None:
        print(
            "audit-guest-visual-matrix: --live requires --runtime-binding for a runtime_app_binding plan",
            file=sys.stderr,
        )
        return 2
    if args.session is None:
        print("audit-guest-visual-matrix: --live requires --session session.json", file=sys.stderr)
        return 2
    if args.output is None or args.output.suffix == ".json":
        print("audit-guest-visual-matrix: --live requires --output directory", file=sys.stderr)
        return 2
    try:
        binding = bind_session(args.session, require_adb=True)
        output_root = args.output.expanduser()
        output_root.mkdir(parents=True, exist_ok=True)
        report = live_report(
            plan,
            binding,
            output_root,
            include_guest_only=args.include_guest_only_portrait,
            settle_seconds=args.settle_seconds,
            selected_case_ids=set(args.case_id) if args.case_id else None,
        )
    except AuditError as exc:
        print(f"audit-guest-visual-matrix: error: {exc}", file=sys.stderr)
        return 2
    print(json.dumps({"status": report.get("status"), "report": str(output_root / "audit-report.json")}, indent=2))
    return 0 if report.get("status") == "pass" else 1


if __name__ == "__main__":
    raise SystemExit(main())
