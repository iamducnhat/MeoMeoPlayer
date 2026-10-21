#!/usr/bin/env python3
"""Acceptance probe for the managed root broker and the same guest's Store.

The default mode is a side-effect-free plan.  Live ADB access requires all of
``--live``, ``--adb``, ``--serial``, and ``--adb-server-port``.  The explicit
server port keeps the run on an operator-owned isolated ADB server; the script
never starts, stops, or resets an implicit default-port server.  Even in live mode the script never
boots, reboots, or enables ADB root implicitly.  ``--allow-adb-root`` is an
explicit opt-in for a guest that starts with non-root adbd; without it the
script stops before changing the guest.

The probe app is intentionally fixed to one package/activity owned by this
repository.  The live sequence launches only that app and runs:

    denied before grant -> UID 0 after explicit grant -> denied after revoke

Package paths and resolved activities for Play Store, GMS Core, and GSF are
recorded as inventory in the same boot.  An explicit ``--observe-store-launch``
opt-in may start the resolved Store activity; inventory alone never launches
or stops Store.  The script never signs in and never turns package presence
into a Play service or Play Integrity claim.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid
from typing import Any, Mapping, Sequence


SCHEMA = "meomeoplayer.managed-root-store.acceptance.v1"
ROOT_PROBE_PACKAGE = "dev.meomeoplayer.rootprobe"
ROOT_PROBE_COMPONENT = ROOT_PROBE_PACKAGE + "/.MainActivity"
ROOT_PROBE_MARKER = "ROOT_PROBE_RESULT "
GOOGLE_PACKAGES = (
    "com.android.vending",
    "com.google.android.gms",
    "com.google.android.gsf",
)
APPLICATION_UID_MIN = 10_000
APPLICATION_UID_MAX = 2_147_483_647
MAX_COMMAND_OUTPUT_BYTES = 2 * 1024 * 1024
MAX_STATUS_OUTPUT_BYTES = 64 * 1024
MAX_LOGCAT_OUTPUT_BYTES = 64 * 1024
MAX_DIAGNOSTIC_TEXT_BYTES = 16 * 1024
PACKAGE_NAME_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z][A-Za-z0-9_]*)+$")
BOOT_ID_RE = re.compile(r"^[0-9a-fA-F-]{16,}$")
UID_RE = re.compile(r"(?:^|\s)uid=(\d+)(?:\(|\s|$)")
ACTIVITY_RE = re.compile(r"([A-Za-z][A-Za-z0-9_.$]*/[A-Za-z][A-Za-z0-9_.$]+)$")


class AcceptanceError(RuntimeError):
    """A bounded acceptance operation could not establish its contract."""


@dataclass(frozen=True)
class CommandResult:
    argv: tuple[str, ...]
    exit_code: int
    stdout: str
    stderr: str


@dataclass(frozen=True)
class BrokerStatus:
    daemon: str
    enabled: bool
    root_only: bool
    root_visible: bool
    granted_uids: tuple[int, ...]

    def as_dict(self) -> dict[str, Any]:
        return {
            "daemon": self.daemon,
            "enabled": self.enabled,
            "root_only": self.root_only,
            "root_visible": self.root_visible,
            "granted_uids": list(self.granted_uids),
        }


def _bounded(value: str, limit: int, label: str) -> str:
    size = len(value.encode("utf-8", errors="replace"))
    if size > limit:
        raise AcceptanceError(f"{label} exceeded the {limit}-byte bound")
    return value


def _clip(value: str, limit: int = MAX_DIAGNOSTIC_TEXT_BYTES) -> str:
    """Keep diagnostic text bounded without turning a timeout into a second failure."""

    encoded = value.encode("utf-8", errors="replace")
    if len(encoded) <= limit:
        return value
    suffix = b"\n[diagnostic output truncated]"
    return (encoded[: max(0, limit - len(suffix))] + suffix).decode(
        "utf-8", errors="replace"
    )


def _require_uid(uid: Any, *, label: str) -> int:
    if isinstance(uid, bool) or not isinstance(uid, int):
        raise AcceptanceError(f"{label} is not an integer UID")
    if not APPLICATION_UID_MIN <= uid <= APPLICATION_UID_MAX:
        raise AcceptanceError(f"{label} is outside the Android application UID range")
    return uid


def parse_broker_status(payload: str | Mapping[str, Any]) -> BrokerStatus:
    """Parse and strictly validate the custom MeoMeo broker response."""

    if isinstance(payload, str):
        try:
            value = json.loads(payload.strip())
        except json.JSONDecodeError as error:
            raise AcceptanceError(f"invalid meomeorootd JSON: {error}") from error
    else:
        value = dict(payload)
    if not isinstance(value, dict):
        raise AcceptanceError("meomeorootd status is not an object")
    if value.get("daemon") != "meomeorootd":
        raise AcceptanceError(f"unexpected root daemon: {value.get('daemon')!r}")
    if type(value.get("enabled")) is not bool:
        raise AcceptanceError("meomeorootd status is missing boolean enabled")
    if value.get("root_only") is not True:
        raise AcceptanceError("meomeorootd did not confirm its root-only contract")
    if value.get("root_visible") is not True:
        raise AcceptanceError("meomeorootd did not confirm visible root")
    grants = value.get("granted_uids")
    if not isinstance(grants, list):
        raise AcceptanceError("meomeorootd granted_uids is not an array")
    parsed: list[int] = []
    seen: set[int] = set()
    for index, uid in enumerate(grants):
        parsed_uid = _require_uid(uid, label=f"granted_uids[{index}]")
        if parsed_uid in seen:
            raise AcceptanceError(f"duplicate UID in meomeorootd status: {parsed_uid}")
        seen.add(parsed_uid)
        parsed.append(parsed_uid)
    return BrokerStatus(
        daemon="meomeorootd",
        enabled=value["enabled"],
        root_only=True,
        root_visible=True,
        granted_uids=tuple(sorted(parsed)),
    )


def parse_adb_uid(identity: str) -> int:
    match = UID_RE.search(identity)
    if match is None:
        raise AcceptanceError(f"ADB identity has no parseable UID: {identity!r}")
    return int(match.group(1))


def parse_boot_id(value: str) -> str:
    boot_id = value.strip().splitlines()[0] if value.strip() else ""
    if not BOOT_ID_RE.fullmatch(boot_id):
        raise AcceptanceError(f"guest returned an invalid boot_id: {boot_id!r}")
    return boot_id


def parse_package_inventory(payload: str) -> dict[str, dict[str, Any]]:
    """Parse ``pm list packages -U`` and mark conflicting UIDs unresolved."""

    records: dict[str, dict[str, Any]] = {}
    for raw_line in payload.splitlines():
        line = raw_line.strip()
        if not line.startswith("package:"):
            continue
        fields = line.split()
        package = fields[0][len("package:") :]
        if not PACKAGE_NAME_RE.fullmatch(package):
            continue
        record = records.setdefault(
            package,
            {"package": package, "uids": set(), "raw": []},
        )
        record["raw"].append(line)
        for token in fields[1:]:
            if token.startswith("uid:") and token[len("uid:") :].isdigit():
                record["uids"].add(int(token[len("uid:") :]))

    result: dict[str, dict[str, Any]] = {}
    for package, record in records.items():
        uids = sorted(record["uids"])
        uid = uids[0] if len(uids) == 1 else None
        result[package] = {
            "package": package,
            "uid": uid,
            "uids": uids,
            "ambiguous_uid": len(uids) > 1,
            "raw": list(record["raw"]),
        }
    return result


def parse_package_paths(payload: str) -> list[str]:
    paths: list[str] = []
    for line in payload.splitlines():
        value = line.strip()
        if value.startswith("package:") and len(value) > len("package:"):
            path = value[len("package:") :]
            if path not in paths:
                paths.append(path)
    return paths


def parse_resolved_activity(payload: str) -> str | None:
    for line in reversed(payload.splitlines()):
        match = ACTIVITY_RE.search(line.strip())
        if match:
            return match.group(1)
    return None


def parse_pid_list(payload: str) -> set[int]:
    """Parse the bounded ``pidof`` response without accepting malformed PIDs."""

    pids: set[int] = set()
    for token in payload.split():
        if not token.isdigit():
            continue
        try:
            pid = int(token)
        except ValueError:
            continue
        if 0 < pid <= APPLICATION_UID_MAX:
            pids.add(pid)
    return pids


def parse_probe_results(payload: str, nonce: str) -> list[dict[str, Any]]:
    """Extract only this run's structured RootProbe log records."""

    results: list[dict[str, Any]] = []
    for line in payload.splitlines():
        marker_index = line.find(ROOT_PROBE_MARKER)
        if marker_index < 0:
            continue
        encoded = line[marker_index + len(ROOT_PROBE_MARKER) :].strip()
        try:
            value = json.loads(encoded)
        except json.JSONDecodeError:
            continue
        if not isinstance(value, dict):
            continue
        if value.get("nonce") != nonce or value.get("package") != ROOT_PROBE_PACKAGE:
            continue
        results.append(value)
    return results


