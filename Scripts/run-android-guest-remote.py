#!/usr/bin/env python3
"""Bounded, review-first remote Linux build launcher for the Android guest.

The default action is a local dry-run.  ``--execute`` is required for SSH.
Only the project guest overlay/tools, the build validators, and the operator's
exact Google bundle are transferred.  The AOSP checkout is separate and
persistent below the explicitly supplied remote root.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import shlex
import signal
import shutil
import stat
import subprocess
import sys
import tarfile
import textwrap
import time
import uuid
from typing import Any, Sequence

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_DIR = REPO_ROOT / "Scripts"
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
ALIAS_RE = re.compile(r"^[A-Za-z0-9_.@:-]+$")
MAX_OUTPUT = 16_000
MAX_WATCH_SECONDS = 3_600
DEFAULT_JOBS = 4
DEFAULT_MIN_RAM_GIB = 48
DEFAULT_MIN_FREE_GIB = 400
RAM_ALLOWANCE_PERCENT = 5
BYTES_PER_GIB = 1024 ** 3
RUNS_DIR = "meomeoplayer-guest-builds"
LOCK_NAME = ".meomeoplayer-android-guest.lock"
DISTRIBUTION_MODES = {
    "google": "PREBAKED_IN_GUEST",
    "aosp-only": "EXCLUDED_FROM_BUILD",
    "development-without-google": "NOT_PROVIDED",
}

TREES = (("source/GuestOS", REPO_ROOT / "GuestOS"), ("source/GuestTools", REPO_ROOT / "GuestTools"))
FILES = (
    ("source/Scripts/build-android-guest.sh", SCRIPT_DIR / "build-android-guest.sh"),
    ("source/Scripts/patch-guest-safety-center.py", SCRIPT_DIR / "patch-guest-safety-center.py"),
    ("source/Scripts/patch-guest-permission-dialog.py", SCRIPT_DIR / "patch-guest-permission-dialog.py"),
    ("source/Scripts/validate-meomeo-gms-bundle.py", SCRIPT_DIR / "validate-meomeo-gms-bundle.py"),
    ("source/Scripts/validate-meomeo-app-resources.py", SCRIPT_DIR / "validate-meomeo-app-resources.py"),
    ("source/Scripts/validate-default-wallpaper.py", SCRIPT_DIR / "validate-default-wallpaper.py"),
    ("source/Scripts/inspect-apk-lineage.java", SCRIPT_DIR / "inspect-apk-lineage.java"),
)


class RemoteGuestError(RuntimeError):
    pass


@dataclass(frozen=True)
class Paths:
    remote_root: str
    run_id: str
    run: str
    source: str
    google: str
    provenance: str
    aosp: str
    status: str
    log: str
    pid: str
    lock: str
    verifier: str
    wrapper: str


@dataclass(frozen=True)
class Record:
    payload: dict[str, Any]
    canonical: bytes
    sha256: str


@dataclass(frozen=True)
class Plan:
    alias: str
    identity_file: str | None
    known_hosts_file: str | None
    paths: Paths
    jobs: int
    min_ram: int
    min_free: int
    bundle: Path | None
    inventory: Record | None
    reuse_gms_from_run: str | None = None
    no_sync: bool = False
    distribution_mode: str = "google"
    google_bundle_status: str = "PREBAKED_IN_GUEST"


@dataclass(frozen=True)
class Result:
    code: int
    stdout: str
    stderr: str


def ram_preflight_measurement(nominal_gib: int, observed_bytes: int) -> dict[str, Any]:
    """Return the byte-exact RAM decision shared with the remote preflight.

    ``MemTotal`` is reported by Linux in KiB.  The caller converts it to bytes
    before calling this helper so a host with a nominal 48 GiB allocation and
    roughly 46 GiB visible to the kernel can pass the bounded 5% reservation,
    while a 16 GiB host cannot.
    """
    if nominal_gib < 1:
        raise ValueError("nominal RAM must be positive")
    if observed_bytes < 0:
        raise ValueError("observed RAM cannot be negative")
    nominal_bytes = nominal_gib * BYTES_PER_GIB
    allowance_bytes = nominal_bytes * RAM_ALLOWANCE_PERCENT // 100
    required_bytes = nominal_bytes - allowance_bytes
    return {
        "ram_nominal_gib": nominal_gib,
        "ram_nominal_bytes": nominal_bytes,
        "ram_observed_bytes": observed_bytes,
        "ram_observed_gib": round(observed_bytes / BYTES_PER_GIB, 3),
        "ram_allowance_percent": RAM_ALLOWANCE_PERCENT,
        "ram_allowance_bytes": allowance_bytes,
        "ram_required_bytes": required_bytes,
        "ram_passed": observed_bytes >= required_bytes,
    }


def bounded(value: bytes | str | None, limit: int = MAX_OUTPUT) -> str:
    if value is None:
        return ""
    text = value.decode("utf-8", "replace") if isinstance(value, bytes) else value
    if len(text) <= limit:
        return text
    half = limit // 2
    return text[:half] + "\n...<output truncated>...\n" + text[-half:]


def validate_alias(value: str) -> str:
    if not value or value.startswith("-") or len(value) > 255 or not ALIAS_RE.fullmatch(value):
        raise RemoteGuestError("--host-ssh-alias must be a single SSH alias/user@host without shell punctuation")
    return value


def validate_remote_root(value: str) -> str:
    if not value.startswith("/") or value == "/" or any(part in {"", ".", ".."} for part in PurePosixPath(value).parts):
        raise RemoteGuestError("--remote-root must be a non-root absolute path without . or .. components")
    return value.rstrip("/")


def validate_uuid(value: str) -> str:
    if not UUID_RE.fullmatch(value):
        raise RemoteGuestError("run id must be a lower-case UUID")
    return value


def rjoin(base: str, *parts: str) -> str:
    value = posixpath.join(base, *parts)
    if not value.startswith("/") or any(part in {"", ".", ".."} for part in PurePosixPath(value).parts):
        raise RemoteGuestError(f"unsafe remote path: {value}")
    return value


def paths_for(root: str, run_id: str) -> Paths:
    run = rjoin(rjoin(root, RUNS_DIR), run_id)
    provenance = rjoin(run, "provenance")
    return Paths(
        remote_root=root, run_id=run_id, run=run,
        source=rjoin(run, "source"), google=rjoin(run, "inputs", "google-bundle"),
        provenance=provenance, aosp=rjoin(root, "aosp-android-16"),
        status=rjoin(run, "status.json"), log=rjoin(run, "build.log"),
        pid=rjoin(run, "build.pid"), lock=rjoin(root, LOCK_NAME),
        verifier=rjoin(provenance, "verify-source.py"), wrapper=rjoin(provenance, "remote-build.py"),
    )


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def internal_symlink(path: Path, root: Path) -> str:
    target = os.readlink(path)
    if os.path.isabs(target):
        raise RemoteGuestError(f"absolute staged symlink refused: {path}")
    resolved = (path.parent / target).resolve(strict=False)
    try:
        resolved.relative_to(root.resolve())
    except ValueError as error:
        raise RemoteGuestError(f"staged symlink escapes input root: {path}") from error
    if not os.path.lexists(resolved):
        raise RemoteGuestError(f"staged symlink target is missing: {path}")
    return target


def inventory_path(path: Path, arc: str, root: Path) -> list[dict[str, Any]]:
    metadata = path.lstat()
    mode = stat.S_IMODE(metadata.st_mode)
    if stat.S_ISLNK(metadata.st_mode):
        target = internal_symlink(path, root)
        raw = target.encode()
        return [{"path": arc, "kind": "symlink", "mode": mode, "size": len(raw),
                 "sha256": hashlib.sha256(raw).hexdigest(), "target": target}]
    if stat.S_ISREG(metadata.st_mode):
        return [{"path": arc, "kind": "regular", "mode": mode,
                 "size": metadata.st_size, "sha256": sha256_file(path)}]
    if stat.S_ISDIR(metadata.st_mode):
        rows: list[dict[str, Any]] = [{"path": arc, "kind": "directory", "mode": mode}]
        for child in sorted(path.iterdir(), key=lambda item: item.name):
            rows.extend(inventory_path(child, f"{arc}/{child.name}", root))
        return rows
    raise RemoteGuestError(f"unsupported special file in staged input: {path}")


def validate_bundle(bundle: Path) -> None:
    if bundle.is_symlink() or not bundle.is_dir():
        raise RemoteGuestError("--gms-bundle must be an existing non-symlink directory")
    contract_file = bundle / "bundle.json"
    if contract_file.is_symlink() or not contract_file.is_file():
        raise RemoteGuestError("Google bundle must contain a regular bundle.json")
    try:
        contract = json.loads(contract_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise RemoteGuestError(f"cannot read Google bundle.json: {error}") from error
    roles = {"play_store": "com.android.vending", "gms_core": "com.google.android.gms", "gsf": "com.google.android.gsf"}
    if not isinstance(contract, dict) or contract.get("schema") != 1:
        raise RemoteGuestError("Google bundle.json must declare schema=1")
    if contract.get("distribution") != "operator-provided" or contract.get("signing_lineage_verified") is not True:
        raise RemoteGuestError("Google bundle.json must be operator-provided and lineage-verified")
    packages = contract.get("packages")
    if not isinstance(packages, dict) or set(packages) != set(roles):
        raise RemoteGuestError("Google bundle.json packages must contain exactly play_store, gms_core and gsf")
    root = bundle.resolve()
    for role, package_name in roles.items():
        item = packages[role]
        if not isinstance(item, dict) or item.get("package") != package_name:
            raise RemoteGuestError(f"Google bundle role {role} has the wrong package")
        raw_path = item.get("apk")
        relative = Path(raw_path) if isinstance(raw_path, str) else Path("")
        if not isinstance(raw_path, str) or not raw_path or os.path.isabs(raw_path) or len(relative.parts) > 2 or any(part in {"", ".", ".."} for part in relative.parts):
            raise RemoteGuestError(f"Google bundle role {role} has an unsafe APK path")
        apk = bundle / relative
        if apk.is_symlink() or not apk.is_file() or root not in apk.resolve().parents:
            raise RemoteGuestError(f"Google bundle role {role} APK is missing or escapes the bundle")
        for field in ("sha256", "signer_cert_sha256"):
            if not isinstance(item.get(field), str) or not HEX64.fullmatch(item[field]):
                raise RemoteGuestError(f"Google bundle role {role} has an invalid {field}")


def make_inventory(bundle: Path | None, distribution_mode: str = "google",
                   google_bundle_status: str | None = None) -> Record:
    if distribution_mode not in DISTRIBUTION_MODES:
        raise RemoteGuestError(f"unsupported distribution mode: {distribution_mode}")
    expected_status = DISTRIBUTION_MODES[distribution_mode]
    if google_bundle_status is None:
        google_bundle_status = expected_status
    if google_bundle_status != expected_status:
        raise RemoteGuestError(
            f"distribution mode {distribution_mode} requires google_bundle_status={expected_status}"
        )
    if distribution_mode == "google" and bundle is None:
        raise RemoteGuestError("Google distribution requires a bundle")
    if distribution_mode != "google" and bundle is not None:
        raise RemoteGuestError("Google bundle must be omitted for a Google-free distribution")
    rows: list[dict[str, Any]] = []
    for arc, source in TREES:
        if source.is_symlink() or not source.is_dir():
            raise RemoteGuestError(f"required source tree is missing or symlinked: {source}")
        rows.extend(inventory_path(source, arc, source))
    for arc, source in FILES:
        if source.is_symlink() or not source.is_file():
            raise RemoteGuestError(f"required source helper is missing or symlinked: {source}")
        rows.extend(inventory_path(source, arc, source.parent))
    if bundle is not None:
        rows.extend(inventory_path(bundle, "inputs/google-bundle", bundle))
    rows.sort(key=lambda item: item["path"])
    payload = {
        "schema": "meomeoplayer.remote-guest-source-inventory.v1",
        "distribution_mode": distribution_mode,
        "google_bundle_status": google_bundle_status,
        "records": rows,
    }
    canonical = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
    return Record(payload, canonical, hashlib.sha256(canonical).hexdigest())


def validate_known_hosts_file(value: str) -> str:
    path = Path(value).expanduser()
    if not path.is_absolute() or path.is_symlink() or not path.is_file():
        raise RemoteGuestError("--ssh-known-hosts-file must be an existing absolute non-symlink regular file")
    return path.as_posix()


def ssh_argv(alias: str, identity_file: str | None, remote: Sequence[str],
             known_hosts_file: str | None = None) -> list[str]:
    validate_alias(alias)
    if not remote:
        raise RemoteGuestError("remote command cannot be empty")
    args = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=5",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"]
    if identity_file:
        args.extend(["-i", identity_file])
    if known_hosts_file:
        args.extend(["-o", f"UserKnownHostsFile={validate_known_hosts_file(known_hosts_file)}"])
    args.extend([alias, shlex.join(list(remote))])
    return args


def run_process(command: Sequence[str], input_data: bytes | None = None, timeout: int = 300) -> Result:
    process = subprocess.Popen(list(command), stdin=subprocess.PIPE if input_data is not None else subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True, shell=False)
    try:
        stdout, stderr = process.communicate(input=input_data, timeout=timeout)
    except subprocess.TimeoutExpired as error:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            stdout, stderr = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            stdout, stderr = process.communicate()
        raise RemoteGuestError(f"command timed out after {timeout}s: {shlex.join(command)}\n{bounded(error.stdout)}{bounded(error.stderr)}") from error
    return Result(process.returncode, bounded(stdout), bounded(stderr))


def ssh(plan: Plan, remote: Sequence[str], input_data: bytes | None = None, timeout: int = 300) -> Result:
    return run_process(ssh_argv(plan.alias, plan.identity_file, remote, plan.known_hosts_file), input_data, timeout)


REMOTE_PREFLIGHT = r'''
import json, os, platform, shutil, sys
from pathlib import Path
root = Path(sys.argv[1]); min_ram = int(sys.argv[2]); min_free = int(sys.argv[3])
RAM_ALLOWANCE_PERCENT = __MEOMEOPLAYER_RAM_ALLOWANCE_PERCENT__
required = ("repo", "git", "python3", "sha256sum", "df", "awk", "find", "bash", "tar", "java", "javac")
errors = []
if platform.system() != "Linux": errors.append(f"OS={platform.system()} (Linux required)")
if platform.machine().lower() not in {"x86_64", "amd64"}: errors.append(f"architecture={platform.machine()} (x86_64 required)")
if root.is_symlink() or not root.is_dir(): errors.append(f"remote root is not an existing non-symlink directory: {root}")
memtotal_kib = None
try:
    for line in Path("/proc/meminfo").read_text(encoding="ascii").splitlines():
        if line.startswith("MemTotal:"):
            memtotal_kib = int(line.split()[1]); break
except (OSError, ValueError): errors.append("could not read /proc/meminfo")
ram_nominal_bytes = min_ram * (1024 ** 3)
ram_allowance_bytes = ram_nominal_bytes * RAM_ALLOWANCE_PERCENT // 100
ram_required_bytes = ram_nominal_bytes - ram_allowance_bytes
ram_observed_bytes = (memtotal_kib or 0) * 1024
ram_passed = memtotal_kib is not None and ram_observed_bytes >= ram_required_bytes
if memtotal_kib is None:
    errors.append("could not read MemTotal from /proc/meminfo")
elif not ram_passed:
    errors.append(f"RAM observed={ram_observed_bytes} bytes < required={ram_required_bytes} bytes (nominal={ram_nominal_bytes} bytes, allowance={RAM_ALLOWANCE_PERCENT}%/{ram_allowance_bytes} bytes)")
free = 0
if root.is_dir():
    try:
        info = os.statvfs(root); free = info.f_bavail * info.f_frsize // (1024 ** 3)
    except OSError as error: errors.append(f"could not read free space: {error}")
if free < min_free: errors.append(f"free_space={free}GiB < required {min_free}GiB")
missing = [name for name in required if shutil.which(name) is None]
if missing: errors.append("missing commands: " + ", ".join(missing))
result = {"schema":"meomeoplayer.remote-guest-preflight.v1", "status":"passed" if not errors else "failed",
          "host_os":platform.system(), "architecture":platform.machine(),
          "ram_nominal_gib":min_ram, "ram_nominal_bytes":ram_nominal_bytes,
          "ram_observed_memtotal_kib":memtotal_kib, "ram_observed_bytes":ram_observed_bytes,
          "ram_observed_gib":round(ram_observed_bytes / (1024 ** 3), 3),
          "ram_allowance_percent":RAM_ALLOWANCE_PERCENT, "ram_allowance_bytes":ram_allowance_bytes,
          "ram_required_bytes":ram_required_bytes, "ram_passed":ram_passed,
          "ram_gib":ram_observed_bytes // (1024 ** 3), "free_gib":free,
          "required_commands":list(required), "missing_commands":missing, "errors":errors}
print(json.dumps(result, sort_keys=True)); raise SystemExit(0 if not errors else 2)
'''.replace("__MEOMEOPLAYER_RAM_ALLOWANCE_PERCENT__", str(RAM_ALLOWANCE_PERCENT))

REMOTE_PREPARE = r'''import json, os, sys
from pathlib import Path
root = Path(sys.argv[1]); run = Path(sys.argv[2]); status = Path(sys.argv[3]); run_id = sys.argv[4]
aosp = Path(sys.argv[5]); inventory_hash = sys.argv[6]
distribution_mode = sys.argv[7]; google_bundle_status = sys.argv[8]
expected_status = {"google":"PREBAKED_IN_GUEST", "aosp-only":"EXCLUDED_FROM_BUILD",
                   "development-without-google":"NOT_PROVIDED"}.get(distribution_mode)
if expected_status is None or google_bundle_status != expected_status:
    raise SystemExit("invalid distribution provenance contract")
if not root.is_dir() or root.is_symlink(): raise SystemExit(f"remote root is unusable: {root}")
if run.exists(): raise SystemExit(f"refusing to overwrite existing run root: {run}")
run.parent.mkdir(mode=0o700, parents=True, exist_ok=True); run.mkdir(mode=0o700)
for child in (run / "source", run / "inputs", run / "provenance"): child.mkdir(mode=0o700)
record = {"schema":"meomeoplayer.remote-guest-build.v1", "run_id":str(run_id), "state":"staged", "attempt":0,
          "remote_root":str(root), "aosp_root":str(aosp), "source_inventory_sha256":str(inventory_hash),
          "distribution_mode":distribution_mode, "google_bundle_status":google_bundle_status,
          "pid":None, "exit_code":None, "detail":"run root created; source transfer pending"}
tmp = status.with_name(status.name + ".tmp"); tmp.write_text(json.dumps(record, indent=2, sort_keys=True)+"\n", encoding="utf-8"); os.replace(tmp, status)
print(json.dumps({"status":"prepared", "run_id":str(run_id), "run_root":str(run)}))
'''

REMOTE_REUSE_GMS = r'''import hashlib, json, os, re, shutil, stat, sys
from pathlib import Path, PurePosixPath

UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
RUNS_DIR = "meomeoplayer-guest-builds"

def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1024 * 1024): value.update(block)
    return value.hexdigest()

def safe_relative(path, prefix):
    if not isinstance(path, str) or not path.startswith(prefix + "/"):
        raise RuntimeError("reuse receipt contains a path outside the Google bundle")
    relative = path[len(prefix) + 1:]
    parts = PurePosixPath(relative).parts
    if not relative or any(part in {"", ".", ".."} for part in parts) or "\\" in relative:
        raise RuntimeError("reuse receipt contains an unsafe Google-bundle path")
    return relative, parts

def regular_copy(source, target, mode):
    info = source.lstat()
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        raise RuntimeError(f"prior Google-bundle entry is not a regular file: {source}")
    if info.st_nlink != 1:
        raise RuntimeError(f"prior Google-bundle entry is hard-linked: {source}")
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if target.exists() or target.is_symlink():
        raise RuntimeError(f"refusing to overwrite staged Google-bundle entry: {target}")
    with source.open("rb") as input_stream, target.open("xb") as output_stream:
        shutil.copyfileobj(input_stream, output_stream, length=1024 * 1024)
    os.chmod(target, int(mode) & 0o7777)
    if target.is_symlink() or not target.is_file() or target.stat().st_nlink != 1:
        raise RuntimeError(f"copied Google-bundle entry is not an independent regular file: {target}")

def main():
    root = Path(sys.argv[1]); run = Path(sys.argv[2]); source_id = sys.argv[3]
    if not UUID_RE.fullmatch(source_id): raise RuntimeError("source run id must be a lower-case UUID")
    if root.is_symlink() or not root.is_dir(): raise RuntimeError("remote root is unusable")
    runs = root / RUNS_DIR
    if runs.is_symlink() or not runs.is_dir(): raise RuntimeError("remote guest-build root is unusable")
    if run.is_symlink() or not run.is_dir(): raise RuntimeError("new run root is unusable")
    new_id = json.loads((run / "status.json").read_text(encoding="utf-8")).get("run_id")
    if not isinstance(new_id, str) or not UUID_RE.fullmatch(new_id): raise RuntimeError("new run status has an unsafe run id")
    if new_id == source_id: raise RuntimeError("cannot reuse Google bundle from the same run")
    source_run = runs / source_id
    source_inputs = source_run / "inputs"
    source_bundle = source_run / "inputs" / "google-bundle"
    target_bundle = run / "inputs" / "google-bundle"
    if source_run.is_symlink() or not source_run.is_dir(): raise RuntimeError("prior run root is missing or symlinked")
    if source_inputs.is_symlink() or not source_inputs.is_dir(): raise RuntimeError("prior run inputs directory is missing or symlinked")
    if source_bundle.is_symlink() or not source_bundle.is_dir(): raise RuntimeError("prior Google bundle is missing or symlinked")
    inventory_path = run / "provenance" / "source-inventory.json"
    if inventory_path.is_symlink() or not inventory_path.is_file(): raise RuntimeError("frozen source inventory is missing")
    inventory = json.loads(inventory_path.read_text(encoding="utf-8"))
    if not isinstance(inventory, dict) or inventory.get("schema") != "meomeoplayer.remote-guest-source-inventory.v1":
        raise RuntimeError("invalid frozen source inventory")
    records = inventory.get("records")
    if not isinstance(records, list): raise RuntimeError("frozen source inventory records are missing")
    prefix = "inputs/google-bundle"
    rows = []
    for row in records:
        if not isinstance(row, dict):
            continue
        path = row.get("path")
        if path == prefix or (isinstance(path, str) and path.startswith(prefix + "/")):
            rows.append(row)
    root_rows = [row for row in rows if row.get("path") == prefix and row.get("kind") == "directory"]
    if len(root_rows) != 1:
        raise RuntimeError("frozen inventory has no Google-bundle root")
    root_mode = int(root_rows[0].get("mode", 0o700)) & 0o7777
    source_root_info = source_bundle.lstat()
    if stat.S_IMODE(source_root_info.st_mode) != root_mode:
        raise RuntimeError("prior Google-bundle root mode differs from frozen inventory")
    target_bundle.mkdir(mode=root_mode, parents=True, exist_ok=False)
    # mkdir() is affected by umask.  The inventory records the exact mode,
    # so apply it again after creation before the final verifier compares the
    # reconstructed tree.
    os.chmod(target_bundle, root_mode)
    copied = []
    try:
        for row in sorted(rows, key=lambda item: item.get("path", "")):
            path = row.get("path"); kind = row.get("kind")
            if path == prefix:
                continue
            relative, parts = safe_relative(path, prefix)
            source = source_bundle.joinpath(*parts)
            target = target_bundle.joinpath(*parts)
            if source_bundle.resolve() not in source.resolve(strict=False).parents and source.resolve(strict=False) != source_bundle.resolve():
                raise RuntimeError(f"prior Google-bundle entry escapes bundle: {path}")
            if kind == "directory":
                if source.is_symlink() or not source.is_dir(): raise RuntimeError(f"prior directory missing or symlinked: {path}")
                mode = int(row.get("mode", 0o700)) & 0o7777
                if stat.S_IMODE(source.lstat().st_mode) != mode:
                    raise RuntimeError(f"prior Google-bundle directory mode mismatch: {path}")
                target.mkdir(mode=mode, parents=False, exist_ok=False)
                os.chmod(target, mode)
            elif kind == "regular":
                expected = row.get("sha256")
                if not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected): raise RuntimeError(f"invalid frozen hash: {path}")
                source_info = source.lstat()
                if stat.S_ISLNK(source_info.st_mode) or not stat.S_ISREG(source_info.st_mode):
                    raise RuntimeError(f"prior Google-bundle entry is not a regular file: {path}")
                if digest(source) != expected: raise RuntimeError(f"prior Google-bundle hash mismatch: {path}")
                regular_copy(source, target, int(row.get("mode", 0o600)))
                actual = digest(target)
                if actual != expected: raise RuntimeError(f"copied Google-bundle hash mismatch: {path}")
                copied.append({"path":path, "sha256":actual, "size":target.stat().st_size})
            else:
                raise RuntimeError(f"unsupported frozen Google-bundle entry kind: {path}")
    except Exception:
        shutil.rmtree(target_bundle, ignore_errors=True)
        raise
    receipt = {"schema":"meomeoplayer.google-bundle-reuse.v1", "source_run_id":source_id,
               "source_bundle":"inputs/google-bundle", "files":copied}
    receipt_path = run / "provenance" / "google-bundle-reuse.json"
    tmp = receipt_path.with_name(receipt_path.name + ".tmp")
    tmp.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600); os.replace(tmp, receipt_path)
    print(json.dumps({"status":"reused", "source_run_id":source_id, "file_count":len(copied)}, sort_keys=True))

if __name__ == "__main__":
    try: main()
    except Exception as error:
        print("reuse-google-bundle: error: " + str(error)[:800], file=sys.stderr)
        raise SystemExit(2)
'''

REMOTE_STATUS = r'''import json, sys
from pathlib import Path
run = Path(sys.argv[1]); status = run / "status.json"; log = run / "build.log"
if not status.is_file() or status.is_symlink(): raise SystemExit(f"status missing: {status}")
value = json.loads(status.read_text(encoding="utf-8")); tail = ""
if log.is_file() and not log.is_symlink():
    with log.open("rb") as stream:
        stream.seek(0, 2); size = stream.tell(); stream.seek(max(0, size - 8192)); tail = stream.read(8192).decode("utf-8", "replace")
print(json.dumps({"status":value, "log_tail":tail}, sort_keys=True))
'''

REMOTE_MARK_FAILURE = r'''import json, os, sys
from pathlib import Path
path = Path(sys.argv[1]); detail = sys.argv[2]; value = json.loads(path.read_text(encoding="utf-8"))
value.update({"state":"failed", "detail":detail[:800], "exit_code":None})
tmp = path.with_name(path.name + ".tmp"); tmp.write_text(json.dumps(value, indent=2, sort_keys=True)+"\n", encoding="utf-8"); os.replace(tmp, path)
'''


def render_verifier(distribution_mode: str = "google", google_bundle_status: str | None = None) -> str:
    if distribution_mode not in DISTRIBUTION_MODES:
        raise RemoteGuestError(f"unsupported distribution mode: {distribution_mode}")
    expected_status = DISTRIBUTION_MODES[distribution_mode]
    if google_bundle_status is None:
        google_bundle_status = expected_status
    if google_bundle_status != expected_status:
        raise RemoteGuestError(
            f"distribution mode {distribution_mode} requires google_bundle_status={expected_status}"
        )
    return r'''#!/usr/bin/env python3
from __future__ import annotations
import hashlib, json, os, re, stat, sys
from pathlib import Path

EXPECTED_DISTRIBUTION_MODE = __MEOMEOPLAYER_DISTRIBUTION_MODE__
EXPECTED_GOOGLE_BUNDLE_STATUS = __MEOMEOPLAYER_GOOGLE_BUNDLE_STATUS__
SOURCE_ROOTS = ("source/GuestOS", "source/GuestTools", "source/Scripts/build-android-guest.sh",
         "source/Scripts/patch-guest-safety-center.py",
         "source/Scripts/patch-guest-permission-dialog.py",
         "source/Scripts/validate-meomeo-gms-bundle.py", "source/Scripts/validate-meomeo-app-resources.py",
         "source/Scripts/validate-default-wallpaper.py",
         "source/Scripts/inspect-apk-lineage.java")

def collect(path: Path, arc: str, root: Path) -> list[dict]:
    info = path.lstat(); mode = stat.S_IMODE(info.st_mode)
    if os.path.islink(path):
        target = os.readlink(path)
        if os.path.isabs(target) or not (path.parent / target).resolve(strict=False).is_relative_to(root.resolve()):
            raise RuntimeError(f"escaping symlink: {path}")
        if not os.path.lexists((path.parent / target).resolve(strict=False)):
            raise RuntimeError(f"missing symlink target: {path}")
        raw = target.encode()
        return [{"path":arc,"kind":"symlink","mode":mode,"size":len(raw),"sha256":hashlib.sha256(raw).hexdigest(),"target":target}]
    if stat.S_ISREG(info.st_mode):
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            while block := stream.read(1024 * 1024): digest.update(block)
        return [{"path":arc,"kind":"regular","mode":mode,"size":info.st_size,"sha256":digest.hexdigest()}]
    if stat.S_ISDIR(info.st_mode):
        rows = [{"path":arc,"kind":"directory","mode":mode}]
        for child in sorted(path.iterdir(), key=lambda item: item.name): rows.extend(collect(child, arc + "/" + child.name, root))
        return rows
    raise RuntimeError(f"unsupported special file: {path}")

def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while block := stream.read(1024 * 1024): digest.update(block)
    return digest.hexdigest()

def verify_reused_inputs(run: Path, expected: dict) -> int:
    """Verify each file copied from the prior remote run against the frozen inventory.

    The full tree comparison below already covers the reused files.  This
    explicit check keeps the provenance boundary visible and makes a reuse
    request fail closed if its copy receipt is incomplete or points outside
    the frozen Google-bundle records.
    """
    receipt_path = run / "provenance/google-bundle-reuse.json"
    if not receipt_path.exists():
        return 0
    if receipt_path.is_symlink() or not receipt_path.is_file():
        raise RuntimeError("Google-bundle reuse receipt is not a regular file")
    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    if not isinstance(receipt, dict) or receipt.get("schema") != "meomeoplayer.google-bundle-reuse.v1":
        raise RuntimeError("invalid Google-bundle reuse receipt")
    previous = receipt.get("source_run_id")
    if not isinstance(previous, str) or not re.fullmatch(
            r"[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}", previous):
        raise RuntimeError("Google-bundle reuse receipt has an unsafe source run id")
    expected_rows = {
        row["path"]: row for row in expected.get("records", [])
        if isinstance(row, dict) and isinstance(row.get("path"), str)
        and row["path"].startswith("inputs/google-bundle/")
        and row.get("kind") == "regular"
    }
    copied = receipt.get("files")
    if not isinstance(copied, list) or not copied:
        raise RuntimeError("Google-bundle reuse receipt has no copied files")
    seen: set[str] = set()
    for item in copied:
        if not isinstance(item, dict):
            raise RuntimeError("invalid Google-bundle reuse receipt entry")
        relative = item.get("path")
        if not isinstance(relative, str) or relative not in expected_rows or relative in seen:
            raise RuntimeError("Google-bundle reuse receipt contains an unexpected or duplicate file")
        seen.add(relative)
        expected_row = expected_rows[relative]
        target = run / relative
        if target.is_symlink() or not target.is_file():
            raise RuntimeError(f"reused Google-bundle file is missing or not regular: {relative}")
        actual = sha256_file(target)
        if actual != expected_row.get("sha256") or actual != item.get("sha256"):
            raise RuntimeError(f"reused Google-bundle file hash mismatch: {relative}")
    if seen != set(expected_rows):
        raise RuntimeError("Google-bundle reuse receipt does not cover every frozen regular input")
    return len(seen)

def main() -> int:
    run = Path(sys.argv[1]).resolve(); report = Path(sys.argv[2]).resolve()
    expected = json.loads((run / "provenance/source-inventory.json").read_text(encoding="utf-8"))
    if expected.get("distribution_mode") != EXPECTED_DISTRIBUTION_MODE:
        raise RuntimeError("remote inventory distribution mode differs from the frozen launcher contract")
    if expected.get("google_bundle_status") != EXPECTED_GOOGLE_BUNDLE_STATUS:
        raise RuntimeError("remote inventory Google-bundle status differs from the frozen launcher contract")
    if EXPECTED_DISTRIBUTION_MODE == "google":
        roots = SOURCE_ROOTS + ("inputs/google-bundle",)
        expected_inputs = ["google-bundle"]
    else:
        roots = SOURCE_ROOTS
        expected_inputs = []
        reuse_receipt = run / "provenance/google-bundle-reuse.json"
        if reuse_receipt.exists() or reuse_receipt.is_symlink():
            raise RuntimeError("Google-bundle reuse receipt is forbidden for a Google-free distribution")
    reused_count = verify_reused_inputs(run, expected)
    rows: list[dict] = []
    for relative in roots:
        path = run / relative
        if not path.exists() and not path.is_symlink(): raise RuntimeError(f"missing staged path: {relative}")
        rows.extend(collect(path, relative, run))
    if sorted(item.name for item in (run / "source").iterdir()) != ["GuestOS", "GuestTools", "Scripts"]:
        raise RuntimeError("unexpected source top-level entry")
    if sorted(item.name for item in (run / "source/Scripts").iterdir()) != ["build-android-guest.sh", "inspect-apk-lineage.java", "patch-guest-permission-dialog.py", "patch-guest-safety-center.py", "validate-default-wallpaper.py", "validate-meomeo-app-resources.py", "validate-meomeo-gms-bundle.py"]:
        raise RuntimeError("unexpected source/Scripts entry")
    if sorted(item.name for item in (run / "inputs").iterdir()) != expected_inputs:
        raise RuntimeError("unexpected inputs entry")
    rows.sort(key=lambda item: item["path"])
    payload = {"schema": expected["schema"],
               "distribution_mode": expected["distribution_mode"],
               "google_bundle_status": expected["google_bundle_status"],
               "records": rows}
    canonical = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
    digest = hashlib.sha256(canonical).hexdigest()
    expected_payload = {key: value for key, value in expected.items() if key != "inventory_sha256"}
    if payload != expected_payload or digest != expected.get("inventory_sha256"):
        raise RuntimeError("remote staged inventory differs from local inventory")
    result = {"schema":"meomeoplayer.remote-guest-source-verification.v1","status":"passed",
              "inventory_sha256":digest,"entry_count":len(rows),
              "reused_google_bundle_file_count":reused_count,
              "reused_google_bundle_files_verified":reused_count > 0}
    report.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = report.with_name(report.name + ".tmp"); tmp.write_text(json.dumps(result, indent=2, sort_keys=True)+"\n", encoding="utf-8"); os.replace(tmp, report)
    print(json.dumps(result, sort_keys=True)); return 0

if __name__ == "__main__":
    try: raise SystemExit(main())
    except Exception as error:
        print(f"verify-source: error: {error}", file=sys.stderr); raise SystemExit(2)
'''.replace("__MEOMEOPLAYER_DISTRIBUTION_MODE__", json.dumps(distribution_mode)).replace(
    "__MEOMEOPLAYER_GOOGLE_BUNDLE_STATUS__", json.dumps(google_bundle_status)
)


def render_builder(paths: Paths, jobs: int, min_ram: int, min_free: int,
                   no_sync: bool = False, distribution_mode: str = "google") -> str:
    if distribution_mode not in DISTRIBUTION_MODES:
        raise RemoteGuestError(f"unsupported distribution mode: {distribution_mode}")
    command = ["bash", rjoin(paths.source, "Scripts", "build-android-guest.sh"), "--aosp-root", paths.aosp,
               "--jobs", str(jobs), "--min-ram-gib", str(min_ram), "--min-free-gib", str(min_free)]
    if no_sync:
        command.append("--no-sync")
    if distribution_mode == "google":
        command.extend(["--gms-bundle", paths.google])
    else:
        command.append("--" + distribution_mode)
    return textwrap.dedent(f'''#!/usr/bin/env python3
from __future__ import annotations
import json, os, subprocess, sys, time
from pathlib import Path
RUN_ID={json.dumps(paths.run_id)}; RUN=Path({json.dumps(paths.run)})
STATUS=Path({json.dumps(paths.status)}); PID=Path({json.dumps(paths.pid)}); LOCK=Path({json.dumps(paths.lock)})
VERIFY=Path({json.dumps(paths.verifier)}); BUILD={json.dumps(command)}

def update(state, code=None, detail=""):
    record=json.loads(STATUS.read_text(encoding="utf-8")) if STATUS.exists() else {{}}
    history=list(record.get("history", [])); history.append({{"state":state,"at":time.time(),"detail":detail}})
    record.update({{"schema":"meomeoplayer.remote-guest-build.v1","run_id":RUN_ID,"state":state,
                   "attempt":record.get("attempt", 0),"pid":os.getpid(),"exit_code":code,
                   "detail":detail,"history":history[-20:]}})
    tmp=STATUS.with_name(STATUS.name+".tmp"); tmp.write_text(json.dumps(record, indent=2, sort_keys=True)+"\\n", encoding="utf-8"); os.replace(tmp, STATUS)

def release():
    try: owner=(LOCK/"run-id").read_text(encoding="utf-8").strip()
    except OSError: return
    if owner == RUN_ID:
        try: (LOCK/"run-id").unlink(); LOCK.rmdir()
        except OSError: pass

def main():
    record=json.loads(STATUS.read_text(encoding="utf-8")); record["attempt"]=int(record.get("attempt",0))+1
    tmp=STATUS.with_name(STATUS.name+".tmp"); tmp.write_text(json.dumps(record, indent=2, sort_keys=True)+"\\n", encoding="utf-8"); os.replace(tmp, STATUS)
    update("running", detail="remote source verification is starting")
    report=RUN/"provenance"/f"source-verification-{{record['attempt']}}.json"
    verified=subprocess.run([sys.executable, str(VERIFY), str(RUN), str(report)], cwd=str(RUN), check=False)
    if verified.returncode != 0:
        update("failed", verified.returncode, "remote source inventory verification failed"); return verified.returncode
    try: LOCK.mkdir(mode=0o700); (LOCK/"run-id").write_text(RUN_ID+"\\n", encoding="utf-8")
    except FileExistsError:
        update("failed", 75, "another build owns the persistent AOSP root"); return 75
    except OSError as error:
        update("failed", 1, "could not acquire the persistent AOSP lock: "+str(error)[:800]); return 1
    try:
        update("building", detail="source inventory verified; AOSP build started")
        result=subprocess.run(BUILD, cwd=str(RUN), check=False)
        if result.returncode == 0:
            update("succeeded_build_not_boot_verified", 0, "AOSP output produced; guest boot/root/Store/Play Integrity remain unverified")
        else: update("failed", result.returncode, "AOSP guest build exited non-zero")
        return result.returncode
    except Exception as error:
        update("failed", 1, "remote launcher exception: "+str(error)[:800]); return 1
    finally: release()

raise SystemExit(main())
''')


def add_tar_path(archive: tarfile.TarFile, source: Path, arc: str) -> None:
    info = archive.gettarinfo(str(source), arcname=arc)
    info.uid = info.gid = 0; info.uname = info.gname = ""; info.mtime = 0
    if info.isreg():
        with source.open("rb") as stream: archive.addfile(info, stream)
    else:
        archive.addfile(info)
        if info.isdir():
            for child in sorted(source.iterdir(), key=lambda item: item.name): add_tar_path(archive, child, arc + "/" + child.name)


def add_tar_bytes(archive: tarfile.TarFile, data: bytes, arc: str, mode: int = 0o600) -> None:
    info=tarfile.TarInfo(arc); info.size=len(data); info.mode=mode; info.uid=info.gid=0; info.mtime=0
    archive.addfile(info, io.BytesIO(data))


def write_stage_tar(stream: Any, plan: Plan) -> None:
    if plan.inventory is None:
        raise RemoteGuestError("new run is missing source inventory")
    if plan.distribution_mode == "google" and plan.bundle is None:
        raise RemoteGuestError("Google distribution is missing its bundle")
    if plan.distribution_mode != "google" and plan.bundle is not None:
        raise RemoteGuestError("Google bundle must not be staged for a Google-free distribution")
    with tarfile.open(fileobj=stream, mode="w|", format=tarfile.PAX_FORMAT) as archive:
        for arc, source in TREES: add_tar_path(archive, source, arc)
        for arc, source in FILES: add_tar_path(archive, source, arc)
        # A reuse request keeps the frozen inventory and local bundle as the
        # source of truth, but avoids sending the large APK payload.  The
        # remote copy step reconstructs the exact inventory entries from the
        # explicitly named prior run before the normal verifier executes.
        if plan.distribution_mode == "google" and plan.reuse_gms_from_run is None:
            add_tar_path(archive, plan.bundle, "inputs/google-bundle")
        inventory = dict(plan.inventory.payload); inventory["inventory_sha256"] = plan.inventory.sha256
        add_tar_bytes(archive, json.dumps(inventory, indent=2, sort_keys=True).encode()+b"\n", "provenance/source-inventory.json")
        add_tar_bytes(archive, render_verifier(plan.distribution_mode, plan.google_bundle_status).encode(), "provenance/verify-source.py", 0o700)
        add_tar_bytes(archive, render_builder(plan.paths, plan.jobs, plan.min_ram, plan.min_free,
                                              plan.no_sync, plan.distribution_mode).encode(), "provenance/remote-build.py", 0o700)


def reuse_gms(plan: Plan) -> dict[str, Any]:
    if plan.reuse_gms_from_run is None:
        raise RemoteGuestError("Google-bundle reuse was requested without a source run")
    result = ssh(
        plan,
        ["python3", "-", plan.paths.remote_root, plan.paths.run, plan.reuse_gms_from_run],
        REMOTE_REUSE_GMS.encode(),
        timeout=600,
    )
    return parse_json(result, "remote Google-bundle reuse")


def parse_json(result: Result, label: str) -> dict[str, Any]:
    if result.code != 0: raise RemoteGuestError(f"{label} failed with exit {result.code}:\n{bounded(result.stdout)}{bounded(result.stderr)}")
    try: value=json.loads(result.stdout.strip())
    except json.JSONDecodeError as error: raise RemoteGuestError(f"{label} returned invalid JSON: {bounded(result.stdout)}") from error
    if not isinstance(value, dict): raise RemoteGuestError(f"{label} returned non-object JSON")
    return value


def preflight(plan: Plan) -> dict[str, Any]:
    return parse_json(ssh(plan, ["python3", "-", plan.paths.remote_root, str(plan.min_ram), str(plan.min_free)], REMOTE_PREFLIGHT.encode()), "remote preflight")


def prepare(plan: Plan) -> None:
    if plan.inventory is None:
        raise RemoteGuestError("new run is missing source inventory")
    value = parse_json(ssh(plan, ["python3", "-", plan.paths.remote_root, plan.paths.run, plan.paths.status,
                                  plan.paths.run_id, plan.paths.aosp, plan.inventory.sha256,
                                  plan.distribution_mode, plan.google_bundle_status], REMOTE_PREPARE.encode()), "remote run preparation")
    if value.get("status") != "prepared": raise RemoteGuestError(f"unexpected preparation result: {value}")


def transfer(plan: Plan) -> None:
    command=ssh_argv(plan.alias, plan.identity_file, ["tar", "-xpf", "-", "--no-same-owner", "-C", plan.paths.run], plan.known_hosts_file)
    process=subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True, shell=False)

    def detach_stdin() -> None:
        # Popen.communicate() flushes self.stdin when it is non-None, even
        # when the stream was explicitly closed after streaming the tar.  A
        # closed file then raises ValueError ("flush of closed file") on
        # Python 3.14.  Detach the closed handle before every communicate()
        # path, including failures while writing the archive.
        stream = process.stdin
        process.stdin = None
        if stream is not None:
            try:
                stream.close()
            except (OSError, ValueError):
                pass

    try:
        assert process.stdin is not None
        write_stage_tar(process.stdin, plan)
        detach_stdin()
        stdout, stderr=process.communicate(timeout=1_800)
    except (BrokenPipeError, OSError, tarfile.TarError) as error:
        try: os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError: pass
        detach_stdin()
        process.communicate(timeout=5); raise RemoteGuestError(f"source transfer failed: {error}") from error
    except subprocess.TimeoutExpired as error:
        try: os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError: pass
        try: stdout, stderr=process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            try: os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            stdout, stderr=process.communicate()
        raise RemoteGuestError(f"source transfer timed out after 1800s: {bounded(stderr)}") from error
    if process.returncode != 0: raise RemoteGuestError(f"source transfer failed with exit {process.returncode}:\n{bounded(stdout)}{bounded(stderr)}")

REMOTE_LAUNCH = r'''import json, os, subprocess, sys
from pathlib import Path
run=Path(sys.argv[1]); status_path=run/"status.json"; status=json.loads(status_path.read_text(encoding="utf-8")); state=status.get("state")
if state == "succeeded_build_not_boot_verified": print(json.dumps({"status":"already_complete","state":state})); raise SystemExit(0)
if state in {"running", "building"}:
    pid=status.get("pid"); alive=False
    try:
        if isinstance(pid, int): os.kill(pid, 0); alive=True
    except (OSError, TypeError): pass
    if alive: print(json.dumps({"status":"already_running","pid":pid,"state":state})); raise SystemExit(0)
wrapper=run/"provenance/remote-build.py"; log=run/"build.log"; pid_path=run/"build.pid"
if not wrapper.is_file() or wrapper.is_symlink(): raise SystemExit("remote build wrapper is missing")
with log.open("ab") as stream:
    stream.write(b"\n--- MeoMeoPlayer remote guest build attempt ---\n")
    process=subprocess.Popen([sys.executable,str(wrapper)], cwd=str(run), stdin=subprocess.DEVNULL, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
pid_path.write_text(str(process.pid)+"\n", encoding="ascii")
print(json.dumps({"status":"launched","pid":process.pid,"run":str(run)}))
'''


def mark_failure(plan: Plan, detail: str) -> None:
    try:
        ssh(plan, ["python3", "-", plan.paths.status, detail[:800]], REMOTE_MARK_FAILURE.encode(), timeout=60)
    except Exception:
        pass


def launch(plan: Plan) -> dict[str, Any]:
    return parse_json(ssh(plan, ["python3", "-", plan.paths.run], REMOTE_LAUNCH.encode(), timeout=60), "remote build launch")


def status(plan: Plan) -> dict[str, Any]:
    return parse_json(ssh(plan, ["python3", "-", plan.paths.run], REMOTE_STATUS.encode(), timeout=60), "remote status")


def watch(plan: Plan, seconds: int, poll_seconds: int) -> dict[str, Any]:
    deadline=time.monotonic()+seconds; last=None; latest: dict[str, Any]={}
    while True:
        latest=status(plan); value=latest.get("status", {}); state=value.get("state") if isinstance(value, dict) else None
        if state != last:
            print(json.dumps({"state":state,"status":value}, sort_keys=True)); last=state
        if state in {"succeeded_build_not_boot_verified", "failed"} or time.monotonic() >= deadline: return latest
        time.sleep(min(poll_seconds, max(0.1, deadline-time.monotonic())))


def make_plan(args: argparse.Namespace) -> Plan:
    alias=validate_alias(args.host_ssh_alias); remote_root=validate_remote_root(args.remote_root)
    if args.jobs < 1 or args.jobs > 128: raise RemoteGuestError("--jobs must be between 1 and 128")
    if args.min_ram_gib < 1 or args.min_free_gib < 1: raise RemoteGuestError("resource floors must be positive")
    if args.watch_seconds < 0 or args.watch_seconds > MAX_WATCH_SECONDS: raise RemoteGuestError(f"--watch-seconds must be 0..{MAX_WATCH_SECONDS}")
    if args.poll_seconds < 1 or args.poll_seconds > 60: raise RemoteGuestError("--poll-seconds must be between 1 and 60")
    if args.resume and args.status: raise RemoteGuestError("--resume and --status are mutually exclusive")
    if (args.resume or args.status) and args.run_id: raise RemoteGuestError("--run-id cannot be combined with --resume/--status")
    requested_mode = "aosp-only" if getattr(args, "aosp_only", False) else (
        "development-without-google" if getattr(args, "development_without_google", False) else "google"
    )
    if (args.resume or args.status) and requested_mode != "google":
        raise RemoteGuestError("distribution mode flags are only valid for a new guest build; resume/status uses the frozen remote run")
    if args.reuse_gms_from_run and (args.resume or args.status):
        raise RemoteGuestError("--reuse-gms-from-run is only valid for a new guest build")
    if args.no_sync and (args.resume or args.status):
        raise RemoteGuestError("--no-sync is only valid for a new guest build")
    run_id=validate_uuid(args.resume or args.status or args.run_id) if (args.resume or args.status or args.run_id) else str(uuid.uuid4())
    reuse_gms_from_run = validate_uuid(args.reuse_gms_from_run) if args.reuse_gms_from_run else None
    if reuse_gms_from_run == run_id:
        raise RemoteGuestError("--reuse-gms-from-run cannot name the new run itself")
    bundle: Path | None = None
    inventory: Record | None = None
    if not args.resume and not args.status:
        if requested_mode == "google":
            if not args.gms_bundle: raise RemoteGuestError("--gms-bundle is required for a Google-enabled new guest build")
            bundle=Path(args.gms_bundle).expanduser()
            if not bundle.is_absolute(): raise RemoteGuestError("--gms-bundle must be an absolute path")
            validate_bundle(bundle)
        elif args.gms_bundle:
            raise RemoteGuestError("--gms-bundle cannot be combined with a Google-free distribution mode")
        if requested_mode != "google" and args.reuse_gms_from_run:
            raise RemoteGuestError("--reuse-gms-from-run is only valid for the Google distribution mode")
        inventory=make_inventory(bundle, requested_mode, DISTRIBUTION_MODES[requested_mode])
    identity: str | None = None
    if args.identity_file:
        identity=Path(args.identity_file).expanduser().as_posix()
        identity_path=Path(identity)
        if not identity_path.is_absolute() or identity_path.is_symlink() or not identity_path.is_file():
            raise RemoteGuestError("--identity-file must be an existing non-symlink file")
    known_hosts: str | None = None
    if args.ssh_known_hosts_file:
        known_hosts = validate_known_hosts_file(args.ssh_known_hosts_file)
    return Plan(alias, identity, known_hosts, paths_for(remote_root, run_id), args.jobs, args.min_ram_gib,
                args.min_free_gib, bundle, inventory, reuse_gms_from_run, args.no_sync,
                requested_mode, DISTRIBUTION_MODES[requested_mode])


def plan_json(plan: Plan, mode: str) -> dict[str, Any]:
    return {
        "schema":"meomeoplayer.remote-guest-build-plan.v1", "mode":mode, "execute_required":True,
        "host_ssh_alias":plan.alias, "identity_file":plan.identity_file,
        "ssh_known_hosts_file":plan.known_hosts_file, "remote_root":plan.paths.remote_root,
        "run_id":plan.paths.run_id, "run_root":plan.paths.run, "aosp_root":plan.paths.aosp,
        "jobs":plan.jobs, "min_ram_gib":plan.min_ram, "min_free_gib":plan.min_free,
        "source_inventory_sha256":plan.inventory.sha256 if plan.inventory else None,
        "source_inventory_entries":len(plan.inventory.payload["records"]) if plan.inventory else None,
        "distribution_mode":plan.distribution_mode,
        "google_bundle_status":plan.google_bundle_status,
        "google_bundle":str(plan.bundle) if plan.bundle else None,
        "reuse_gms_from_run":plan.reuse_gms_from_run,
        "no_sync":plan.no_sync,
        "operations":[
            "read-only SSH preflight with BatchMode=yes, StrictHostKeyChecking=yes and ConnectTimeout=5",
            "create one new 0700 UUID run root without overwrite",
            "transfer only GuestOS, GuestTools and the selected guest build/validation helpers",
            "transfer the exact operator-provided Google bundle" if plan.distribution_mode == "google" and plan.reuse_gms_from_run is None else (
                "copy only hash-verified regular Google-bundle entries from the explicit prior run when reuse is selected" if plan.distribution_mode == "google" else
                "do not stage, reuse or implicitly discover any Google bundle for this Google-free distribution"
            ),
            "verify the deterministic inventory hash on the remote before invoking AOSP",
            ("run build-android-guest.sh against persistent remote-root/aosp-android-16 with --no-sync" if plan.no_sync else "run build-android-guest.sh against persistent remote-root/aosp-android-16") +
            f" in explicit {plan.distribution_mode} mode",
            "retain remote build.log, build.pid, status.json and provenance for status/resume",
        ],
        "safety":{"automatic_install":False,"sudo":False,"destructive_cleanup":False,"sdk_or_avd_staged":False,"userdata_staged":False,
                  "google_bundle_staged":plan.distribution_mode == "google"},
    }


def execute_new(plan: Plan, args: argparse.Namespace) -> dict[str, Any]:
    check=preflight(plan)
    if check.get("status") != "passed": raise RemoteGuestError(f"remote preflight did not pass: {check}")
    # ``prepare`` is the ownership boundary for a new run.  It refuses to
    # overwrite an existing UUID directory, so a duplicate invocation must
    # leave that run's status/provenance untouched.  Only mark a run failed
    # after this invocation has successfully created its own run root.
    prepared = False
    try:
        prepare(plan)
        prepared = True
        transfer(plan)
        reused = None
        if plan.reuse_gms_from_run is not None:
            reused = reuse_gms(plan)
        verified=parse_json(ssh(plan, ["python3", plan.paths.verifier, plan.paths.run, rjoin(plan.paths.provenance,"source-verification-staged.json")], timeout=300), "remote source inventory verification")
        if verified.get("status") != "passed": raise RemoteGuestError(f"source verification did not pass: {verified}")
        started=launch(plan)
    except Exception as error:
        if prepared:
            mark_failure(plan, str(error))
        raise
    result={"preflight":check,"verification":verified,"launch":started}
    if reused is not None:
        result["google_bundle_reuse"] = reused
    if args.watch_seconds: result["watch"]=watch(plan,args.watch_seconds,args.poll_seconds)
    return result


def execute_resume(plan: Plan, args: argparse.Namespace) -> dict[str, Any]:
    check=preflight(plan)
    if check.get("status") != "passed": raise RemoteGuestError(f"remote preflight did not pass: {check}")
    before=status(plan); record=before.get("status", {})
    if not isinstance(record,dict) or record.get("run_id") != plan.paths.run_id: raise RemoteGuestError("remote status does not identify requested run")
    started=launch(plan); result={"preflight":check,"before":before,"launch":started}
    if args.watch_seconds: result["watch"]=watch(plan,args.watch_seconds,args.poll_seconds)
    return result


def build_parser() -> argparse.ArgumentParser:
    parser=argparse.ArgumentParser(description="Review or execute a bounded remote Linux AOSP guest build; default is dry-run.")
    parser.add_argument("--host-ssh-alias", required=True, help="explicit SSH config alias or user@host")
    parser.add_argument("--identity-file", help="optional local SSH private-key path; it is passed only to ssh")
    parser.add_argument("--ssh-known-hosts-file", help="optional existing local known_hosts file used for every SSH invocation")
    parser.add_argument("--remote-root", required=True, help="existing absolute remote directory with AOSP headroom")
    parser.add_argument("--gms-bundle", help="absolute operator-provided Google bundle directory for a new run")
    distribution=parser.add_mutually_exclusive_group()
    distribution.add_argument("--aosp-only", action="store_true",
                              help="build an installable Google-free AOSP distribution; no Google input is staged")
    distribution.add_argument("--development-without-google", action="store_true",
                              help="build the explicit root-only engineering image; it is not an installable distribution")
    parser.add_argument("--jobs", type=int, default=DEFAULT_JOBS)
    parser.add_argument("--min-ram-gib", type=int, default=DEFAULT_MIN_RAM_GIB)
    parser.add_argument("--min-free-gib", type=int, default=DEFAULT_MIN_FREE_GIB)
    parser.add_argument("--run-id", help="lower-case UUID for a new run")
    parser.add_argument("--reuse-gms-from-run", metavar="RUN_ID", help="for a new --execute run, copy the exact Google bundle from this prior owned run instead of uploading its bytes")
    parser.add_argument("--no-sync", action="store_true", help="for a new run, require the existing pinned AOSP checkout and skip repo sync")
    parser.add_argument("--resume", metavar="RUN_ID", help="resume an existing staged/failed owned run")
    parser.add_argument("--status", metavar="RUN_ID", help="read an existing status and bounded log tail")
    parser.add_argument("--watch-seconds", type=int, default=0)
    parser.add_argument("--poll-seconds", type=int, default=5)
    execution=parser.add_mutually_exclusive_group(); execution.add_argument("--execute", action="store_true", help="allow SSH and build launch"); execution.add_argument("--dry-run", action="store_true", help="print plan without SSH (default)")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args=build_parser().parse_args(argv)
    try:
        if args.status and not args.execute:
            plan=make_plan(args); print(json.dumps(plan_json(plan,"dry-run-status"), indent=2, sort_keys=True)); return 0
        plan=make_plan(args)
        if not args.execute:
            print(json.dumps(plan_json(plan,"dry-run"), indent=2, sort_keys=True)); return 0
        if args.status:
            print(json.dumps(status(plan), indent=2, sort_keys=True)); return 0
        result=execute_resume(plan,args) if args.resume else execute_new(plan,args)
        print(json.dumps(result, indent=2, sort_keys=True)); return 0
    except (RemoteGuestError, OSError, ValueError) as error:
        print(f"run-android-guest-remote: error: {error}", file=sys.stderr); return 2


if __name__ == "__main__": raise SystemExit(main())