def validate_probe_result(result: Mapping[str, Any], expected_uid: int, *, expect_root: bool) -> None:
    pid = result.get("pid")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        raise AcceptanceError("RootProbe did not report a positive application PID")
    caller_uid = result.get("caller_uid")
    if caller_uid != expected_uid:
        raise AcceptanceError(
            f"RootProbe caller UID mismatch: expected {expected_uid}, got {caller_uid!r}"
        )
    caller_context = result.get("caller_context")
    if not isinstance(caller_context, str) or not caller_context.startswith("u:"):
        raise AcceptanceError("RootProbe did not report its caller SELinux context")
    if result.get("caller_context_exit") != 0:
        raise AcceptanceError("RootProbe could not read its caller SELinux context")
    su_exit = result.get("su_exit")
    su_uid = result.get("su_uid")
    if not isinstance(su_exit, int):
        raise AcceptanceError("RootProbe did not report an integer su exit code")
    if expect_root:
        if result.get("status") != "root" or su_exit != 0 or su_uid != 0:
            raise AcceptanceError(f"RootProbe did not obtain UID 0: {dict(result)!r}")
    else:
        if result.get("status") != "denied" or su_exit == 0 or su_uid == 0:
            raise AcceptanceError(f"RootProbe unexpectedly obtained root: {dict(result)!r}")


def dry_run_report() -> dict[str, Any]:
    return {
        "schema": SCHEMA,
        "mode": "dry-run",
        "status": "not_run",
        "claims": {
            "app_uid_denied_before_grant": False,
            "app_uid_root_after_grant": False,
            "app_uid_denied_after_revoke": False,
            "custom_broker_validated": False,
            "store_core_packages_inventory": False,
            "store_launch_observed": False,
            "play_sign_in": False,
            "play_downloads": False,
            "play_integrity": False,
            "play_service_acceptance": False,
        },
        "probe": {
            "package": ROOT_PROBE_PACKAGE,
            "component": ROOT_PROBE_COMPONENT,
            "uid": None,
            "stages": {},
        },
        "store_inventory": {
            "packages": {},
            "activities": {},
            "launch": {"status": "not_requested", "launched": False},
            "launch_requested": False,
            "status": "not_run",
        },
        "play_sign_in": {
            "status": "not_run",
            "reason": "This acceptance flow never enters a Google account.",
        },
        "play_downloads": {
            "status": "not_run",
            "reason": "This acceptance flow never downloads an app or content.",
        },
        "play_integrity": {
            "status": "not_run",
            "reason": "No Play Integrity token or service verdict is requested by this flow.",
        },
        "play_service_acceptance": {
            "status": "not_run",
            "reason": "Package presence is not a service-side acceptance result.",
        },
        "plan": [
            "Validate meomeorootd status and one stable guest boot_id.",
            "Resolve only dev.meomeoplayer.rootprobe and its real application UID.",
            "Observe denial before grant, UID 0 after grant, and denial after revoke.",
            "Record package paths and resolved activities for Store, GMS Core, and GSF.",
            "Leave Play sign-in, downloads, service-side acceptance, and Play Integrity explicitly untested.",
        ],
    }


class ADBRunner:
    """Small bounded runner with no implicit adb root/reboot behavior."""

    def __init__(self, adb: str, serial: str, server_port: int, timeout: float) -> None:
        if not adb or not serial or any(c in serial for c in "\0\r\n"):
            raise AcceptanceError("--adb and --serial must be explicit and non-empty")
        if not 1 <= server_port <= 65_535:
            raise AcceptanceError("--adb-server-port must be between 1 and 65535")
        self.adb = adb
        self.serial = serial
        self.server_port = server_port
        self.timeout = max(1.0, min(float(timeout), 60.0))

    def run(
        self,
        args: Sequence[str],
        *,
        check: bool = True,
        timeout: float | None = None,
        output_limit: int = MAX_COMMAND_OUTPUT_BYTES,
    ) -> CommandResult:
        if not args or any("\0" in arg for arg in args):
            raise AcceptanceError("empty or NUL-containing adb command")
        argv = (self.adb, "-P", str(self.server_port), "-s", self.serial, *args)
        command_timeout = self.timeout if timeout is None else max(1.0, min(timeout, 60.0))
        try:
            completed = subprocess.run(
                list(argv),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=command_timeout,
                check=False,
            )
        except FileNotFoundError as error:
            raise AcceptanceError(f"adb executable was not found: {self.adb}") from error
        except subprocess.TimeoutExpired as error:
            raise AcceptanceError(
                f"bounded adb command timed out after {command_timeout:.1f}s: {args!r}"
            ) from error
        stdout = _bounded(completed.stdout or "", output_limit, "adb stdout")
        stderr = _bounded(completed.stderr or "", output_limit, "adb stderr")
        result = CommandResult(tuple(argv), completed.returncode, stdout, stderr)
        if check and result.exit_code != 0:
            detail = (stderr.strip() or stdout.strip() or "no adb output")[:1_000]
            raise AcceptanceError(f"adb command failed ({result.exit_code}): {args!r}: {detail}")
        return result

    def shell(
        self,
        args: Sequence[str],
        *,
        check: bool = True,
        timeout: float | None = None,
        output_limit: int = MAX_COMMAND_OUTPUT_BYTES,
    ) -> CommandResult:
        return self.run(
            ("shell", *args),
            check=check,
            timeout=timeout,
            output_limit=output_limit,
        )


class LiveAcceptance:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.adb = ADBRunner(args.adb, args.serial, args.adb_server_port, args.command_timeout)
        self.boot_id: str | None = None
        self.initial_adb_uid: int | None = None
        self.initial_broker: BrokerStatus | None = None
        self.probe_uid: int | None = None
        self.probe_was_installed = False
        self.probe_installed_by_script = False
        self.adb_root_changed = False
        self.last_report: dict[str, Any] = {}

    def read_boot_id(self) -> str:
        result = self.adb.shell(("cat", "/proc/sys/kernel/random/boot_id"), output_limit=4 * 1024)
        return parse_boot_id(result.stdout)

    def require_same_boot(self, label: str) -> str:
        current = self.read_boot_id()
        if self.boot_id is None:
            self.boot_id = current
        elif current != self.boot_id:
            raise AcceptanceError(
                f"guest boot_id changed during {label}: {self.boot_id} -> {current}"
            )
        return current

    def read_adb_uid(self) -> int:
        result = self.adb.shell(("id",), output_limit=64 * 1024)
        self.require_same_boot("ADB identity read")
        return parse_adb_uid(result.stdout)

    def read_broker(self) -> BrokerStatus:
        result = self.adb.shell(("/system/bin/meomeo-rootctl", "status"), output_limit=MAX_STATUS_OUTPUT_BYTES)
        self.require_same_boot("broker status read")
        return parse_broker_status(result.stdout)

    def rootctl(self, action: str, uid: int | None = None) -> BrokerStatus:
        if action not in {"enable", "disable", "status", "grant", "revoke"}:
            raise AcceptanceError(f"unsupported rootctl action: {action}")
        command: list[str] = ["/system/bin/meomeo-rootctl", action]
        if action in {"grant", "revoke"}:
            if uid is None:
                raise AcceptanceError(f"{action} requires the fixed probe UID")
            command.append(str(uid))
        self.require_same_boot(f"before rootctl {action}")
        result = self.adb.shell(command, output_limit=MAX_STATUS_OUTPUT_BYTES)
        self.require_same_boot(f"rootctl {action}")
        return parse_broker_status(result.stdout)

    def wait_for_adb_uid(self, expected_root: bool) -> int:
        deadline = time.monotonic() + 10.0
        last_error = ""
        while time.monotonic() < deadline:
            try:
                uid = self.read_adb_uid()
                if (uid == 0) == expected_root:
                    return uid
            except AcceptanceError as error:
                last_error = str(error)
            time.sleep(0.2)
        expectation = "UID 0" if expected_root else "a non-root UID"
        raise AcceptanceError(f"ADB did not reach {expectation}; {last_error or 'timeout'}")

    def ensure_adb_root(self) -> None:
        current_uid = self.read_adb_uid()
        if current_uid == 0:
            return
        if not self.args.allow_adb_root:
            raise AcceptanceError(
                "ADB is not UID 0. Re-run live mode with --allow-adb-root if this guest "
                "is authorized for temporary ADB root; no guest mutation was attempted."
            )
        # Mark this before the request so cleanup will still attempt to restore
        # a non-root initial state if the adbd restart itself reports a timeout.
        self.adb_root_changed = True
        self.adb.run(("root",), check=False, output_limit=64 * 1024)
        self.wait_for_adb_uid(True)

    def package_inventory(self) -> dict[str, dict[str, Any]]:
        result = self.adb.shell(("pm", "list", "packages", "-U"), output_limit=MAX_COMMAND_OUTPUT_BYTES)
        self.require_same_boot("package inventory")
        return parse_package_inventory(result.stdout)

    def package_paths(self, package: str) -> list[str]:
        result = self.adb.shell(("pm", "path", package), check=False, output_limit=64 * 1024)
        self.require_same_boot(f"package path {package}")
        if result.exit_code != 0:
            return []
        return parse_package_paths(result.stdout)

    def resolved_activity(self, package: str) -> str | None:
        result = self.adb.shell(
            ("cmd", "package", "resolve-activity", "--brief", package),
            check=False,
            output_limit=64 * 1024,
        )
        self.require_same_boot(f"activity inventory {package}")
        if result.exit_code != 0:
            return None
        return parse_resolved_activity(result.stdout)

    def store_inventory(self, packages: dict[str, dict[str, Any]]) -> dict[str, Any]:
        records: dict[str, Any] = {}
        activities: dict[str, str | None] = {}
        for package in GOOGLE_PACKAGES:
            record = dict(packages.get(package, {"package": package, "uid": None, "uids": [], "ambiguous_uid": False, "raw": []}))
            installed = package in packages and not record.get("ambiguous_uid", False)
            record["installed"] = installed
            record["paths"] = self.package_paths(package) if installed else []
            activity = self.resolved_activity(package) if installed else None
            record.pop("raw", None)
            records[package] = record
            activities[package] = activity
        self.require_same_boot("Store inventory completion")
        all_installed = all(
            records[package]["installed"] and records[package]["paths"]
            for package in GOOGLE_PACKAGES
        )
        return {
            "boot_id": self.boot_id,
            "packages": records,
            "activities": activities,
            "all_core_packages_installed": all_installed,
            "play_store_activity_present": bool(activities.get("com.android.vending")),
            "status": "complete_inventory" if all_installed else "partial",
        }

    def launch_store(self, activity: str | None) -> dict[str, Any]:
        """Observe only the Store launch surface; never sign in or download."""

        if not activity:
            return {
                "status": "not_available",
                "launched": False,
                "reason": "No com.android.vending activity was resolved.",
            }
        if not activity.startswith("com.android.vending/"):
            raise AcceptanceError(f"resolved Store activity escaped the fixed package: {activity!r}")
        self.require_same_boot("before Play Store launch observation")
        result = self.adb.shell(
            ("am", "start", "-W", "-n", activity),
            check=False,
            output_limit=128 * 1024,
        )
        self.require_same_boot("Play Store launch observation")
        output = (result.stdout + ("\n" + result.stderr if result.stderr else "")).strip()
        launched = bool(
            result.exit_code == 0
            and re.search(r"(?m)^Status:\s*ok\s*$", output)
        )
        observation = {
            "status": "observed" if launched else "failed",
            "launched": launched,
            "activity": activity,
            "exit_code": result.exit_code,
            "output": output[:2_000],
            "boot_id": self.boot_id,
        }
        # Do not force-stop Store here. The caller explicitly opted into this
        # observation, and preserving the resulting UI/process state is safer
        # than destroying a pre-existing user session.
        return observation

    def install_probe_if_requested(self, packages: dict[str, dict[str, Any]]) -> dict[str, Any]:
        apk = self.args.root_probe_apk
        was_installed = ROOT_PROBE_PACKAGE in packages
        self.probe_was_installed = was_installed
        if apk is None:
            if not was_installed:
                raise AcceptanceError(
                    f"{ROOT_PROBE_PACKAGE} is not installed; pass --root-probe-apk explicitly "
                    "or install the repository-owned RootProbe first."
                )
            return {"performed": False, "preexisting": True, "path": None}
        apk_path = Path(apk).expanduser().resolve()
        if not apk_path.is_file():
            raise AcceptanceError(f"RootProbe APK does not exist: {apk_path}")
        if was_installed:
            raise AcceptanceError(
                f"Refusing to replace pre-existing {ROOT_PROBE_PACKAGE}; omit --root-probe-apk "
                "to exercise the installed repository-owned probe. Existing package data is preserved."
            )
        install_args = ["install", "--no-incremental"]
        install_args.append(str(apk_path))
        self.require_same_boot("before RootProbe installation")
        # Set this before the mutation. If adb reports a timeout or a later
        # inventory read fails, cleanup must still attempt to remove the newly
        # installed package in the original boot.
        self.probe_installed_by_script = True
        self.adb.run(install_args, output_limit=256 * 1024)
        self.require_same_boot("RootProbe installation")
        installed = self.package_inventory()
        if ROOT_PROBE_PACKAGE not in installed:
            raise AcceptanceError("RootProbe APK installed without its expected package")
        return {"performed": True, "preexisting": was_installed, "path": str(apk_path)}

    def resolve_probe_uid(self) -> tuple[int, list[str]]:
        packages = self.package_inventory()
        record = packages.get(ROOT_PROBE_PACKAGE)
        if record is None or record.get("uid") is None or record.get("ambiguous_uid"):
            raise AcceptanceError("RootProbe package has no unambiguous application UID")
        uid = _require_uid(record["uid"], label="RootProbe UID")
        same_uid = sorted(
            package
            for package, candidate in packages.items()
            if candidate.get("uid") == uid
        )
        if same_uid != [ROOT_PROBE_PACKAGE]:
            raise AcceptanceError(
                f"RootProbe UID is shared with an unexpected package: {same_uid!r}"
            )
        self.probe_uid = uid
        return uid, same_uid

    def _diagnostic_command(
        self,
        args: Sequence[str],
        *,
        label: str,
        output_limit: int,
    ) -> dict[str, Any]:
        """Run one read-only, boot-fenced diagnostic command with a hard bound."""

        record: dict[str, Any] = {"args": list(args)}
        try:
            self.require_same_boot(f"before timeout diagnostic {label}")
            result = self.adb.shell(
                args,
                check=False,
                output_limit=output_limit,
            )
            self.require_same_boot(f"after timeout diagnostic {label}")
            record.update(
                {
                    "exit_code": result.exit_code,
                    "stdout": _clip(result.stdout),
                    "stderr": _clip(result.stderr),
                }
            )
        except Exception as error:
            record["error"] = str(error)
        return record

    def _capture_probe_timeout_diagnostics(
        self,
        label: str,
        nonce: str,
        launch_args: Sequence[str],
        launch_result: CommandResult,
        last_log_error: str,
    ) -> None:
        """Attach bounded evidence before cleanup can uninstall RootProbe."""

        root_log_args = ("logcat", "-d", "-s", "RootProbe:V", "*:S")
        framework_log_args = (
            "logcat",
            "-d",
            "-s",
            "AndroidRuntime:V",
            "ActivityManager:V",
            "ActivityTaskManager:V",
            "*:S",
        )
        root_log = self._diagnostic_command(
            root_log_args,
            label=f"RootProbe logcat {label}",
            output_limit=MAX_LOGCAT_OUTPUT_BYTES,
        )
        root_output = root_log.get("stdout", "")
        root_lines = root_output.splitlines() if isinstance(root_output, str) else []
        root_log["nonce_lines"] = [line for line in root_lines if nonce in line]
        root_log["marker_lines"] = [
            line for line in root_lines if ROOT_PROBE_MARKER in line and nonce in line
        ]
        framework_log = self._diagnostic_command(
            framework_log_args,
            label=f"framework logcat {label}",
            output_limit=MAX_LOGCAT_OUTPUT_BYTES,
        )

        pidof = self._diagnostic_command(
            ("pidof", ROOT_PROBE_PACKAGE),
            label=f"RootProbe pidof {label}",
            output_limit=4 * 1024,
        )
        pid_output = pidof.get("stdout", "")
        pids = sorted(parse_pid_list(pid_output)) if isinstance(pid_output, str) else []
        process_state: list[dict[str, Any]] = []
        for pid in pids[:16]:
            process_state.append(
                self._diagnostic_command(
                    ("ps", "-p", str(pid)),
                    label=f"RootProbe ps {label} pid {pid}",
                    output_limit=MAX_STATUS_OUTPUT_BYTES,
                )
            )
        thread_state: list[dict[str, Any]] = []
        for pid in pids[:16]:
            thread_state.append(
                self._diagnostic_command(
                    ("ps", "-T", "-p", str(pid), "-o", "PID,TID,STAT,WCHAN,NAME"),
                    label=f"RootProbe threads {label} pid {pid}",
                    output_limit=16 * 1024,
                )
            )
        process_table = self._diagnostic_command(
            ("ps", "-A", "-o", "UID,PID,PPID,STAT,WCHAN,NAME"),
            label=f"process table {label}",
            output_limit=MAX_STATUS_OUTPUT_BYTES,
        )
        daemon_pidof = self._diagnostic_command(
            ("pidof", "meomeorootd"),
            label=f"meomeorootd pidof {label}",
            output_limit=4 * 1024,
        )
        daemon_output = daemon_pidof.get("stdout", "")
        daemon_pids = sorted(parse_pid_list(daemon_output)) if isinstance(daemon_output, str) else []

        probe_report = self.last_report.setdefault("probe", {})
        timeout_diagnostics = probe_report.setdefault("timeout_diagnostics", {})
        timeout_diagnostics[label] = {
            "nonce": nonce,
            "timeout_seconds": self.args.probe_timeout,
            "last_log_error": last_log_error,
            "launch": {
                "args": list(launch_args),
                "exit_code": launch_result.exit_code,
                "stdout": _clip(launch_result.stdout),
                "stderr": _clip(launch_result.stderr),
            },
            "logcat": {
                "root_probe": root_log,
                "framework": framework_log,
            },
            "process": {
                "package": ROOT_PROBE_PACKAGE,
                "pidof": pidof,
                "pids": pids,
                "ps": process_state,
                "threads": thread_state,
                "process_table": process_table,
                "daemon": {
                    "package": "meomeorootd",
                    "pidof": daemon_pidof,
                    "pids": daemon_pids,
                },
            },
        }

    def probe_once(self, label: str, *, expect_root: bool) -> dict[str, Any]:
        if self.probe_uid is None:
            raise AcceptanceError("RootProbe UID was not resolved")
        self.require_same_boot(f"before RootProbe {label}")
        self.adb.shell(("am", "force-stop", ROOT_PROBE_PACKAGE), output_limit=64 * 1024)
        self.require_same_boot(f"force-stop RootProbe {label}")
        nonce = f"{label}-{uuid.uuid4().hex}"
        launch_args = (
            "am",
            "start",
            "-W",
            "-n",
            ROOT_PROBE_COMPONENT,
            "--es",
            "root_probe_nonce",
            nonce,
        )
        self.require_same_boot(f"before launch RootProbe {label}")
        launch_result = self.adb.shell(
            launch_args,
            output_limit=128 * 1024,
        )
        self.require_same_boot(f"launch RootProbe {label}")
        deadline = time.monotonic() + self.args.probe_timeout
        last_log_error = ""
        result: dict[str, Any] | None = None
        while time.monotonic() < deadline:
            try:
                self.require_same_boot(f"RootProbe log poll {label}")
                logs = self.adb.shell(
                    ("logcat", "-d", "-s", "RootProbe:V", "*:S"),
                    output_limit=MAX_LOGCAT_OUTPUT_BYTES,
                )
                candidates = parse_probe_results(logs.stdout, nonce)
                if candidates:
                    result = candidates[-1]
                    break
            except AcceptanceError as error:
                last_log_error = str(error)
            time.sleep(0.25)
        if result is None:
            self._capture_probe_timeout_diagnostics(
                label,
                nonce,
                launch_args,
                launch_result,
                last_log_error,
            )
            raise AcceptanceError(
                f"RootProbe did not emit a result for {label} within "
                f"{self.args.probe_timeout:.1f}s; {last_log_error or 'no matching log marker'}"
            )
        self.require_same_boot(f"RootProbe result {label}")
        validate_probe_result(result, self.probe_uid, expect_root=expect_root)
        pid_result = self.adb.shell(
            ("pidof", ROOT_PROBE_PACKAGE),
            check=False,
            output_limit=4 * 1024,
        )
        self.require_same_boot(f"RootProbe PID read {label}")
        pids = parse_pid_list(pid_result.stdout)
        marker_pid = result["pid"]
        if pid_result.exit_code != 0 or marker_pid not in pids:
            raise AcceptanceError(
                f"RootProbe marker PID {marker_pid!r} is not a live PID for "
                f"{ROOT_PROBE_PACKAGE}: {pid_result.stdout.strip()!r}"
            )
        return {
            "label": label,
            "nonce": nonce,
            "result": result,
            "expected": "root" if expect_root else "denied",
            "verified": True,
            "boot_id": self.boot_id,
        }

    def cleanup(self, report: dict[str, Any]) -> None:
        cleanup: dict[str, Any] = {"attempted": False, "same_boot": False, "errors": []}
        report["cleanup"] = cleanup
        try:
            current_boot = self.read_boot_id()
        except Exception as error:
            cleanup["errors"].append(f"could not read boot_id for cleanup: {error}")
            return
        if self.boot_id is None or current_boot != self.boot_id:
            cleanup["skipped"] = "guest boot_id changed; no mutation sent to a new guest"
            report["session"]["cleanup_boot_id"] = current_boot
            return
        cleanup["attempted"] = True
        cleanup["same_boot"] = True
        report["session"]["cleanup_boot_id"] = current_boot

        # Keep ADB root until broker state has been restored. If root was not
        # available at the beginning, it was explicitly authorized by the
        # caller via --allow-adb-root before any control command was sent.
        try:
            if self.initial_broker is not None and self.probe_uid is not None:
                current = self.read_broker()
                desired_grant = self.probe_uid in self.initial_broker.granted_uids
                current_grant = self.probe_uid in current.granted_uids
                if current_grant != desired_grant:
                    self.rootctl("grant" if desired_grant else "revoke", self.probe_uid)
                current = self.read_broker()
                if current.enabled != self.initial_broker.enabled:
                    self.rootctl("enable" if self.initial_broker.enabled else "disable")
        except Exception as error:
            cleanup["errors"].append(f"broker/grant restoration failed: {error}")

        if self.probe_installed_by_script:
            try:
                self.require_same_boot("before RootProbe uninstall")
                self.adb.run(("uninstall", ROOT_PROBE_PACKAGE), output_limit=64 * 1024)
                self.require_same_boot("RootProbe uninstall")
                cleanup["probe_uninstalled"] = True
            except Exception as error:
                cleanup["errors"].append(f"RootProbe uninstall failed: {error}")

        if self.adb_root_changed and self.initial_adb_uid is not None and self.initial_adb_uid != 0:
            try:
                self.require_same_boot("before restoring non-root ADB")
                self.adb.run(("unroot",), output_limit=64 * 1024)
                self.wait_for_adb_uid(False)
                cleanup["adb_restored_non_root"] = True
            except Exception as error:
                cleanup["errors"].append(f"ADB unroot restoration failed: {error}")
        cleanup["restored"] = not cleanup["errors"]

    def run(self) -> dict[str, Any]:
        report: dict[str, Any] = {
            "schema": SCHEMA,
            "mode": "live",
            "status": "running",
            "adb": {
                "path": self.args.adb,
                "serial": self.args.serial,
                "server_port": self.args.adb_server_port,
            },
            "session": {"boot_id": None, "same_boot": True},
            "root_broker": {"validated": False, "initial": None, "final": None},
            "probe": {
                "package": ROOT_PROBE_PACKAGE,
                "component": ROOT_PROBE_COMPONENT,
                "uid": None,
                "stages": {},
            },
            "store_inventory": {
                "status": "not_observed",
                "packages": {},
                "activities": {},
                "launch": {"status": "not_requested", "launched": False},
                "launch_requested": bool(self.args.observe_store_launch),
            },
            "play_sign_in": {
                "status": "not_run",
                "reason": "This acceptance flow never enters a Google account.",
            },
            "play_downloads": {
                "status": "not_run",
                "reason": "This acceptance flow never downloads an app or content.",
            },
            "play_integrity": {
                "status": "not_run",
                "reason": "No Play Integrity token or service verdict is requested by this flow.",
            },
            "play_service_acceptance": {
                "status": "not_run",
                "reason": "Package presence is not a service-side acceptance result.",
            },
            "claims": {
                "app_uid_denied_before_grant": False,
                "app_uid_root_after_grant": False,
                "app_uid_denied_after_revoke": False,
                "custom_broker_validated": False,
                "store_core_packages_inventory": False,
                "store_launch_observed": False,
                "play_sign_in": False,
                "play_downloads": False,
                "play_integrity": False,
                "play_service_acceptance": False,
            },
        }
        self.last_report = report
        try:
            self.boot_id = self.read_boot_id()
            self.initial_adb_uid = self.read_adb_uid()
            try:
                self.initial_broker = self.read_broker()
            except AcceptanceError:
                # A non-root adb shell may be unable to reach the product
                # control socket. We may retry only after an explicit opt-in.
                self.ensure_adb_root()
                self.initial_broker = self.read_broker()
            report["session"]["boot_id"] = self.boot_id
            report["root_broker"]["initial"] = self.initial_broker.as_dict()
            report["root_broker"]["validated"] = True
            report["claims"]["custom_broker_validated"] = True

            self.ensure_adb_root()
            packages = self.package_inventory()
            report["probe"]["installation"] = self.install_probe_if_requested(packages)
            self.probe_uid, same_uid = self.resolve_probe_uid()
            report["probe"]["uid"] = self.probe_uid
            report["probe"]["uid_packages"] = same_uid
            packages = self.package_inventory()
            report["store_inventory"] = self.store_inventory(packages)
            report["store_inventory"]["launch_requested"] = bool(self.args.observe_store_launch)
            if self.args.observe_store_launch:
                store_launch = self.launch_store(
                    report["store_inventory"]["activities"].get("com.android.vending")
                )
            else:
                store_launch = {
                    "status": "not_requested",
                    "launched": False,
                    "reason": "Store launch observation was not requested.",
                }
            report["store_inventory"]["launch"] = store_launch
            report["claims"]["store_core_packages_inventory"] = bool(
                report["store_inventory"]["all_core_packages_installed"]
            )
            report["claims"]["store_launch_observed"] = bool(
                report["store_inventory"]["launch"].get("launched")
            )

            current = self.read_broker()
            if not current.enabled:
                current = self.rootctl("enable")
            if self.probe_uid in current.granted_uids:
                current = self.rootctl("revoke", self.probe_uid)
            report["probe"]["stages"]["before_grant"] = self.probe_once(
                "before-grant", expect_root=False
            )
            report["claims"]["app_uid_denied_before_grant"] = True

            current = self.rootctl("grant", self.probe_uid)
            if self.probe_uid not in current.granted_uids:
                raise AcceptanceError("broker did not acknowledge the RootProbe UID grant")
            report["probe"]["stages"]["after_grant"] = self.probe_once(
                "after-grant", expect_root=True
            )
            report["claims"]["app_uid_root_after_grant"] = True

            current = self.rootctl("revoke", self.probe_uid)
            if self.probe_uid in current.granted_uids:
                raise AcceptanceError("broker still lists the RootProbe UID after revoke")
            report["probe"]["stages"]["after_revoke"] = self.probe_once(
                "after-revoke", expect_root=False
            )
            report["claims"]["app_uid_denied_after_revoke"] = True
            self.require_same_boot("acceptance completion")
            report["root_broker"]["during_test"] = current.as_dict()
            store_complete = bool(report["claims"]["store_core_packages_inventory"])
            if self.args.observe_store_launch:
                store_complete = store_complete and bool(report["claims"]["store_launch_observed"])
            if store_complete:
                report["status"] = "passed"
            else:
                report["status"] = "partial"
                report["error"] = (
                    "RootProbe acceptance passed; Store package/activity evidence is partial. "
                    "See store_inventory. Play sign-in and service acceptance remain untested."
                )
        except Exception as error:
            report["status"] = "failed"
            report["error"] = str(error)
            try:
                report["session"]["same_boot"] = self.boot_id == self.read_boot_id()
            except Exception:
                report["session"]["same_boot"] = False
        finally:
            self.cleanup(report)
            try:
                final_boot = self.read_boot_id()
                report["session"]["final_boot_id"] = final_boot
                report["session"]["same_boot"] = report["session"].get("same_boot", True) and final_boot == self.boot_id
            except Exception as error:
                report["session"]["same_boot"] = False
                report["session"]["final_boot_error"] = str(error)
            try:
                final_status = self.read_broker()
                report["root_broker"]["final"] = final_status.as_dict()
            except Exception as error:
                report["root_broker"]["final_error"] = str(error)
            if report.get("status") in {"passed", "partial"} and report.get("cleanup", {}).get("restored") is not True:
                report["status"] = "failed"
                report["error"] = "acceptance completed but initial guest state was not fully restored"
        return report


def write_report(report: Mapping[str, Any], path: str | None) -> None:
    encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
    if path is None:
        sys.stdout.write(encoded)
        return
    destination = Path(path).expanduser().resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_name(destination.name + ".tmp")
    temporary.write_text(encoded, encoding="utf-8")
    os.replace(temporary, destination)
    sys.stdout.write(f"{destination}\n")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="enable bounded live ADB execution")
    parser.add_argument("--adb", help="explicit adb executable path (required with --live)")
    parser.add_argument("--serial", help="explicit ADB serial (required with --live)")
    parser.add_argument(
        "--adb-server-port",
        type=int,
        help="explicit isolated ADB server port (required with --live; never defaults to 5037)",
    )
    parser.add_argument(
        "--root-probe-apk",
        help="explicit repository-owned RootProbe APK to install; omit to use an installed probe",
    )
    parser.add_argument(
        "--observe-store-launch",
        action="store_true",
        help="opt in to starting the resolved Play Store activity; inventory alone never launches Store",
    )
    parser.add_argument(
        "--allow-adb-root",
        action="store_true",
        help="explicitly allow temporary adb root when the guest starts non-root",
    )
    parser.add_argument(
        "--command-timeout",
        type=float,
        default=15.0,
        help="per-command timeout in seconds, clamped to 1..60 (default: 15)",
    )
    parser.add_argument(
        "--probe-timeout",
        type=float,
        default=20.0,
        help="per-app-result timeout in seconds, clamped to 1..60 (default: 20)",
    )
    parser.add_argument("--report", help="write JSON report to this path as well as printing its path")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not 1.0 <= args.command_timeout <= 60.0:
        parser.error("--command-timeout must be between 1 and 60 seconds")
    if not 1.0 <= args.probe_timeout <= 60.0:
        parser.error("--probe-timeout must be between 1 and 60 seconds")
    if not args.live:
        if args.allow_adb_root:
            parser.error("--allow-adb-root requires --live")
        write_report(dry_run_report(), args.report)
        return 0
    if not args.adb or not args.serial or args.adb_server_port is None:
        parser.error("--live requires explicit --adb, --serial, and --adb-server-port")
    if not 1 <= args.adb_server_port <= 65_535:
        parser.error("--adb-server-port must be between 1 and 65535")
    report = LiveAcceptance(args).run()
    write_report(report, args.report)
    return 0 if report.get("status") == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
