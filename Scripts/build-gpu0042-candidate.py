#!/usr/bin/env python3
"""Plan and build the isolated GPU0042 gfxstream candidate.

This driver is deliberately separate from ``build-android-engine.sh``.  It
uses the accepted GPU0041 archive as an auditable baseline, materialises an
isolated gfxstream source overlay, applies the hash-pinned GPU0042 patch, and
then compiles or reuses exactly the translation units justified by the
baseline dependency graph.  The shared Android Engine checkout and the
accepted GPU0041 artifacts are never modified.

The default operation is a read-only plan.  Compilation, archive creation and
relinking require the explicit ``--build`` flag.  The resulting dylib is a
candidate artifact only; installing it, starting a VM, using ADB, and runtime
validation are separate steps.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Iterable


BASELINE_GFXSTREAM_COMMIT = "04d0287b04f72d908c621a919fa2ea5c563b1a66"
PATCH_SHA256 = "ed1b0b3ea43de0ae14f83a1010ec69e173a8f0c4df3decf127affae8479c2359"
PROJECT = Path("hardware/google/gfxstream")
PATCH_RELATIVE = Path(
    "NativeRuntime/AndroidEngine/patches/new0042-iosurface-request-current.patch"
)
PROVENANCE_RELATIVE = Path(
    "NativeRuntime/AndroidEngine/patches/new0042-iosurface-request-current.provenance.json"
)
BASELINE_CANDIDATE_NAME = "new0041-guest-gpu-model-20261023"
DEFAULT_ENGINE_ROOT = (
    Path.home() / "Library/Developer/MeoMeoPlayer/AndroidEngine"
)
DEFAULT_CANDIDATE_NAME = "new0042-iosurface-request-current-20261025"
DEFAULT_PREIMAGE_ROOT = Path("/private/tmp/meomeo-gpu0042-base-1792865887")
EXPECTED_MEMBER_COUNT = 23
EXPECTED_AFFECTED_COUNT = 14
HEX64 = re.compile(r"^[0-9a-f]{64}$")
SCHEMA_PLAN = "meomeoplayer.android-engine.gpu0042-candidate-plan.v1"
SCHEMA_RECEIPT = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
SCHEMA_SUPPORT_ARCHIVE = (
    "meomeoplayer.android-engine.gpu0042-support-archive-manifest.v2"
)
CODESIGN_TOOL = Path("/usr/bin/codesign")
OTOOL_TOOL = Path("/usr/bin/otool")
NM_TOOL = Path("/usr/bin/nm")

EXPECTED_AFFECTED_MEMBERS = {
    "channel_stream.cpp.o",
    "color_buffer.cpp.o",
    "frame_buffer.cpp.o",
    "meomeo_iosurface_capture.cpp.o",
    "meomeo_surface_transport.c.o",
    "render_channel_impl.cpp.o",
    "render_control.cpp.o",
    "render_lib_impl.cpp.o",
    "render_thread.cpp.o",
    "render_thread_info.cpp.o",
    "render_window.cpp.o",
    "renderer_impl.cpp.o",
    "virtio_gpu_frontend.cpp.o",
    "virtio_gpu_resource.cpp.o",
}

# These are the two linker inputs that were deliberately removed when the
# historical candidate-only build material was reclaimed.  They are kept as
# immutable, reviewable facts here so a support recipe can never silently
# turn into a general linker-input substitution mechanism.
HISTORICAL_SUPPORT_ARCHIVES: dict[str, dict[str, Any]] = {
    "gl_server": {
        "historical_path": (
            "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/"
            "candidates/new0021-gpu-compose-blit-diagnostics-20261022/build/"
            "libgfxstream-gl-server.a"
        ),
        "historical_sha256": (
            "441b2321bbfb21e200ca49b61a488e7e7a4a85166de2a9dbb16b23e103c673dd"
        ),
        "historical_size_bytes": 11495968,
        "receipt_schema": "meomeoplayer.gfxstream-gl-server-fresh-rebuild.v1",
        "receipt_status": "fresh-rebuild-verified",
    },
    "gles_v2": {
        "historical_path": (
            "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/"
            "candidates/new0029-final-gl-error-probe-20261022/build/archives/"
            "libGLES_V2_translator_static.a"
        ),
        "historical_sha256": (
            "4b98891595fc771a9fbba92bf1d240eae32a8eca24ac35a6356633597c008075"
        ),
        "historical_size_bytes": 12756768,
        "receipt_schema": "meomeoplayer.gpu0042.gles2-rebuild.v1",
        "receipt_status": "built_fresh_gpu0042_candidate_validated",
    },
}
SUPPORT_ARCHIVE_ROLES = tuple(HISTORICAL_SUPPORT_ARCHIVES)


class CandidateBuildError(RuntimeError):
    """The candidate contract or isolated build inputs are invalid."""


def canonical_sha256(value: Any) -> str:
    """Hash a JSON-compatible contract without platform-dependent formatting."""
    encoded = json.dumps(value, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def regular(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise CandidateBuildError(
            f"{label} must be a non-symlink regular file: {path}"
        )


def sha256_file(path: Path, label: str = "file") -> str:
    regular(path, label)
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def lexists(path: Path) -> bool:
    return os.path.lexists(path)


def ensure_hex(value: Any, label: str) -> str:
    if not isinstance(value, str) or not HEX64.fullmatch(value):
        raise CandidateBuildError(f"{label} is not a SHA-256 digest")
    return value


def json_read_any(path: Path, label: str) -> Any:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise CandidateBuildError(f"could not read {label}: {path}") from exc
    return value


def json_read(path: Path, label: str) -> dict[str, Any]:
    value = json_read_any(path, label)
    if not isinstance(value, dict):
        raise CandidateBuildError(f"{label} is not a JSON object: {path}")
    return value


def run_capture(argv: list[str], *, cwd: Path | None = None) -> str:
    result = subprocess.run(
        argv,
        cwd=cwd,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise CandidateBuildError(
            f"command failed ({result.returncode}): {shlex.join(argv)}\n{detail}"
        )
    return result.stdout


def run_capture_with_environment(
    argv: list[str], *, cwd: Path | None = None, environment: dict[str, str] | None = None
) -> str:
    """Run a read-only probe while making its environment explicit."""
    result = subprocess.run(
        argv,
        cwd=cwd,
        env=environment,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise CandidateBuildError(
            f"command failed ({result.returncode}): {shlex.join(argv)}\n{detail}"
        )
    return result.stdout


def run_capture_combined(argv: list[str], *, cwd: Path | None = None) -> str:
    """Capture tools that deliberately write their diagnostic to stderr.

    Apple's ``codesign -d`` emits the inspection record on stderr even when it
    succeeds.  Keeping this separate from ``run_capture`` avoids changing the
    established stdout contract for compiler/linker commands.
    """
    result = subprocess.run(
        argv,
        cwd=cwd,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    if result.returncode != 0:
        raise CandidateBuildError(
            f"command failed ({result.returncode}): {shlex.join(argv)}\n{(result.stdout or '').strip()}"
        )
    return result.stdout


def parse_codesign_details(output: str) -> dict[str, Any]:
    """Parse the stable fields emitted by ``codesign -d --verbose=4``."""
    details: dict[str, Any] = {}
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("CodeDirectory "):
            match = re.search(
                r"CodeDirectory v=(?P<version>\S+) size=(?P<size>\d+) "
                r"flags=(?P<flags>\S+).*?hashes=(?P<hashes>\S+) "
                r"location=(?P<location>\S+)",
                line,
            )
            if match:
                details["CodeDirectory v"] = match.group("version")
                details["CodeDirectory size"] = int(match.group("size"))
                details["CodeDirectory flags"] = match.group("flags")
                details["CodeDirectory hashes"] = match.group("hashes")
                details["CodeDirectory location"] = match.group("location")
            continue
        if line.startswith("CandidateCDHashFull "):
            key, value = line.split("=", 1)
            details["CandidateCDHashFull"] = value.strip().lower()
            details["CandidateCDHashFullAlgorithm"] = key.split()[-1]
            continue
        if line.startswith("CandidateCDHash "):
            key, value = line.split("=", 1)
            details["CandidateCDHash"] = value.strip().lower()
            details["CandidateCDHashAlgorithm"] = key.split()[-1]
            continue
        if "=" in line:
            key, value = line.split("=", 1)
            key = key.strip()
            value = value.strip()
            if key == "Hash type":
                hash_match = re.match(r"(?P<algorithm>\S+)\s+size=(?P<size>\d+)$", value)
                if hash_match:
                    details["Hash type"] = hash_match.group("algorithm")
                    details["Hash size"] = hash_match.group("size")
                    continue
            details[key] = value
    for key in ("CodeDirectory v", "CodeDirectory flags", "Hash type", "Hash size", "Page size"):
        if key in details:
            details[key] = str(details[key])
    return details


def parse_macho_load_commands(output: str) -> dict[str, Any]:
    """Extract load-command identity without depending on command numbering."""
    dylib_loads: list[str] = []
    rpaths: list[str] = []
    id_dylib: str | None = None
    code_signature: dict[str, int] | None = None
    active: str | None = None
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if line.startswith("Load command "):
            active = None
            continue
        command_match = re.match(r"cmd (LC_[A-Z0-9_]+)$", line)
        if command_match:
            active = command_match.group(1)
            continue
        if active in {"LC_ID_DYLIB", "LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB"}:
            if line.startswith("name "):
                name = line[5:].split(" (offset", 1)[0].strip()
                if active == "LC_ID_DYLIB":
                    id_dylib = name
                else:
                    dylib_loads.append(name)
                continue
        if active == "LC_RPATH" and line.startswith("path "):
            rpaths.append(line[5:].split(" (offset", 1)[0].strip())
            continue
        if active == "LC_CODE_SIGNATURE":
            data_match = re.match(r"dataoff (\d+)$", line)
            if data_match:
                code_signature = code_signature or {}
                code_signature["dataoff"] = int(data_match.group(1))
                continue
            size_match = re.match(r"datasize (\d+)$", line)
            if size_match:
                code_signature = code_signature or {}
                code_signature["datasize"] = int(size_match.group(1))
    return {
        "id_dylib": id_dylib,
        "dylib_loads": dylib_loads,
        "rpaths": rpaths,
        "code_signature": code_signature,
    }


def nm_exports(path: Path) -> list[str]:
    """Return the externally defined symbols in deterministic order."""
    output = run_capture([str(NM_TOOL), "-gU", str(path)])
    symbols: set[str] = set()
    for line in output.splitlines():
        fields = line.split()
        if fields:
            symbols.add(fields[-1])
    if not symbols:
        raise CandidateBuildError(f"no externally defined symbols found in {path}")
    return sorted(symbols)


def inspect_macho_contract(path: Path) -> dict[str, Any]:
    """Capture the baseline/candidate Mach-O ABI and relocation contract."""
    regular(path, "Mach-O dylib")
    load_commands = parse_macho_load_commands(
        run_capture([str(OTOOL_TOOL), "-l", str(path)])
    )
    signature_output = run_capture_combined(
        [str(CODESIGN_TOOL), "-d", "--verbose=4", str(path)]
    )
    signature = parse_codesign_details(signature_output)
    return {
        "path": str(path),
        "architecture": architecture(path),
        "exports": nm_exports(path),
        "load_commands": load_commands,
        "signature": signature,
    }


def validate_macho_contract(
    path: Path,
    expected: dict[str, Any],
    *,
    verify_signature: bool = True,
) -> dict[str, Any]:
    """Validate the relinked backend against the retained GPU0041 contract."""
    if verify_signature:
        verify = subprocess.run(
            [str(CODESIGN_TOOL), "--verify", "--strict", "--verbose=2", str(path)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if verify.returncode != 0:
            raise CandidateBuildError(
                f"GPU0042 strict code-sign verification failed for {path}: "
                f"{(verify.stderr or verify.stdout).strip()}"
            )
    observed = inspect_macho_contract(path)
    if observed["architecture"] != expected["architecture"]:
        raise CandidateBuildError(
            f"GPU0042 architecture drifted: expected {expected['architecture']}, got {observed['architecture']}"
        )
    if observed["exports"] != expected["exports"]:
        expected_set = set(expected["exports"])
        actual_set = set(observed["exports"])
        raise CandidateBuildError(
            "GPU0042 exported ABI drifted: "
            f"missing={sorted(expected_set - actual_set)!r} "
            f"additional={sorted(actual_set - expected_set)!r}"
        )
    expected_loads = expected["load_commands"]
    loads = observed["load_commands"]
    if loads["id_dylib"] != expected_loads["id_dylib"]:
        raise CandidateBuildError(
            f"GPU0042 LC_ID_DYLIB drifted: expected {expected_loads['id_dylib']!r}, got {loads['id_dylib']!r}"
        )
    if loads["dylib_loads"] != expected_loads["dylib_loads"]:
        raise CandidateBuildError("GPU0042 LC_LOAD_DYLIB set/order drifted from GPU0041")
    if loads["rpaths"] != expected_loads["rpaths"]:
        raise CandidateBuildError("GPU0042 LC_RPATH set/order drifted from GPU0041")
    code_signature = loads.get("code_signature")
    if (
        not isinstance(code_signature, dict)
        or code_signature.get("dataoff", -1) < 0
        or code_signature.get("datasize", 0) <= 0
        or code_signature.get("dataoff", 0) + code_signature.get("datasize", 0)
        > path.stat().st_size
    ):
        raise CandidateBuildError("GPU0042 has no embedded non-empty LC_CODE_SIGNATURE")
    baseline_signature = expected["signature"]
    candidate_signature = observed["signature"]
    if candidate_signature.get("Signature", "").lower() != "adhoc":
        raise CandidateBuildError("GPU0042 must carry an ad-hoc signature")
    for key in (
        "CodeDirectory v",
        "CodeDirectory flags",
        "Hash type",
        "Hash size",
        "Page size",
        "VersionPlatform",
        "VersionMin",
        "VersionSDK",
    ):
        if key in baseline_signature and candidate_signature.get(key) != baseline_signature[key]:
            raise CandidateBuildError(
                f"GPU0042 code-signature contract drifted for {key}: "
                f"expected {baseline_signature[key]!r}, got {candidate_signature.get(key)!r}"
            )
    cdhash = candidate_signature.get("CandidateCDHashFull", "")
    if (
        candidate_signature.get("CandidateCDHashFullAlgorithm") != "sha256"
        or not isinstance(cdhash, str)
        or not HEX64.fullmatch(cdhash)
    ):
        raise CandidateBuildError("GPU0042 signature has no 256-bit CandidateCDHashFull")
    return observed


def run_logged(
    argv: list[str], *, cwd: Path, log: Path
) -> subprocess.CompletedProcess[str]:
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open("a", encoding="utf-8") as stream:
        stream.write(f"$ {shlex.join(argv)}\n")
        stream.flush()
        result = subprocess.run(
            argv,
            cwd=cwd,
            text=True,
            stdout=stream,
            stderr=subprocess.STDOUT,
            check=False,
        )
        stream.write(f"# exit {result.returncode}\n")
    return result


def repo_root() -> Path:
    return Path(__file__).resolve().parents[1]


def parse_patch_paths(patch: Path) -> set[str]:
    regular(patch, "GPU0042 patch")
    lines = patch.read_text(encoding="utf-8").splitlines()
    paths: set[str] = set()
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("--- a/"):
            index += 1
            continue
        if index + 1 >= len(lines) or not lines[index + 1].startswith("+++ b/"):
            raise CandidateBuildError("GPU0042 patch has a malformed file header")
        old = line[6:].split("\t", 1)[0]
        new = lines[index + 1][6:].split("\t", 1)[0]
        if old != new:
            raise CandidateBuildError(
                f"GPU0042 patch changes a path: {old} -> {new}"
            )
        paths.add(old)
        index += 2
    if not paths:
        raise CandidateBuildError("GPU0042 patch has no file headers")
    return paths


def load_contract(
    repository: Path, patch: Path, provenance_path: Path
) -> tuple[dict[str, Any], list[dict[str, Any]], set[str]]:
    provenance = json_read(provenance_path, "GPU0042 provenance")
    if provenance.get("schema") != "meomeoplayer.android-engine.gfxstream-current-frame.v1":
        raise CandidateBuildError("unexpected GPU0042 provenance schema")
    if provenance.get("candidate") != "GPU0042":
        raise CandidateBuildError("provenance candidate is not GPU0042")
    if provenance.get("scope_status") != "prepared_not_applied":
        raise CandidateBuildError(
            "GPU0042 provenance must remain prepared_not_applied; "
            f"got {provenance.get('scope_status')!r}"
        )
    if provenance.get("target_project") != str(PROJECT):
        raise CandidateBuildError("provenance target project is not hardware/google/gfxstream")
    checkout = provenance.get("source_checkout")
    if not isinstance(checkout, dict) or checkout.get("baseline_commit") != BASELINE_GFXSTREAM_COMMIT:
        raise CandidateBuildError("provenance baseline commit is outside the pinned revision")
    if sha256_file(patch, "GPU0042 patch") != PATCH_SHA256:
        raise CandidateBuildError("GPU0042 patch SHA-256 does not match the frozen contract")
    ensure_hex(provenance.get("patch_sha256"), "provenance.patch_sha256")
    if provenance["patch_sha256"] != PATCH_SHA256:
        raise CandidateBuildError("provenance patch_sha256 does not match the frozen patch")

    entries = provenance.get("files")
    if not isinstance(entries, list) or len(entries) != 10:
        raise CandidateBuildError(
            f"GPU0042 must have exactly 10 patch inventory files, got {len(entries) if isinstance(entries, list) else 'invalid'}"
        )
    seen: set[str] = set()
    for entry in entries:
        if not isinstance(entry, dict):
            raise CandidateBuildError("GPU0042 inventory entry is not an object")
        relative = entry.get("path")
        if (
            not isinstance(relative, str)
            or not relative.startswith("host/")
            or relative in seen
            or Path(relative).is_absolute()
            or ".." in Path(relative).parts
        ):
            raise CandidateBuildError(f"invalid or duplicate GPU0042 inventory path: {relative!r}")
        for key in ("preimage_sha256", "postimage_sha256"):
            ensure_hex(entry.get(key), f"{relative}.{key}")
        if not isinstance(entry.get("preimage_present"), bool):
            raise CandidateBuildError(f"{relative}.preimage_present is not boolean")
        seen.add(relative)
    patch_paths = parse_patch_paths(patch)
    if patch_paths != seen:
        raise CandidateBuildError(
            "patch path inventory mismatch: "
            f"patch={sorted(patch_paths)} inventory={sorted(seen)}"
        )

    # ``repository`` is the external AOSP source root for this driver.  The
    # patch/provenance files live in the recovery repository, but the source
    # contract is checked against the caller-supplied AOSP checkout.
    gfxstream_root = repository / PROJECT
    if not gfxstream_root.is_dir() or gfxstream_root.is_symlink():
        raise CandidateBuildError(f"gfxstream root is not a directory: {gfxstream_root}")
    actual_commit = run_capture(["/usr/bin/git", "-C", str(gfxstream_root), "rev-parse", "HEAD"]).strip()
    if actual_commit != BASELINE_GFXSTREAM_COMMIT:
        raise CandidateBuildError(
            f"gfxstream checkout commit mismatch: expected {BASELINE_GFXSTREAM_COMMIT}, got {actual_commit}"
        )
    return provenance, entries, seen


def archive_members(path: Path) -> list[str]:
    output = run_capture(["/usr/bin/ar", "-t", str(path)])
    return [line.strip() for line in output.splitlines() if line.strip()]


def verify_member_order(
    actual: Iterable[str], expected: Iterable[str], label: str = "archive"
) -> list[str]:
    """Return members without Darwin's symbol table, requiring exact order."""
    normalized = [member for member in actual if member != "__.SYMDEF"]
    expected_list = list(expected)
    if normalized != expected_list:
        raise CandidateBuildError(
            f"{label} member order/count mismatch: expected {len(expected_list)} "
            f"members, got {len(normalized)}; expected={expected_list!r} actual={normalized!r}"
        )
    return normalized


def verify_overlay_inventory(
    overlay_project: Path, entries: Iterable[dict[str, Any]], label: str = "GPU0042 overlay"
) -> list[dict[str, Any]]:
    """Require every postimage inventory file to be present and exact."""
    verified: list[dict[str, Any]] = []
    for entry in entries:
        relative = Path(str(entry["path"]))
        target = overlay_project / relative
        regular(target, f"{label} target {relative}")
        actual = sha256_file(target, f"{label} target {relative}")
        expected = str(entry["postimage_sha256"])
        if actual != expected:
            raise CandidateBuildError(
                f"{label} hash mismatch for {relative}: expected {expected}, got {actual}"
            )
        if target.stat().st_size != int(entry.get("postimage_size_bytes", target.stat().st_size)):
            raise CandidateBuildError(f"{label} size mismatch for {relative}")
        verified.append(
            {"path": str(relative), "sha256": actual, "size_bytes": target.stat().st_size}
        )
    return verified


def parse_depfile(path: Path) -> list[Path]:
    regular(path, "dependency file")
    text = path.read_text(encoding="utf-8")
    # The baseline uses make's continuation form and absolute paths.  Keep
    # escaped spaces meaningful through shlex rather than splitting blindly.
    flattened = text.replace("\\\n", " ")
    if ":" not in flattened:
        raise CandidateBuildError(f"dependency file has no target separator: {path}")
    _, body = flattened.split(":", 1)
    try:
        tokens = shlex.split(body)
    except ValueError as exc:
        raise CandidateBuildError(f"could not parse dependency file {path}: {exc}") from exc
    result: list[Path] = []
    seen: set[str] = set()
    for token in tokens:
        candidate = Path(token)
        if not candidate.is_absolute():
            candidate = (path.parent / candidate).resolve()
        key = str(candidate)
        if key not in seen:
            seen.add(key)
            result.append(candidate)
    return result


def dependency_identity(path: Path, label: str = "dependency") -> dict[str, Any]:
    """Hash a dependency while preserving symlink identity for SDK headers."""
    if not lexists(path):
        raise CandidateBuildError(f"{label} is missing: {path}")
    if path.is_symlink():
        try:
            resolved = path.resolve(strict=True)
        except OSError as exc:
            raise CandidateBuildError(f"{label} has a broken symlink: {path}") from exc
        regular(resolved, f"resolved {label}")
        return {
            "path": str(path),
            "kind": "symlink",
            "link_target": os.readlink(path),
            "resolved_path": str(resolved),
            "sha256": sha256_file(resolved, f"resolved {label}"),
            "size_bytes": resolved.stat().st_size,
        }
    regular(path, label)
    return {
        "path": str(path),
        "kind": "regular",
        "sha256": sha256_file(path, label),
        "size_bytes": path.stat().st_size,
    }


def _support_absolute_path(value: Any, label: str) -> Path:
    if not isinstance(value, str) or not value:
        raise CandidateBuildError(f"{label} must be a non-empty absolute path")
    path = Path(value)
    if not path.is_absolute():
        raise CandidateBuildError(f"{label} must be absolute: {value}")
    return path


def _support_record_path(
    path: Path, *, label: str, role: str | None = None
) -> dict[str, Any]:
    """Record a fresh support input with its regular/symlink identity.

    Replacement archives and receipts are fenced separately as non-symlink
    regular files.  Dependency inputs may be SDK symlinks, so their link target
    and resolved digest are retained here.  Directory toolchain roots are
    represented by receipt metadata and the normal GPU0042 linker SDK fence.
    """
    # Dependency inputs may be SDK symlinks.  Preserve the symlink identity
    # while keeping replacement archives and receipts separately fenced as
    # non-symlink regular files by their callers.
    result = dependency_identity(path, label)
    if role is not None:
        result["role"] = role
    return result


def _toolchain_binary_identity(path: Path, *, role: str, label: str) -> dict[str, Any]:
    """Record the executable bytes used by a support-archive toolchain.

    A receipt's tool path is metadata only.  The v2 support recipe carries the
    resolved executable identity as well, so a changed compiler/archiver cannot
    pass merely because the same path still exists.  ``dependency_identity``
    retains a symlink's link target and the digest of its resolved file; the
    explicit resolved path below makes that relationship visible for regular
    files too.
    """
    identity = dependency_identity(path, label)
    try:
        resolved_path = path.resolve(strict=True)
    except OSError as exc:
        raise CandidateBuildError(f"{label} has a broken executable link: {path}") from exc
    identity["resolved_path"] = str(resolved_path)
    identity["role"] = role
    return identity


def _toolchain_binary_identities(
    compiler_command: Any,
    *,
    archive_tool: Path,
    ranlib_tool: Path,
    label: str,
) -> list[dict[str, Any]]:
    """Resolve and hash the compiler launcher/compiler plus archive tools.

    Both fresh support receipts use ``xcrun clang++``.  Keep that contract
    explicit instead of resolving arbitrary commands through a mutable PATH.
    The launcher and the compiler selected by ``xcrun --find`` are both
    fenced, along with the exact ``ar`` and ``ranlib`` binaries.
    """
    if isinstance(compiler_command, str):
        try:
            argv = shlex.split(compiler_command)
        except ValueError as exc:
            raise CandidateBuildError(f"{label} compiler command is not parseable") from exc
    elif isinstance(compiler_command, list) and all(
        isinstance(item, str) for item in compiler_command
    ):
        argv = list(compiler_command)
    else:
        raise CandidateBuildError(f"{label} compiler command is malformed")
    if argv[:2] != ["xcrun", "clang++"]:
        raise CandidateBuildError(
            f"{label} compiler command must start with xcrun clang++"
        )

    launcher = Path("/usr/bin/xcrun")
    dependency_identity(launcher, f"{label} compiler launcher")
    resolved_text = run_capture([str(launcher), "--find", "clang++"]).strip()
    if not resolved_text:
        raise CandidateBuildError(f"{label} xcrun did not resolve clang++")
    compiler = _support_absolute_path(resolved_text, f"{label} resolved compiler")
    dependency_identity(compiler, f"{label} resolved compiler")

    return [
        _toolchain_binary_identity(
            launcher, role="compiler_launcher", label=f"{label} compiler launcher"
        ),
        _toolchain_binary_identity(
            compiler, role="compiler", label=f"{label} resolved compiler"
        ),
        _toolchain_binary_identity(
            archive_tool, role="archive_tool", label=f"{label} archive tool"
        ),
        _toolchain_binary_identity(
            ranlib_tool, role="ranlib_tool", label=f"{label} ranlib tool"
        ),
    ]


def _append_toolchain_inputs(
    fresh_inputs: list[dict[str, Any]],
    toolchain_gate: dict[str, Any],
    *,
    label: str,
) -> list[dict[str, Any]]:
    """Add every hashed tool binary to the manifest's fresh-input fence."""
    binaries = toolchain_gate.get("binaries")
    if not isinstance(binaries, list) or not binaries:
        raise CandidateBuildError(f"{label} toolchain gate has no binary identities")
    by_path: dict[str, dict[str, Any]] = {
        str(item["path"]): item for item in fresh_inputs
    }
    for index, binary in enumerate(binaries):
        if not isinstance(binary, dict):
            raise CandidateBuildError(f"{label} toolchain binary {index} is malformed")
        binary_path = _support_absolute_path(
            binary.get("path"), f"{label} toolchain binary {index}.path"
        )
        current = _support_record_path(
            binary_path, label=f"{label} toolchain binary {index}"
        )
        existing = by_path.get(current["path"])
        if existing is not None and existing != current:
            raise CandidateBuildError(
                f"{label} toolchain input identity collides with another fresh input: "
                f"{current['path']}"
            )
        by_path[current["path"]] = current
    return [by_path[path] for path in sorted(by_path)]


def _support_path_values(value: Any, *, key: str = "") -> Iterable[Path]:
    """Yield existing regular path values from a fresh receipt.

    The two rebuild receipts intentionally use different schemas.  This small
    structural walker avoids depending on either schema's incidental field
    order while retaining source, depfile, dependency, toolchain and
    provenance files.  Output directories and absent historical paths are not
    treated as fresh inputs.
    """
    if isinstance(value, dict):
        if key.startswith("/"):
            candidate = Path(key)
            if lexists(candidate) and not candidate.is_dir():
                yield candidate
        for child_key, child in value.items():
            yield from _support_path_values(child, key=str(child_key))
        return
    if isinstance(value, list):
        for child in value:
            yield from _support_path_values(child, key=key)
        return
    if not isinstance(value, str) or not value.startswith("/"):
        return
    path = Path(value)
    if not lexists(path) or path.is_dir():
        return
    if path.is_file() or path.is_symlink():
        # Commands frequently contain absolute paths as strings.  Keep only
        # paths which are evidence/input-bearing fields; the archive and
        # receipt are added explicitly by the caller.
        input_keys = {
            "path",
            "physical_path",
            "canonical_source",
            "source",
            "depfile",
            "depfile_path",
            "dependency",
            "log_path",
            "patch",
            "normalizer",
            "private_ninja",
            "rebuild_script",
            "accepted_recovery_script",
            "cmake",
            "object",
            "output",
            "file",
            "paths",
        }
        if key in input_keys or key == "" or key.startswith("/"):
            yield path


def _support_input_records(
    receipt_path: Path, receipt: dict[str, Any], archive_path: Path
) -> list[dict[str, Any]]:
    paths: dict[str, Path] = {
        str(archive_path): archive_path,
        str(receipt_path): receipt_path,
    }
    for candidate in _support_path_values(receipt):
        paths.setdefault(str(candidate), candidate)
    # The GL receipt records depfile identities but keeps the dependency list
    # in the depfiles themselves.  Fold those dependencies into the same
    # fresh-input fence so a header/toolchain drift cannot hide behind an
    # unchanged depfile hash.
    compile_results = receipt.get("compile_results")
    if isinstance(compile_results, list):
        for item in compile_results:
            if not isinstance(item, dict):
                continue
            depfile_item = item.get("depfile")
            if not isinstance(depfile_item, dict):
                continue
            depfile_value = depfile_item.get("physical_path", depfile_item.get("path"))
            if not isinstance(depfile_value, str):
                continue
            depfile = Path(depfile_value)
            if not lexists(depfile) or depfile.is_dir():
                continue
            for dependency in parse_depfile(depfile):
                if lexists(dependency) and not dependency.is_dir():
                    paths.setdefault(str(dependency), dependency)
    records: list[dict[str, Any]] = []
    for path_string in sorted(paths):
        path = paths[path_string]
        # Historical paths are intentionally absent.  Only current fresh
        # evidence is part of the replacement fingerprint.
        if not lexists(path) or path.is_dir():
            continue
        records.append(_support_record_path(path, label=f"fresh support input {path}"))
    return records


def _support_expected_members(receipt: dict[str, Any], role: str) -> list[str]:
    archive = receipt.get("archive")
    if not isinstance(archive, dict):
        raise CandidateBuildError(f"{role} fresh receipt has no archive record")
    if role == "gl_server":
        members = archive.get("members")
    else:
        members = archive.get("member_order")
    if not isinstance(members, list) or not members or not all(
        isinstance(item, str) and item for item in members
    ):
        raise CandidateBuildError(f"{role} fresh receipt has no exact archive member list")
    return [item for item in members if item != "__.SYMDEF"]


def _validate_support_identity(
    path: Path,
    expected_sha256: Any,
    expected_size: Any,
    label: str,
) -> dict[str, Any]:
    regular(path, label)
    actual_sha = sha256_file(path, label)
    if actual_sha != ensure_hex(expected_sha256, f"{label}.sha256"):
        raise CandidateBuildError(
            f"{label} hash mismatch: expected {expected_sha256}, got {actual_sha}"
        )
    try:
        expected_size_int = int(expected_size)
    except (TypeError, ValueError) as exc:
        raise CandidateBuildError(f"{label}.size_bytes is invalid") from exc
    if path.stat().st_size != expected_size_int:
        raise CandidateBuildError(
            f"{label} size mismatch: expected {expected_size_int}, got {path.stat().st_size}"
        )
    return {"path": str(path), "sha256": actual_sha, "size_bytes": path.stat().st_size}


def _validate_support_file_record(record: Any, *, label: str) -> dict[str, Any]:
    if not isinstance(record, dict):
        raise CandidateBuildError(f"{label} is malformed")
    path = _support_absolute_path(record.get("path"), f"{label}.path")
    actual = dependency_identity(path, label)
    if actual.get("sha256") != ensure_hex(record.get("sha256"), f"{label}.sha256"):
        raise CandidateBuildError(f"{label} hash mismatch")
    if actual.get("size_bytes") != int(record.get("size_bytes")):
        raise CandidateBuildError(f"{label} size mismatch")
    if record.get("kind", "regular") != actual.get("kind"):
        raise CandidateBuildError(f"{label} kind mismatch")
    for key in ("link_target", "resolved_path"):
        if key in actual and record.get(key) != actual[key]:
            raise CandidateBuildError(f"{label} {key} drifted")
    return actual


def _validate_receipt_path_record(record: Any, *, label: str) -> None:
    """Validate a receipt's path/SHA/size tuple when it supplies one."""
    if not isinstance(record, dict):
        raise CandidateBuildError(f"{label} is malformed")
    path_value = record.get("physical_path", record.get("path"))
    path = _support_absolute_path(path_value, f"{label}.path")
    expected_sha = record.get("sha256", record.get("sha256_after"))
    expected_size = record.get("size_bytes", record.get("size"))
    if expected_sha is None or expected_size is None:
        raise CandidateBuildError(f"{label} lacks its hash/size fence")
    _validate_support_identity(path, expected_sha, expected_size, label)


def _validate_support_receipt(
    role: str, receipt_path: Path
) -> tuple[dict[str, Any], Path, list[str], list[dict[str, Any]], dict[str, Any]]:
    """Validate one fresh archive receipt and return its complete gate set."""
    if role not in HISTORICAL_SUPPORT_ARCHIVES:
        raise CandidateBuildError(f"unsupported fresh support role: {role}")
    expected = HISTORICAL_SUPPORT_ARCHIVES[role]
    historical_path = Path(expected["historical_path"])
    if lexists(historical_path):
        raise CandidateBuildError(
            f"historical {role} linker input unexpectedly exists; refusing replacement"
        )
    receipt = json_read(receipt_path, f"fresh {role} receipt")
    if receipt.get("schema") != expected["receipt_schema"]:
        raise CandidateBuildError(
            f"fresh {role} receipt schema is not {expected['receipt_schema']}"
        )
    if receipt.get("status") != expected["receipt_status"]:
        raise CandidateBuildError(f"fresh {role} receipt is not in its verified status")
    archive = receipt.get("archive")
    if not isinstance(archive, dict):
        raise CandidateBuildError(f"fresh {role} receipt has no archive object")
    archive_path = _support_absolute_path(archive.get("path"), f"fresh {role} archive.path")
    _validate_support_identity(
        archive_path,
        archive.get("sha256"),
        archive.get("size_bytes", archive.get("size")),
        f"fresh {role} archive",
    )
    members = _support_expected_members(receipt, role)
    observed_members = verify_member_order(
        archive_members(archive_path), members, f"fresh {role} archive"
    )
    if role == "gl_server":
        declared_members = archive.get("members")
    else:
        declared_members = archive.get("member_order")
    if not isinstance(declared_members, list):
        raise CandidateBuildError(f"fresh {role} archive member list is malformed")
    if [item for item in declared_members if item != "__.SYMDEF"] != observed_members:
        raise CandidateBuildError(f"fresh {role} archive member list drifted")

    source_gate: dict[str, Any]
    dependency_gate: dict[str, Any]
    toolchain_gate: dict[str, Any]
    provenance_gate: dict[str, Any]
    if role == "gl_server":
        source = receipt.get("source")
        source_after = source.get("after") if isinstance(source, dict) else None
        if not isinstance(source_after, list) or not source_after:
            raise CandidateBuildError("fresh gl_server receipt lacks source.after")
        source_records: list[dict[str, Any]] = []
        for index, item in enumerate(source_after):
            if not isinstance(item, dict):
                raise CandidateBuildError("fresh gl_server source.after entry is malformed")
            _validate_receipt_path_record(item, label=f"fresh gl_server source.after[{index}]")
            source_records.append(
                {
                    "path": item.get("physical_path", item.get("path")),
                    "sha256": item.get("sha256"),
                    "size_bytes": item.get("size_bytes"),
                }
            )
        source_gate = {
            "kind": "source.after",
            "count": len(source_records),
            "sha256": canonical_sha256(source_records),
        }
        compile_results = receipt.get("compile_results")
        if not isinstance(compile_results, list) or len(compile_results) != len(members):
            raise CandidateBuildError("fresh gl_server compile_results/member count mismatch")
        dependency_records: list[dict[str, Any]] = []
        for index, item in enumerate(compile_results):
            if not isinstance(item, dict) or item.get("status") != 0:
                raise CandidateBuildError(
                    f"fresh gl_server compile result {index} is not successful"
                )
            source_item = item.get("source")
            source_path = _support_absolute_path(
                source_item.get("physical_path", source_item.get("path"))
                if isinstance(source_item, dict)
                else source_item,
                f"fresh gl_server compile_results[{index}].source",
            )
            if isinstance(source_item, dict):
                _validate_receipt_path_record(
                    source_item, label=f"fresh gl_server compile_results[{index}].source"
                )
            depfile = item.get("depfile")
            if not isinstance(depfile, dict):
                raise CandidateBuildError("fresh gl_server compile result lacks depfile fence")
            _validate_receipt_path_record(
                depfile, label=f"fresh gl_server compile_results[{index}].depfile"
            )
            object_item = item.get("object")
            if not isinstance(object_item, dict):
                raise CandidateBuildError("fresh gl_server compile result lacks object fence")
            _validate_receipt_path_record(
                object_item, label=f"fresh gl_server compile_results[{index}].object"
            )
            dependencies = parse_depfile(
                _support_absolute_path(
                    depfile.get("physical_path", depfile.get("path")),
                    f"fresh gl_server compile_results[{index}].depfile.path",
                )
            )
            for dependency in dependencies:
                dependency_identity(dependency, f"fresh gl_server dependency {dependency}")
            dependency_records.append(
                {
                    "member": item.get("member"),
                    "depfile": depfile.get("physical_path", depfile.get("path")),
                    "dependency_count": len(dependencies),
                }
            )
        dependency_gate = {
            "kind": "compile_results.depfiles",
            "count": len(dependency_records),
            "sha256": canonical_sha256(dependency_records),
        }
        recipe = receipt.get("recipe")
        if not isinstance(recipe, dict):
            raise CandidateBuildError("fresh gl_server receipt lacks recipe/toolchain gate")
        for key in ("archive_tool", "ranlib_tool", "compiler", "sdk_path", "cmake", "normalizer", "private_ninja"):
            if key not in recipe:
                raise CandidateBuildError(f"fresh gl_server recipe lacks {key}")
        for key in ("cmake", "normalizer", "private_ninja"):
            _validate_receipt_path_record(recipe[key], label=f"fresh gl_server recipe.{key}")
        sdk = _support_absolute_path(recipe["sdk_path"], "fresh gl_server recipe.sdk_path")
        if not sdk.is_dir():
            raise CandidateBuildError("fresh gl_server recipe SDK must resolve to a directory")
        archive_tool_path = _support_absolute_path(
            recipe["archive_tool"], "fresh gl_server recipe.archive_tool"
        )
        ranlib_tool_path = _support_absolute_path(
            recipe["ranlib_tool"], "fresh gl_server recipe.ranlib_tool"
        )
        for tool_key in ("archive_tool", "ranlib_tool"):
            tool = _support_absolute_path(recipe[tool_key], f"fresh gl_server recipe.{tool_key}")
            dependency_identity(tool, f"fresh gl_server {tool_key}")
        toolchain_binaries = _toolchain_binary_identities(
            recipe["compiler"],
            archive_tool=archive_tool_path,
            ranlib_tool=ranlib_tool_path,
            label="fresh gl_server",
        )
        toolchain_gate = {
            "kind": "recipe",
            "compiler": recipe["compiler"],
            "sdk_path": str(sdk),
            "archive_tool": recipe["archive_tool"],
            "ranlib_tool": recipe["ranlib_tool"],
            "binaries": toolchain_binaries,
        }
        toolchain_gate["sha256"] = canonical_sha256(toolchain_gate)
        patch = receipt.get("patch")
        if not isinstance(patch, dict):
            raise CandidateBuildError("fresh gl_server receipt lacks provenance patch")
        _validate_receipt_path_record(patch, label="fresh gl_server patch")
        historical = receipt.get("historical_input")
        restoration = receipt.get("historical_restoration")
        if not isinstance(historical, dict) or historical.get("available") is not False:
            raise CandidateBuildError("fresh gl_server historical input gate is not absent")
        if historical.get("path") != expected["historical_path"] or historical.get("sha256") != expected["historical_sha256"]:
            raise CandidateBuildError("fresh gl_server historical digest/path gate drifted")
        if not isinstance(restoration, dict) or restoration.get("possible") is not False:
            raise CandidateBuildError("fresh gl_server receipt claims historical restoration")
        scope = receipt.get("scope")
        if not isinstance(scope, dict) or scope.get("accepted_receipts_modified") is not False or scope.get("old_candidate_modified") is not False or scope.get("full_engine_build") is not False or scope.get("software_rendering_fallback") is not False:
            raise CandidateBuildError("fresh gl_server scope/provenance gate is unsafe")
        provenance_gate = {
            "kind": "patch_and_historical_input",
            "patch_sha256": patch.get("sha256"),
            "historical_sha256": historical.get("sha256"),
            "historical_restoration_possible": restoration.get("possible"),
            "sha256": canonical_sha256({"patch": patch, "historical": historical, "restoration": restoration, "scope": scope}),
        }
    else:
        source = receipt.get("source")
        if not isinstance(source, dict):
            raise CandidateBuildError("fresh gles_v2 receipt lacks source gate")
        canonical_root = _support_absolute_path(source.get("canonical_root"), "fresh gles_v2 source.canonical_root")
        target_root = canonical_root / str(source.get("target_relative_root", ""))
        if not target_root.is_dir() or target_root.is_symlink():
            raise CandidateBuildError("fresh gles_v2 source target root is not a real directory")
        inventory = source.get("canonical_inventory_after")
        if not isinstance(inventory, dict) or not inventory:
            raise CandidateBuildError("fresh gles_v2 source inventory is empty")
        source_records = []
        for relative, item in sorted(inventory.items()):
            if not isinstance(item, dict):
                raise CandidateBuildError("fresh gles_v2 source inventory entry is malformed")
            source_path = target_root / relative
            _validate_support_identity(
                source_path, item.get("sha256"), item.get("size"),
                f"fresh gles_v2 source {relative}"
            )
            source_records.append({"path": relative, "sha256": item.get("sha256"), "size": item.get("size")})
        source_gate = {
            "kind": "source.canonical_inventory_after",
            "count": len(source_records),
            "sha256": canonical_sha256(source_records),
        }
        compiled = receipt.get("compiled")
        if not isinstance(compiled, list) or len(compiled) != len(members):
            raise CandidateBuildError("fresh gles_v2 compiled/member count mismatch")
        dependency_records = []
        for index, item in enumerate(compiled):
            if not isinstance(item, dict) or item.get("compile_status") != 0:
                raise CandidateBuildError(f"fresh gles_v2 compile result {index} is not successful")
            for key in ("canonical_source", "depfile", "object"):
                value = item.get(key)
                if isinstance(value, dict):
                    _validate_receipt_path_record(value, label=f"fresh gles_v2 compiled[{index}].{key}")
                else:
                    path = _support_absolute_path(value, f"fresh gles_v2 compiled[{index}].{key}")
                    regular(path, f"fresh gles_v2 compiled[{index}].{key}")
            deps = item.get("dependency_after_compile")
            if not isinstance(deps, dict) or not isinstance(deps.get("paths"), list) or not deps["paths"]:
                raise CandidateBuildError("fresh gles_v2 compile result lacks dependency gate")
            for dependency in deps["paths"]:
                dependency_identity(
                    _support_absolute_path(dependency, "fresh gles_v2 dependency"),
                    f"fresh gles_v2 dependency {dependency}",
                )
            dependency_records.append({"member": item.get("member"), "path_count": len(deps["paths"])})
        dependencies = receipt.get("dependencies")
        if not isinstance(dependencies, dict) or not isinstance(dependencies.get("after"), dict) or not dependencies["after"]:
            raise CandidateBuildError("fresh gles_v2 receipt lacks dependencies.after")
        for path_string, item in dependencies["after"].items():
            path = _support_absolute_path(path_string, "fresh gles_v2 dependencies.after path")
            if not isinstance(item, dict):
                raise CandidateBuildError("fresh gles_v2 dependency record is malformed")
            actual_dependency = dependency_identity(
                path, f"fresh gles_v2 dependency {path}"
            )
            if actual_dependency["sha256"] != ensure_hex(
                item.get("sha256"), f"fresh gles_v2 dependency {path}.sha256"
            ) or actual_dependency["size_bytes"] != int(item.get("size")):
                raise CandidateBuildError(
                    f"fresh gles_v2 dependency identity drifted: {path}"
                )
        dependency_gate = {
            "kind": "compiled_dependency_after_and_inventory",
            "compiled_count": len(dependency_records),
            "dependency_count": len(dependencies["after"]),
            "sha256": canonical_sha256({"compiled": dependency_records, "after": dependencies["after"]}),
        }
        recipe = receipt.get("recipe")
        provenance = receipt.get("provenance")
        if not isinstance(recipe, dict) or not isinstance(provenance, dict):
            raise CandidateBuildError("fresh gles_v2 receipt lacks toolchain/provenance gates")
        sdk = _support_absolute_path(recipe.get("sdk"), "fresh gles_v2 recipe.sdk")
        if not sdk.is_dir():
            raise CandidateBuildError("fresh gles_v2 recipe SDK must resolve to a directory")
        for key in ("accepted_recovery_script", "private_ninja", "rebuild_script"):
            _validate_receipt_path_record(provenance.get(key), label=f"fresh gles_v2 provenance.{key}")
        for key in ("ar", "ranlib"):
            tool = _support_absolute_path(provenance.get(key), f"fresh gles_v2 provenance.{key}")
            dependency_identity(tool, f"fresh gles_v2 {key}")
        compiler_commands: list[Any] = []
        for index, item in enumerate(compiled):
            command = item.get("command") if isinstance(item, dict) else None
            if not isinstance(command, list):
                raise CandidateBuildError(
                    f"fresh gles_v2 compiled[{index}] has no compiler command"
                )
            compiler_commands.append(command)
        first_compiler_command = compiler_commands[0]
        if any(command[:2] != first_compiler_command[:2] for command in compiler_commands[1:]):
            raise CandidateBuildError(
                "fresh gles_v2 compiled members use inconsistent compiler launchers"
            )
        toolchain_binaries = _toolchain_binary_identities(
            first_compiler_command,
            archive_tool=_support_absolute_path(
                provenance["ar"], "fresh gles_v2 provenance.ar"
            ),
            ranlib_tool=_support_absolute_path(
                provenance["ranlib"], "fresh gles_v2 provenance.ranlib"
            ),
            label="fresh gles_v2",
        )
        if recipe.get("private_ninja_sha256") != provenance.get("private_ninja", {}).get("sha256_after"):
            raise CandidateBuildError("fresh gles_v2 private ninja toolchain digest is inconsistent")
        toolchain_gate = {
            "kind": "recipe_and_provenance_toolchain",
            "sdk_path": str(sdk),
            "private_ninja_sha256": recipe.get("private_ninja_sha256"),
            "compiler_command": first_compiler_command[:2],
            "binaries": toolchain_binaries,
        }
        toolchain_gate["sha256"] = canonical_sha256(toolchain_gate)
        patch = source.get("patch")
        historical = receipt.get("historical_artifact")
        validation = receipt.get("validation")
        runtime_policy = receipt.get("runtime_policy")
        if not isinstance(patch, dict) or not isinstance(historical, dict) or not isinstance(validation, dict) or not isinstance(runtime_policy, dict):
            raise CandidateBuildError("fresh gles_v2 provenance gate is incomplete")
        _validate_receipt_path_record(patch, label="fresh gles_v2 source.patch")
        if historical.get("available") is not False or historical.get("path") != expected["historical_path"] or historical.get("sha256") != expected["historical_sha256"] or historical.get("used") is not False:
            raise CandidateBuildError("fresh gles_v2 historical replacement gate drifted")
        if any(runtime_policy.get(key) is not False for key in ("adb", "gui", "launch", "vm")):
            raise CandidateBuildError("fresh gles_v2 receipt allows runtime side effects")
        required_validation = ("dependency_inputs_unchanged", "historical_archive_hash_not_used", "historical_archive_path_still_absent", "no_vm_adb_gui_launch", "source_inventory_unchanged")
        if any(validation.get(key) is not True for key in required_validation):
            raise CandidateBuildError("fresh gles_v2 validation gate is incomplete")
        provenance_gate = {
            "kind": "patch_historical_validation_runtime_policy",
            "patch_sha256": patch.get("sha256"),
            "historical_sha256": historical.get("sha256"),
            "sha256": canonical_sha256({"patch": patch, "historical": historical, "validation": validation, "runtime_policy": runtime_policy}),
        }

    # The receipt itself is an input, as is every source/dependency/toolchain
    # evidence file reachable through the receipt.  The manifest stores the
    # resulting identities so a before/after fingerprint can re-read them.
    fresh_inputs = _support_input_records(receipt_path, receipt, archive_path)
    # The receipts describe compiler/archive tools by path or command rather
    # than by a file identity.  Add the resolved binaries explicitly so the
    # manifest and the later input fence cover their bytes and symlink targets.
    fresh_inputs = _append_toolchain_inputs(
        fresh_inputs,
        toolchain_gate,
        label=f"fresh {role}",
    )
    gates = {
        "source": source_gate,
        "dependencies": dependency_gate,
        "toolchain": toolchain_gate,
        "provenance": provenance_gate,
    }
    return receipt, archive_path, members, fresh_inputs, gates


def create_support_archive_manifest(
    output: Path, *, gl_server_receipt: Path, gles2_receipt: Path
) -> dict[str, Any]:
    """Create a fresh replacement recipe without replacing an existing file."""
    gl_receipt = gl_server_receipt.expanduser().resolve()
    gles_receipt = gles2_receipt.expanduser().resolve()
    gl, gl_archive, gl_members, gl_inputs, gl_gates = _validate_support_receipt("gl_server", gl_receipt)
    gles, gles_archive, gles_members, gles_inputs, gles_gates = _validate_support_receipt("gles_v2", gles_receipt)
    replacements = []
    for role, receipt_path, receipt, archive_path, members, inputs, gates in (
        ("gl_server", gl_receipt, gl, gl_archive, gl_members, gl_inputs, gl_gates),
        ("gles_v2", gles_receipt, gles, gles_archive, gles_members, gles_inputs, gles_gates),
    ):
        historical = HISTORICAL_SUPPORT_ARCHIVES[role]
        replacements.append(
            {
                "role": role,
                "historical_path": historical["historical_path"],
                "historical_sha256": historical["historical_sha256"],
                "historical_size_bytes": historical["historical_size_bytes"],
                "fresh_path": str(archive_path),
                "fresh_sha256": sha256_file(archive_path, f"fresh {role} archive"),
                "fresh_size_bytes": archive_path.stat().st_size,
                "fresh_receipt_path": str(receipt_path),
                "fresh_receipt_sha256": sha256_file(receipt_path, f"fresh {role} receipt"),
                "fresh_receipt_schema": receipt["schema"],
                "fresh_receipt_status": receipt["status"],
                "archive_member_order": members,
                "gates": gates,
                "fresh_inputs": inputs,
            }
        )
    record = {
        "schema": SCHEMA_SUPPORT_ARCHIVE,
        "status": "fresh_support_recipe_verified",
        "candidate": "GPU0042",
        "replacement_not_historical_restoration": True,
        "historical_baseline": {
            "candidate": "GPU0041",
            "purpose": "explicit_replacement_of_two_reclaimed_link_inputs",
        },
        "replacements": replacements,
    }
    atomic_create_json(output.expanduser().resolve(), record)
    return record


def load_support_archive_manifest(path: Path | dict[str, Any]) -> dict[str, Any]:
    """Load and fully revalidate a support recipe for one build boundary."""
    if isinstance(path, dict):
        document = path
        manifest_path = None
        manifest_identity = None
    else:
        manifest_path = path.expanduser().resolve()
        document = json_read(manifest_path, "GPU0042 support archive manifest")
        regular(manifest_path, "GPU0042 support archive manifest")
        manifest_identity = _support_record_path(
            manifest_path, label="GPU0042 support archive manifest", role="manifest"
        )
    if document.get("schema") != SCHEMA_SUPPORT_ARCHIVE:
        raise CandidateBuildError("unexpected GPU0042 support archive manifest schema")
    if document.get("status") != "fresh_support_recipe_verified":
        raise CandidateBuildError("GPU0042 support archive manifest is not verified")
    if document.get("candidate") != "GPU0042":
        raise CandidateBuildError("GPU0042 support archive manifest targets another candidate")
    if document.get("replacement_not_historical_restoration") is not True:
        raise CandidateBuildError("support recipe must explicitly mark replacement_not_historical_restoration")
    replacements = document.get("replacements")
    if not isinstance(replacements, list) or len(replacements) != len(SUPPORT_ARCHIVE_ROLES):
        raise CandidateBuildError("support recipe must contain exactly two replacements")
    by_role: dict[str, dict[str, Any]] = {}
    for index, replacement in enumerate(replacements):
        if not isinstance(replacement, dict):
            raise CandidateBuildError(f"support replacement {index} is malformed")
        role = replacement.get("role")
        if role not in HISTORICAL_SUPPORT_ARCHIVES or role in by_role:
            raise CandidateBuildError("support recipe roles must be exactly gl_server and gles_v2")
        expected = HISTORICAL_SUPPORT_ARCHIVES[role]
        if replacement.get("historical_path") != expected["historical_path"] or replacement.get("historical_sha256") != expected["historical_sha256"] or int(replacement.get("historical_size_bytes", -1)) != expected["historical_size_bytes"]:
            raise CandidateBuildError(f"{role} historical replacement identity drifted")
        fresh_path = _support_absolute_path(replacement.get("fresh_path"), f"{role}.fresh_path")
        if fresh_path == Path(expected["historical_path"]):
            raise CandidateBuildError(f"{role} fresh path reuses the historical path")
        _validate_support_identity(fresh_path, replacement.get("fresh_sha256"), replacement.get("fresh_size_bytes"), f"fresh {role} archive")
        if sha256_file(fresh_path, f"fresh {role} archive") == expected["historical_sha256"]:
            raise CandidateBuildError(f"fresh {role} archive still has the historical digest")
        receipt_path = _support_absolute_path(replacement.get("fresh_receipt_path"), f"{role}.fresh_receipt_path")
        receipt, receipt_archive, members, fresh_inputs, gates = _validate_support_receipt(role, receipt_path)
        if receipt_archive != fresh_path:
            raise CandidateBuildError(f"{role} fresh archive does not match its receipt")
        actual_receipt_sha = sha256_file(receipt_path, f"fresh {role} receipt")
        if actual_receipt_sha != ensure_hex(replacement.get("fresh_receipt_sha256"), f"{role}.fresh_receipt_sha256"):
            raise CandidateBuildError(f"{role} fresh receipt hash drifted")
        if replacement.get("fresh_receipt_schema") != receipt.get("schema") or replacement.get("fresh_receipt_status") != receipt.get("status"):
            raise CandidateBuildError(f"{role} fresh receipt metadata drifted")
        if replacement.get("archive_member_order") != members:
            raise CandidateBuildError(f"{role} fresh archive member contract drifted")
        declared_inputs = replacement.get("fresh_inputs")
        if not isinstance(declared_inputs, list) or not declared_inputs:
            raise CandidateBuildError(f"{role} fresh input identity list is missing")
        declared_by_path: dict[str, dict[str, Any]] = {}
        for input_index, item in enumerate(declared_inputs):
            actual = _validate_support_file_record(item, label=f"{role}.fresh_inputs[{input_index}]")
            path_string = actual["path"]
            if path_string in declared_by_path:
                raise CandidateBuildError(f"{role} fresh input list contains a duplicate path")
            declared_by_path[path_string] = actual
        expected_by_path = {item["path"]: item for item in fresh_inputs}
        if set(declared_by_path) != set(expected_by_path):
            missing = sorted(set(expected_by_path) - set(declared_by_path))
            extra = sorted(set(declared_by_path) - set(expected_by_path))
            raise CandidateBuildError(f"{role} fresh input list differs: missing={missing!r} extra={extra!r}")
        for path_string, expected_input in expected_by_path.items():
            if declared_by_path[path_string] != expected_input:
                raise CandidateBuildError(f"{role} fresh input identity drifted: {path_string}")
        if replacement.get("gates") != gates:
            raise CandidateBuildError(f"{role} source/dependency/toolchain/provenance gates drifted")
        by_role[role] = {
            "role": role,
            "historical_path": expected["historical_path"],
            "historical_sha256": expected["historical_sha256"],
            "fresh_path": str(fresh_path),
            "fresh_sha256": sha256_file(fresh_path, f"fresh {role} archive"),
            "fresh_size_bytes": fresh_path.stat().st_size,
            "fresh_receipt_path": str(receipt_path),
            "fresh_receipt_sha256": actual_receipt_sha,
            "fresh_receipt_schema": receipt["schema"],
            "fresh_receipt_status": receipt["status"],
            "archive_member_order": members,
            "gates": gates,
            "fresh_inputs": [declared_by_path[p] for p in sorted(declared_by_path)],
        }
    if set(by_role) != set(SUPPORT_ARCHIVE_ROLES):
        raise CandidateBuildError("support recipe is missing one of the two required roles")
    fresh_paths = [item["fresh_path"] for item in by_role.values()]
    if len(set(fresh_paths)) != len(fresh_paths):
        raise CandidateBuildError("support replacements must use two distinct fresh archives")
    return {
        "manifest_path": str(manifest_path) if manifest_path is not None else None,
        "manifest_identity": manifest_identity,
        "document": document,
        "replacements": by_role,
    }


def support_archive_fingerprint(support: dict[str, Any]) -> dict[str, Any]:
    """Re-read every support artifact used by the link replacement."""
    manifest_identity = support.get("manifest_identity")
    manifest_path_value = support.get("manifest_path")
    if isinstance(manifest_path_value, str):
        current_manifest = _support_record_path(
            Path(manifest_path_value), label="GPU0042 support archive manifest", role="manifest"
        )
        if not isinstance(manifest_identity, dict) or current_manifest != manifest_identity:
            raise CandidateBuildError("GPU0042 support archive manifest changed after validation")
    if not isinstance(manifest_identity, dict):
        manifest_identity = {"kind": "inline", "sha256": canonical_sha256(support["document"])}
    replacements: list[dict[str, Any]] = []
    for role in SUPPORT_ARCHIVE_ROLES:
        item = support["replacements"][role]
        archive = _support_record_path(Path(item["fresh_path"]), label=f"fresh {role} archive", role="fresh_archive")
        receipt = _support_record_path(Path(item["fresh_receipt_path"]), label=f"fresh {role} receipt", role="fresh_receipt")
        inputs = []
        for input_record in item["fresh_inputs"]:
            inputs.append(_validate_support_file_record(input_record, label=f"fresh {role} input"))
        replacements.append({
            "role": role,
            "historical_path": item["historical_path"],
            "historical_sha256": item["historical_sha256"],
            "fresh_archive": archive,
            "fresh_receipt": receipt,
            "fresh_inputs": inputs,
            "gates": item["gates"],
        })
    return {
        "schema": "meomeoplayer.android-engine.gpu0042-support-archive-fingerprint.v1",
        "replacement_not_historical_restoration": True,
        "manifest": manifest_identity,
        "replacements": replacements,
    }


def directory_content_manifest(path: Path, label: str = "directory") -> dict[str, Any]:
    """Create a deterministic content fence for a linker directory input.

    The SDK is passed to clang as a directory, so hashing only the symlink
    target would allow a changed SDK file to pass the input fence.  Walk the
    resolved directory without following children symlinks, hash every regular
    file, and include directory/symlink topology in the canonical manifest.
    """
    try:
        root = path.resolve(strict=True)
    except OSError as exc:
        raise CandidateBuildError(f"{label} has a broken directory link: {path}") from exc
    if not root.is_dir():
        raise CandidateBuildError(f"resolved {label} is not a directory: {path}")
    records: list[dict[str, Any]] = []
    pending = [root]
    while pending:
        current = pending.pop()
        try:
            entries = sorted(os.scandir(current), key=lambda entry: entry.name)
        except OSError as exc:
            raise CandidateBuildError(f"could not enumerate {label}: {current}") from exc
        for entry in entries:
            child = Path(entry.path)
            relative = child.relative_to(root).as_posix()
            try:
                if entry.is_symlink():
                    records.append(
                        {
                            "path": relative,
                            "kind": "symlink",
                            "target": os.readlink(child),
                        }
                    )
                elif entry.is_dir(follow_symlinks=False):
                    records.append({"path": relative, "kind": "directory"})
                    pending.append(child)
                elif entry.is_file(follow_symlinks=False):
                    records.append(
                        {
                            "path": relative,
                            "kind": "regular",
                            "mode": entry.stat(follow_symlinks=False).st_mode & 0o7777,
                            "size_bytes": child.stat().st_size,
                            "sha256": sha256_file(child, f"{label} entry {relative}"),
                        }
                    )
                else:
                    raise CandidateBuildError(
                        f"{label} contains an unsupported special entry: {child}"
                    )
            except OSError as exc:
                raise CandidateBuildError(f"could not inspect {label} entry: {child}") from exc
    records.sort(key=lambda item: (str(item["path"]), str(item["kind"])))
    return {
        "algorithm": "sha256(canonical_json(relative_path,kind,target,mode,size,sha256))",
        "root": str(root),
        "entry_count": len(records),
        "sha256": canonical_sha256(records),
    }


def source_relative(
    path: Path, source_root: Path, baseline_candidate: Path
) -> Path:
    candidates = (
        source_root / PROJECT,
        baseline_candidate / "source" / PROJECT,
    )
    resolved = path.resolve()
    for root in candidates:
        try:
            return resolved.relative_to(root.resolve())
        except ValueError:
            continue
    raise CandidateBuildError(
        f"source path is outside the pinned gfxstream projects: {path}"
    )


def path_is_patch_target(
    path: Path,
    patch_paths: set[str],
    source_root: Path,
    baseline_candidate: Path,
) -> bool:
    try:
        return source_relative(path, source_root, baseline_candidate).as_posix() in patch_paths
    except CandidateBuildError:
        return False


def load_baseline(
    baseline_candidate: Path,
    *,
    source_root: Path | None = None,
    patch_paths: set[str] | None = None,
) -> dict[str, Any]:
    owned = baseline_candidate / "build/backend-static-current-0041"
    receipt_path = owned / "receipt.json"
    normalized_path = owned / "normalized-commands.json"
    receipt = json_read(receipt_path, "GPU0041 receipt")
    if receipt.get("status") != "verified":
        raise CandidateBuildError("GPU0041 receipt is not verified")
    expected = receipt.get("expected_members")
    if (
        not isinstance(expected, list)
        or len(expected) != EXPECTED_MEMBER_COUNT
        or len(set(expected)) != EXPECTED_MEMBER_COUNT
    ):
        raise CandidateBuildError("GPU0041 receipt does not contain exactly 23 unique members")
    archive_info = receipt.get("archive")
    if not isinstance(archive_info, dict):
        raise CandidateBuildError("GPU0041 receipt has no archive record")
    archive = Path(str(archive_info.get("path", "")))
    regular(archive, "GPU0041 static archive")
    if sha256_file(archive, "GPU0041 static archive") != archive_info.get("sha256"):
        raise CandidateBuildError("GPU0041 archive hash drifted from its receipt")
    if archive.stat().st_size != archive_info.get("size_bytes"):
        raise CandidateBuildError("GPU0041 archive size drifted from its receipt")
    listed = verify_member_order(archive_members(archive), expected, "GPU0041 archive")
    if listed != archive_info.get("listed_members"):
        raise CandidateBuildError("GPU0041 archive listing drifted from its receipt")

    normalized = json_read_any(normalized_path, "GPU0041 normalized commands")
    normalized_entries = normalized if isinstance(normalized, list) else None
    if normalized_entries is None:
        raise CandidateBuildError("GPU0041 normalized commands are not a list")
    normalized_by_member: dict[str, dict[str, Any]] = {}
    for item in normalized_entries:
        if not isinstance(item, dict) or not isinstance(item.get("member"), str):
            raise CandidateBuildError("GPU0041 normalized command entry is malformed")
        normalized_by_member[item["member"]] = item

    compile_results = receipt.get("compile_results")
    recipes = receipt.get("recipes")
    if not isinstance(compile_results, list) or not isinstance(recipes, list):
        raise CandidateBuildError("GPU0041 receipt is missing compile results or recipes")
    compile_by_member = {
        item.get("member"): item
        for item in compile_results
        if isinstance(item, dict) and isinstance(item.get("member"), str)
    }
    recipe_by_member = {
        item.get("member"): item
        for item in recipes
        if isinstance(item, dict) and isinstance(item.get("member"), str)
    }
    if set(compile_by_member) != set(expected) or set(recipe_by_member) != set(expected):
        raise CandidateBuildError("GPU0041 receipt command/member sets are incomplete")

    records: dict[str, dict[str, Any]] = {}
    for member in expected:
        result = compile_by_member[member]
        recipe = recipe_by_member[member]
        normalized_entry = normalized_by_member.get(member)
        if normalized_entry is None:
            raise CandidateBuildError(f"GPU0041 normalized command missing {member}")
        if result.get("status") != 0:
            raise CandidateBuildError(f"GPU0041 compile result is not successful: {member}")
        source = Path(str(result.get("source", "")))
        depfile = Path(str(result.get("depfile", "")))
        object_path = Path(str(result.get("object", "")))
        regular(source, f"GPU0041 source for {member}")
        regular(depfile, f"GPU0041 depfile for {member}")
        regular(object_path, f"GPU0041 object for {member}")
        source_sha = sha256_file(source, f"GPU0041 source for {member}")
        dep_sha = sha256_file(depfile, f"GPU0041 depfile for {member}")
        object_sha = sha256_file(object_path, f"GPU0041 object for {member}")
        source_is_patched = False
        if source_root is not None and patch_paths is not None:
            try:
                source_is_patched = (
                    source_relative(source, source_root, baseline_candidate).as_posix()
                    in patch_paths
                )
            except CandidateBuildError:
                source_is_patched = False
        values = ((dep_sha, "depfile_sha256"), (object_sha, "object_sha256"))
        if not source_is_patched:
            values = ((source_sha, "source_sha256"),) + values
        for value, key in values:
            expected_hash = result.get(key)
            if value != expected_hash:
                raise CandidateBuildError(
                    f"GPU0041 {member} {key} drifted: expected {expected_hash}, got {value}"
                )
        command = result.get("command")
        if not isinstance(command, list) or not all(isinstance(token, str) for token in command):
            command = shlex.split(str(recipe.get("command_string", "")))
        if "-c" not in command:
            raise CandidateBuildError(f"GPU0041 command has no -c source option: {member}")
        records[member] = {
            "member": member,
            "source": source,
            "depfile": depfile,
            "object": object_path,
            "source_sha256": source_sha,
            "depfile_sha256": dep_sha,
            "object_sha256": object_sha,
            "source_size_bytes": source.stat().st_size,
            "depfile_size_bytes": depfile.stat().st_size,
            "object_size_bytes": object_path.stat().st_size,
            "command": command,
            "command_string": str(recipe.get("command_string", shlex.join(command))),
        }
    link_path = baseline_candidate / "build/backend-preserved-lineage-0041/link.command"
    regular(link_path, "GPU0041 preserved-lineage link command")
    link_command = shlex.split(link_path.read_text(encoding="utf-8").strip())
    if "-dynamiclib" not in link_command or "-o" not in link_command:
        raise CandidateBuildError("GPU0041 link command is not a dynamic-library command")
    baseline_dylib = (
        baseline_candidate
        / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib"
    )
    baseline_macho = inspect_macho_contract(baseline_dylib)
    if baseline_macho["load_commands"].get("id_dylib") != "@rpath/libgfxstream_backend.dylib":
        raise CandidateBuildError("GPU0041 baseline LC_ID_DYLIB is outside the relocation contract")
    baseline_signature = baseline_macho["signature"]
    if baseline_signature.get("Signature", "").lower() != "adhoc":
        raise CandidateBuildError("GPU0041 baseline backend is not ad-hoc signed")
    for key in (
        "CodeDirectory v",
        "Hash type",
        "Hash size",
        "Page size",
        "VersionPlatform",
        "VersionMin",
        "VersionSDK",
        "CandidateCDHashFull",
    ):
        if key not in baseline_signature:
            raise CandidateBuildError(f"GPU0041 baseline signature is missing {key}")
    if (
        baseline_signature.get("CandidateCDHashFullAlgorithm") != "sha256"
        or not HEX64.fullmatch(str(baseline_signature["CandidateCDHashFull"]))
    ):
        raise CandidateBuildError("GPU0041 baseline does not expose a SHA-256 full CDHash")
    baseline_code_signature = baseline_macho["load_commands"].get("code_signature")
    if (
        not isinstance(baseline_code_signature, dict)
        or baseline_code_signature.get("dataoff", -1) < 0
        or baseline_code_signature.get("datasize", 0) <= 0
        or baseline_code_signature.get("dataoff", 0)
        + baseline_code_signature.get("datasize", 0)
        > baseline_dylib.stat().st_size
    ):
        raise CandidateBuildError("GPU0041 baseline has no embedded LC_CODE_SIGNATURE")
    return {
        "candidate": baseline_candidate,
        "owned": owned,
        "receipt_path": receipt_path,
        "receipt": receipt,
        "expected_members": list(expected),
        "archive": archive,
        "records": records,
        "link_path": link_path,
        "link_command": link_command,
        "dylib": baseline_dylib,
        "macho_contract": baseline_macho,
    }


def dependency_closure(
    baseline: dict[str, Any],
    patch_paths: set[str],
    source_root: Path,
) -> dict[str, Any]:
    affected: set[str] = set()
    dependency_records: dict[str, list[dict[str, Any]]] = {}
    source_rels: dict[str, str] = {}
    for member in baseline["expected_members"]:
        record = baseline["records"][member]
        source_rel = source_relative(record["source"], source_root, baseline["candidate"])
        source_rels[member] = source_rel.as_posix()
        dependencies = parse_depfile(record["depfile"])
        dependency_records[member] = []
        if source_rels[member] in patch_paths:
            affected.add(member)
        for dependency in dependencies:
            dependency_records[member].append(
                dependency_identity(dependency, f"{member} dependency")
            )
            if path_is_patch_target(
                dependency,
                patch_paths,
                source_root,
                baseline["candidate"],
            ):
                affected.add(member)
    expected = sorted(EXPECTED_AFFECTED_MEMBERS)
    actual = sorted(affected)
    if actual != expected:
        raise CandidateBuildError(
            "GPU0042 dependency closure drifted from the reviewed 14-member contract: "
            f"expected={expected!r} actual={actual!r}"
        )
    return {
        "affected_members": actual,
        "affected_count": len(actual),
        "reused_members": [m for m in baseline["expected_members"] if m not in affected],
        "source_relative_paths": source_rels,
        "dependency_records": dependency_records,
    }


def reuse_proof(
    baseline: dict[str, Any],
    closure: dict[str, Any],
    patch_paths: set[str],
    source_root: Path,
) -> dict[str, Any]:
    """Prove the nine unaffected members are still byte-valid to reuse."""
    failures: list[dict[str, Any]] = []
    checks: dict[str, Any] = {}
    reused = set(closure["reused_members"])
    for member in baseline["expected_members"]:
        if member not in reused:
            continue
        record = baseline["records"][member]
        member_failures: list[str] = []
        current_source = sha256_file(record["source"], f"{member} source")
        if current_source != record["source_sha256"]:
            member_failures.append("source_sha256")
        current_dep = sha256_file(record["depfile"], f"{member} depfile")
        if current_dep != record["depfile_sha256"]:
            member_failures.append("depfile_sha256")
        current_object = sha256_file(record["object"], f"{member} object")
        if current_object != record["object_sha256"]:
            member_failures.append("object_sha256")
        deps = parse_depfile(record["depfile"])
        dep_hashes: list[dict[str, Any]] = []
        recorded_dependencies = {
            item["path"]: item
            for item in closure["dependency_records"].get(member, [])
        }
        for dependency in deps:
            try:
                identity = dependency_identity(dependency, f"{member} dependency")
                dep_hashes.append(identity)
            except CandidateBuildError as exc:
                member_failures.append(str(exc))
                continue
            recorded = recorded_dependencies.get(identity["path"])
            if recorded is None or recorded != identity:
                member_failures.append(
                    f"dependency hash drifted since closure capture: {identity['path']}"
                )
            if path_is_patch_target(
                dependency, patch_paths, source_root, baseline["candidate"]
            ):
                member_failures.append(
                    f"dependency graph reaches patched path: {source_relative(dependency, source_root, baseline['candidate'])}"
                )
        checks[member] = {
            "source_sha256": current_source,
            "depfile_sha256": current_dep,
            "object_sha256": current_object,
            "dependency_count": len(dep_hashes),
            "dependency_hashes": dep_hashes,
            "dependency_hashes_rechecked_against_closure": True,
            "passed": not member_failures,
            "failures": member_failures,
        }
        if member_failures:
            failures.append({"member": member, "failures": member_failures})
    eligible = not failures and len(checks) == len(reused)
    return {
        "eligible": eligible,
        "reused_members": sorted(reused) if eligible else [],
        "failures": failures,
        "checks": checks,
        "fallback": "rebuild_all_23" if not eligible else "compile_14_reuse_9",
    }


def verify_compiled_postimage_dependencies(
    compile_records: Iterable[dict[str, Any]],
    *,
    overlay_project: Path,
    entries: Iterable[dict[str, Any]],
    affected_members: set[str] | None = None,
) -> dict[str, Any]:
    """Require every patched source/header postimage in actual compiler depfiles.

    Checking the staged overlay before compiling is insufficient: a compiler
    can still resolve a quoted include from the shared checkout.  This gate
    reads the depfiles emitted by the real compiler and binds every one of the
    ten postimages, including the two newly-created headers, to at least one
    affected translation unit.
    """
    expected = {
        str(Path(str(entry["path"])).as_posix()): entry for entry in entries
    }
    observed: dict[str, dict[str, Any]] = {}
    sources_outside_overlay: list[str] = []
    depfiles: list[dict[str, Any]] = []
    for record in compile_records:
        member = str(record.get("member", ""))
        if affected_members is not None and member not in affected_members:
            continue
        source = Path(str(record.get("source", "")))
        try:
            source_rel = source.resolve().relative_to(overlay_project.resolve()).as_posix()
        except ValueError:
            sources_outside_overlay.append(f"{member}: {source}")
            source_rel = ""
        depfile = Path(str(record.get("depfile", "")))
        dependencies = parse_depfile(depfile)
        depfiles.append({
            "member": member,
            "path": str(depfile),
            "sha256": sha256_file(depfile, f"compiled depfile {member}"),
            "source": source_rel,
            "dependency_count": len(dependencies),
        })
        for dependency in dependencies:
            try:
                relative = dependency.resolve().relative_to(overlay_project.resolve()).as_posix()
            except ValueError:
                continue
            if relative not in expected:
                continue
            expected_entry = expected[relative]
            actual = sha256_file(dependency, f"compiled postimage dependency {relative}")
            if actual != expected_entry["postimage_sha256"]:
                raise CandidateBuildError(
                    f"compiled depfile resolved {relative} to the wrong postimage: "
                    f"expected {expected_entry['postimage_sha256']}, got {actual}"
                )
            observed.setdefault(relative, {"sha256": actual, "members": []})["members"].append(member)
    if sources_outside_overlay:
        raise CandidateBuildError(
            "affected translation unit escaped the mirrored overlay: "
            + "; ".join(sources_outside_overlay)
        )
    missing = sorted(set(expected) - set(observed))
    if missing:
        raise CandidateBuildError(
            "compiler depfiles did not use every GPU0042 postimage: "
            + ", ".join(missing)
        )
    return {
        "all_10_postimages_used": len(observed) == len(expected),
        "postimages": observed,
        "depfiles": depfiles,
        "compiled_member_count": len(depfiles),
    }


def overlay_resource_summary(
    baseline: dict[str, Any],
    closure: dict[str, Any],
    entries: Iterable[dict[str, Any]],
    patch_paths: set[str],
) -> dict[str, Any]:
    """Build the deterministic size-only overlay input used by the disk gate."""
    postimages = [
        {"path": str(entry["path"]), "size_bytes": int(entry["postimage_size_bytes"])}
        for entry in entries
    ]
    mirrored = []
    for member in closure["affected_members"]:
        relative = closure["source_relative_paths"][member]
        if relative in patch_paths:
            continue
        record = baseline["records"][member]
        mirrored.append({
            "member": member,
            "path": relative,
            "source": str(record["source"]),
            "source_size_bytes": int(record["source_size_bytes"]),
        })
    return {"postimages": postimages, "mirrored_affected_sources": mirrored}


def directory_identity(path: Path, label: str = "directory") -> dict[str, Any]:
    """Record a directory linker input and its deterministic content fence."""
    if not lexists(path):
        raise CandidateBuildError(f"{label} is missing: {path}")
    if path.is_symlink():
        try:
            resolved = path.resolve(strict=True)
        except OSError as exc:
            raise CandidateBuildError(f"{label} has a broken symlink: {path}") from exc
        if not resolved.is_dir():
            raise CandidateBuildError(f"resolved {label} is not a directory: {path}")
        return {
            "path": str(path),
            "kind": "symlink_directory",
            "link_target": os.readlink(path),
            "resolved_path": str(resolved),
            "content_manifest": directory_content_manifest(path, label),
        }
    if not path.is_dir():
        raise CandidateBuildError(f"{label} is not a directory: {path}")
    return {
        "path": str(path),
        "kind": "directory",
        "content_manifest": directory_content_manifest(path, label),
    }


def link_input_identities(runtime_inputs: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    """Re-read all link inputs before and after the candidate build."""
    current: list[dict[str, Any]] = []
    for item in runtime_inputs:
        path = Path(str(item["path"]))
        if item.get("kind") in {"directory", "symlink_directory"}:
            identity = directory_identity(path, f"linker input {path}")
        else:
            identity = dependency_identity(path, f"linker input {path}")
        if item.get("role") is not None:
            identity["role"] = item["role"]
        current.append(identity)
    return current


def capture_input_fingerprint(
    *,
    baseline: dict[str, Any],
    closure: dict[str, Any],
    patch: Path,
    provenance_path: Path,
    entries: Iterable[dict[str, Any]],
    patch_paths: set[str],
    preimage_root: Path,
    source_root: Path,
    support_archive: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Capture every source/dependency/link input used by the incremental build."""
    placeholder_archive = Path("<candidate-static-archive>")
    placeholder_output = Path("<candidate-dylib>")
    link_command, runtime_inputs = build_link_command(
        baseline, placeholder_archive, placeholder_output, support_archive
    )
    member_inputs: list[dict[str, Any]] = []
    for member in baseline["expected_members"]:
        record = baseline["records"][member]
        source = dependency_identity(record["source"], f"{member} source")
        depfile = dependency_identity(record["depfile"], f"{member} depfile")
        object_file = dependency_identity(record["object"], f"{member} object")
        dependencies = [
            dependency_identity(Path(str(item["path"])), f"{member} dependency")
            for item in closure["dependency_records"].get(member, [])
        ]
        member_inputs.append({
            "member": member,
            "source": source,
            "depfile": depfile,
            "object": object_file,
            "dependencies": dependencies,
            "command": list(record["command"]),
        })
    preimages: list[dict[str, Any]] = []
    for entry in entries:
        relative = Path(str(entry["path"]))
        if not bool(entry.get("preimage_present")):
            continue
        preimage = preimage_root / relative.name
        identity = dependency_identity(preimage, f"GPU0042 preimage {relative}")
        if identity["sha256"] != entry["preimage_sha256"]:
            raise CandidateBuildError(f"GPU0042 preimage changed before fingerprint: {relative}")
        preimages.append({"path": str(relative), "identity": identity})
    link_path = dependency_identity(baseline["link_path"], "GPU0041 link command")
    archive = dependency_identity(baseline["archive"], "GPU0041 archive")
    receipt = dependency_identity(baseline["receipt_path"], "GPU0041 receipt")
    contract = {
        "schema": "meomeoplayer.android-engine.gpu0042-input-fingerprint.v1",
        "baseline_commit": BASELINE_GFXSTREAM_COMMIT,
        "source_root": str(source_root),
        "source_commit": run_capture(["/usr/bin/git", "-C", str(source_root / PROJECT), "rev-parse", "HEAD"]).strip(),
        "patch": {"path": str(patch), "sha256": sha256_file(patch, "GPU0042 patch")},
        "provenance": {"path": str(provenance_path), "sha256": sha256_file(provenance_path, "GPU0042 provenance")},
        "inventory": [
            {
                "path": str(entry["path"]),
                "preimage_sha256": str(entry["preimage_sha256"]),
                "postimage_sha256": str(entry["postimage_sha256"]),
                "postimage_size_bytes": int(entry["postimage_size_bytes"]),
            }
            for entry in entries
        ],
        "preimages": preimages,
        "members": member_inputs,
        "link": {
            "command": [str(token) for token in link_command],
            "inputs": link_input_identities(runtime_inputs),
            "link_command_file": link_path,
            "archive": archive,
            "receipt": receipt,
        },
    }
    if support_archive is not None:
        contract["support_archive"] = support_archive_fingerprint(support_archive)
    return {"sha256": canonical_sha256(contract), "contract": contract}


def copy_regular(source: Path, destination: Path, label: str) -> None:
    regular(source, label)
    if destination.exists() or destination.is_symlink():
        raise CandidateBuildError(f"refusing to overwrite staged file: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, destination)
    regular(destination, f"staged {label}")


def stage_overlay(
    stage_root: Path,
    *,
    entries: list[dict[str, Any]],
    patch: Path,
    preimage_root: Path,
    baseline: dict[str, Any],
    closure: dict[str, Any],
    source_root: Path,
) -> dict[str, Any]:
    overlay_project = stage_root / "overlay" / PROJECT
    overlay_project.mkdir(parents=True, exist_ok=True)
    if not preimage_root.is_dir() or preimage_root.is_symlink():
        raise CandidateBuildError(f"GPU0042 preimage snapshot is not a directory: {preimage_root}")
    entry_by_path = {str(entry["path"]): entry for entry in entries}
    for relative, entry in entry_by_path.items():
        target = overlay_project / relative
        if entry["preimage_present"]:
            preimage = preimage_root / Path(relative).name
            regular(preimage, f"GPU0042 preimage {relative}")
            expected_preimage = ensure_hex(entry["preimage_sha256"], f"{relative}.preimage_sha256")
            actual_preimage = sha256_file(preimage, f"GPU0042 preimage {relative}")
            if actual_preimage != expected_preimage:
                raise CandidateBuildError(
                    f"GPU0042 preimage mismatch for {relative}: expected {expected_preimage}, got {actual_preimage}"
                )
            copy_regular(preimage, target, f"GPU0042 preimage {relative}")
        elif lexists(target):
            raise CandidateBuildError(f"new GPU0042 target unexpectedly exists before apply: {target}")

    check = subprocess.run(
        ["/usr/bin/git", "apply", "--check", "--whitespace=error", "-p1", str(patch)],
        cwd=overlay_project,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if check.returncode != 0:
        raise CandidateBuildError(
            "GPU0042 patch does not apply to the isolated preimage overlay:\n"
            + (check.stderr or check.stdout)
        )
    applied = subprocess.run(
        ["/usr/bin/git", "apply", "--whitespace=error", "-p1", str(patch)],
        cwd=overlay_project,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if applied.returncode != 0:
        raise CandidateBuildError(
            "GPU0042 patch failed in the isolated overlay:\n"
            + (applied.stderr or applied.stdout)
        )

    postimages = verify_overlay_inventory(overlay_project, entries)
    patch_paths = set(entry_by_path)
    copied_sources: list[dict[str, Any]] = []
    for member in closure["affected_members"]:
        record = baseline["records"][member]
        relative = closure["source_relative_paths"][member]
        source_target = overlay_project / relative
        if relative in patch_paths:
            # The patch application above is the sole source of these files.
            expected = entry_by_path[relative]["postimage_sha256"]
            if sha256_file(source_target, f"overlay source {relative}") != expected:
                raise CandidateBuildError(f"overlay source is not the recorded postimage: {relative}")
            copied_sources.append(
                {"member": member, "path": relative, "source": "patched_postimage"}
            )
            continue
        actual_source = sha256_file(record["source"], f"{member} source")
        if actual_source != record["source_sha256"]:
            raise CandidateBuildError(
                f"affected translation-unit source drifted before overlay: {record['source']}"
            )
        copy_regular(record["source"], source_target, f"affected source {relative}")
        copied_sources.append(
            {
                "member": member,
                "path": relative,
                "source": str(record["source"]),
                "sha256": actual_source,
                "size_bytes": record["source"].stat().st_size,
            }
        )
    # The direct source paths for all affected TUs are now mirrored.  This is
    # stronger than merely adding -I: quoted includes are resolved next to the
    # mirrored TU, so a changed host header cannot fall through to the shared
    # checkout accidentally.
    expected_sources = sorted({closure["source_relative_paths"][m] for m in closure["affected_members"]})
    for relative in expected_sources:
        target = overlay_project / relative
        regular(target, f"mirrored affected source {relative}")
    return {
        "project": str(overlay_project),
        "postimages": postimages,
        "mirrored_affected_sources": copied_sources,
        "include_roots": [str(overlay_project), str(overlay_project / "host")],
    }


def replace_option(tokens: list[str], option: str, value: str, label: str) -> None:
    try:
        index = tokens.index(option)
    except ValueError as exc:
        raise CandidateBuildError(f"{label} command has no {option!r}") from exc
    if index + 1 >= len(tokens):
        raise CandidateBuildError(f"{label} command has a dangling {option!r}")
    tokens[index + 1] = value


def compile_command(
    record: dict[str, Any],
    *,
    member: str,
    overlay_project: Path,
    output_root: Path,
    source_root: Path,
    closure: dict[str, Any],
    rebuild_all: bool,
) -> list[str]:
    tokens = list(record["command"])
    object_path = output_root / "objects" / member
    depfile_path = output_root / "objects" / f"{member}.d"
    replace_option(tokens, "-MT", str(object_path), member)
    replace_option(tokens, "-MF", str(depfile_path), member)
    replace_option(tokens, "-o", str(object_path), member)
    try:
        source_index = tokens.index("-c") + 1
    except ValueError as exc:
        raise CandidateBuildError(f"{member} compile command has no -c") from exc
    if source_index >= len(tokens):
        raise CandidateBuildError(f"{member} compile command has no source after -c")
    affected = member in closure["affected_members"]
    if affected:
        relative = Path(closure["source_relative_paths"][member])
        tokens[source_index] = str(overlay_project / relative)
    elif not rebuild_all:
        raise CandidateBuildError(f"unaffected member was scheduled without rebuild-all: {member}")
    if affected:
        insertion = next(
            (index for index, token in enumerate(tokens) if token == "-I" or token.startswith("-I") or token == "-isystem"),
            len(tokens),
        )
        tokens[insertion:insertion] = [f"-I{overlay_project}", f"-I{overlay_project / 'host'}"]
    return tokens


def architecture(path: Path) -> str:
    output = run_capture(["/usr/bin/lipo", "-archs", str(path)]).strip()
    if "arm64" not in output.split():
        raise CandidateBuildError(f"artifact is not arm64: {path} ({output})")
    return output


def resource_plan(
    baseline: dict[str, Any],
    closure: dict[str, Any],
    reuse: dict[str, Any],
    overlay: dict[str, Any],
    candidate_root: Path,
) -> dict[str, Any]:
    compile_members = (
        baseline["expected_members"]
        if not reuse["eligible"]
        else closure["affected_members"]
    )
    source_bytes = sum(
        int(item.get("size_bytes", 0)) for item in overlay["postimages"]
    ) + sum(
        # ``stage_overlay`` emits ``size_bytes`` for copied source files,
        # while the pre-stage accounting summary uses the more explicit
        # ``source_size_bytes`` name.  Accept both representations so the
        # reviewed plan and the build-time recheck measure the same bytes.
        int(item.get("source_size_bytes", item.get("size_bytes", 0)))
        for item in overlay["mirrored_affected_sources"]
        if item.get("source") != "patched_postimage"
    )
    object_bytes = sum(
        baseline["records"][member]["object_size_bytes"] for member in compile_members
    )
    reused_bytes = 0
    if reuse["eligible"]:
        reused_bytes = sum(
            baseline["records"][member]["object_size_bytes"]
            for member in closure["reused_members"]
        )
    archive_bytes = baseline["archive"].stat().st_size
    dylib_path = baseline["candidate"] / "build/backend-preserved-lineage-0041/lib64/libgfxstream_backend.dylib"
    dylib_bytes = dylib_path.stat().st_size if dylib_path.is_file() else archive_bytes
    # This is a conservative workspace estimate, not a hard-coded global
    # minimum.  It covers compiler scratch, logs, a complete archive, and the
    # relinked dylib while keeping the normal engine builder's policy untouched.
    estimated = source_bytes + object_bytes + reused_bytes + archive_bytes + dylib_bytes + 128 * 1024 * 1024
    required = estimated + max(64 * 1024 * 1024, estimated // 2)
    usage = shutil.disk_usage(candidate_root.parent)
    return {
        "candidate_parent": str(candidate_root.parent),
        "free_bytes": usage.free,
        "free_gib": round(usage.free / (1024**3), 3),
        "compile_members": list(compile_members),
        "compile_member_count": len(compile_members),
        "reused_member_count": len(closure["reused_members"]) if reuse["eligible"] else 0,
        "overlay_bytes": source_bytes,
        "compile_object_bytes": object_bytes,
        "reused_object_bytes": reused_bytes,
        "baseline_archive_bytes": archive_bytes,
        "baseline_dylib_bytes": dylib_bytes,
        "estimated_required_bytes": estimated,
        "required_free_bytes_with_headroom": required,
        "sufficient_for_plan": usage.free >= required,
    }


def revalidate_resource_plan(
    reviewed: dict[str, Any],
    *,
    baseline: dict[str, Any],
    closure: dict[str, Any],
    reuse: dict[str, Any],
    entries: Iterable[dict[str, Any]],
    patch_paths: set[str],
    candidate_root: Path,
) -> dict[str, Any]:
    """Recompute the disk decision at build time, including the 23-member fallback."""
    summary = overlay_resource_summary(baseline, closure, entries, patch_paths)
    current = resource_plan(baseline, closure, reuse, summary, candidate_root)
    structural_keys = (
        "compile_members",
        "compile_member_count",
        "reused_member_count",
        "overlay_bytes",
        "compile_object_bytes",
        "reused_object_bytes",
        "baseline_archive_bytes",
        "baseline_dylib_bytes",
        "estimated_required_bytes",
        "required_free_bytes_with_headroom",
    )
    for key in structural_keys:
        if current.get(key) != reviewed.get(key):
            raise CandidateBuildError(
                f"GPU0042 reviewed resource plan drifted for {key}: "
                f"reviewed={reviewed.get(key)!r} current={current.get(key)!r}"
            )
    return current


def resource_plan_binding(
    resource: dict[str, Any], reuse: dict[str, Any]
) -> dict[str, Any]:
    """Bind the selected incremental/fallback mode to the reviewed plan.

    Free bytes are intentionally excluded because they are re-read at the
    build decision.  The selected member set and estimate are included so a
    build cannot silently switch from the reviewed 14+9 plan to the 23-member
    fallback without re-running a plan and its acceptance review.
    """
    contract = {
        "schema": "meomeoplayer.android-engine.gpu0042-resource-binding.v1",
        "reuse_eligible": bool(reuse.get("eligible")),
        "compile_members": list(resource.get("compile_members", [])),
        "compile_member_count": resource.get("compile_member_count"),
        "reused_member_count": resource.get("reused_member_count"),
        "overlay_bytes": resource.get("overlay_bytes"),
        "compile_object_bytes": resource.get("compile_object_bytes"),
        "reused_object_bytes": resource.get("reused_object_bytes"),
        "baseline_archive_bytes": resource.get("baseline_archive_bytes"),
        "baseline_dylib_bytes": resource.get("baseline_dylib_bytes"),
        "estimated_required_bytes": resource.get("estimated_required_bytes"),
        "required_free_bytes_with_headroom": resource.get(
            "required_free_bytes_with_headroom"
        ),
    }
    return {"sha256": canonical_sha256(contract), "contract": contract}


def exported_symbols_list_paths(link_command: Iterable[str]) -> list[tuple[int, Path]]:
    """Extract the exact exported-symbols list arguments from a linker command.

    Clang accepts the Darwin linker option either as one ``-Wl`` token or as
    the option token followed by its path.  Keep this parser deliberately
    narrow: the candidate must bind exactly one absolute, regular list file
    and the original command tokens remain unchanged for relinking.
    """
    tokens = list(link_command)
    found: list[tuple[int, Path]] = []
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if token == "-Wl,-exported_symbols_list":
            if index + 1 >= len(tokens):
                raise CandidateBuildError(
                    "GPU0041 link command has a dangling exported-symbols list option"
                )
            found.append((index + 1, Path(tokens[index + 1])))
            index += 2
            continue
        if token.startswith("-Wl,"):
            options = token[4:].split(",")
            for option_index, option in enumerate(options):
                if option != "-exported_symbols_list":
                    continue
                if option_index + 1 >= len(options) or not options[option_index + 1]:
                    raise CandidateBuildError(
                        "GPU0041 link command has an inline exported-symbols list option "
                        "without a path"
                    )
                found.append((index, Path(options[option_index + 1])))
        index += 1
    if len(found) != 1:
        raise CandidateBuildError(
            "GPU0041 link command must contain exactly one exported-symbols list, "
            f"got {len(found)}"
        )
    path = found[0][1]
    if not path.is_absolute():
        raise CandidateBuildError(
            f"GPU0041 exported-symbols list must be an absolute path: {path}"
        )
    return found


def build_link_command(
    baseline: dict[str, Any],
    static_archive: Path,
    output: Path,
    support_archive: dict[str, Any] | Path | None = None,
) -> tuple[list[str], list[dict[str, Any]]]:
    """Create the retained link command and its fenced runtime inputs.

    Without an explicit support recipe, the historical command is preserved
    exactly and a missing linker input is rejected.  With one, only the two
    immutable historical paths in ``HISTORICAL_SUPPORT_ARCHIVES`` may be
    replaced; every other disappeared input remains a hard failure.
    """
    support = None
    if support_archive is not None:
        support = (
            load_support_archive_manifest(support_archive)
            if isinstance(support_archive, Path)
            else support_archive
        )
        if not isinstance(support, dict) or set(support.get("replacements", {})) != set(SUPPORT_ARCHIVE_ROLES):
            raise CandidateBuildError("GPU0042 support archive replacement set is incomplete")
    replacement_by_historical = (
        {
            item["historical_path"]: item
            for item in support["replacements"].values()
        }
        if support is not None
        else {}
    )
    tokens = list(baseline["link_command"])
    if support is not None:
        for historical_path in replacement_by_historical:
            count = sum(1 for token in tokens if token == historical_path)
            if count != 1:
                raise CandidateBuildError(
                    f"support recipe historical linker input must occur exactly once: "
                    f"{historical_path} (got {count})"
                )
    old_archive = str(baseline["archive"])
    occurrences = [index for index, token in enumerate(tokens) if token == old_archive]
    if len(occurrences) != 1:
        raise CandidateBuildError(
            f"GPU0041 link command must contain exactly one current static archive, got {len(occurrences)}"
        )
    tokens[occurrences[0]] = str(static_archive)
    for index, token in enumerate(tokens):
        replacement = replacement_by_historical.get(token)
        if replacement is not None:
            tokens[index] = str(replacement["fresh_path"])
    try:
        output_index = tokens.index("-o")
    except ValueError as exc:
        raise CandidateBuildError("GPU0041 link command has no -o") from exc
    if output_index + 1 >= len(tokens):
        raise CandidateBuildError("GPU0041 link command has dangling -o")
    old_output = tokens[output_index + 1]
    tokens[output_index + 1] = str(output)
    runtime_inputs: list[dict[str, Any]] = []
    exported_list_entries = exported_symbols_list_paths(baseline["link_command"])
    exported_list_path = exported_list_entries[0][1]
    exported_list_identity = dependency_identity(
        exported_list_path, "GPU0041 exported-symbols list"
    )
    exported_list_identity["role"] = "exported_symbols_list"
    runtime_inputs.append(exported_list_identity)
    exported_list_tokens = {str(exported_list_path)}
    for token in baseline["link_command"]:
        replacement = replacement_by_historical.get(token)
        if replacement is not None:
            replacement_path = Path(str(replacement["fresh_path"]))
            regular(replacement_path, f"fresh {replacement['role']} linker input")
            runtime_inputs.append(
                {
                    "path": str(replacement_path),
                    "kind": "regular",
                    "sha256": sha256_file(
                        replacement_path, f"fresh {replacement['role']} linker input"
                    ),
                    "role": f"fresh_support_archive:{replacement['role']}",
                }
            )
            continue
        if (
            not token.startswith("/")
            or token in {old_archive, old_output}
            or token in exported_list_tokens
        ):
            continue
        path = Path(token)
        if not lexists(path):
            raise CandidateBuildError(f"unrelated linker input disappeared: {path}")
        if path.is_symlink():
            resolved = path.resolve(strict=True)
            if resolved.is_file():
                runtime_inputs.append(
                    {
                        "path": token,
                        "kind": "symlink",
                        "link_target": os.readlink(path),
                        "resolved_path": str(resolved),
                        "sha256": sha256_file(resolved, f"resolved linker input {path}"),
                    }
                )
            elif resolved.is_dir():
                runtime_inputs.append(
                    {
                        "path": token,
                        "kind": "symlink_directory",
                        "link_target": os.readlink(path),
                        "resolved_path": str(resolved),
                    }
                )
            else:
                raise CandidateBuildError(f"resolved linker input is not file or directory: {path}")
        elif path.is_file():
            runtime_inputs.append(
                {"path": token, "kind": "regular", "sha256": sha256_file(path, "linker input")}
            )
        elif path.is_dir():
            runtime_inputs.append({"path": token, "kind": "directory"})
        else:
            raise CandidateBuildError(f"special linker input is not allowed: {path}")
    return tokens, runtime_inputs


def sign_and_validate_dylib(path: Path, baseline_contract: dict[str, Any], log: Path) -> dict[str, Any]:
    """Ad-hoc sign once, then require strict verification and the retained ABI."""
    regular(path, "GPU0042 relinked dylib before signing")
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open("a", encoding="utf-8") as stream:
        stream.write("$ " + shlex.join([
            str(CODESIGN_TOOL), "--force", "--sign", "-", "--timestamp=none", str(path)
        ]) + "\n")
        sign = subprocess.run(
            [str(CODESIGN_TOOL), "--force", "--sign", "-", "--timestamp=none", str(path)],
            text=True,
            stdout=stream,
            stderr=subprocess.STDOUT,
            check=False,
        )
        stream.write(f"# sign exit {sign.returncode}\n")
        if sign.returncode != 0:
            raise CandidateBuildError(f"GPU0042 ad-hoc codesign failed; inspect {log}")
        stream.write("$ " + shlex.join([
            str(CODESIGN_TOOL), "--verify", "--strict", "--verbose=2", str(path)
        ]) + "\n")
        verify = subprocess.run(
            [str(CODESIGN_TOOL), "--verify", "--strict", "--verbose=2", str(path)],
            text=True,
            stdout=stream,
            stderr=subprocess.STDOUT,
            check=False,
        )
        stream.write(f"# verify exit {verify.returncode}\n")
    if verify.returncode != 0:
        raise CandidateBuildError(f"GPU0042 strict code-sign verification failed; inspect {log}")
    observed = validate_macho_contract(path, baseline_contract, verify_signature=False)
    return {
        "strict_verify": True,
        "signing": "adhoc",
        "cdhash_full": observed["signature"]["CandidateCDHashFull"],
        "signature": observed["signature"],
        "load_commands": observed["load_commands"],
        "exports": observed["exports"],
        "architecture": observed["architecture"],
        "sha256": sha256_file(path, "GPU0042 signed dylib"),
    }


def run_rtld_now_probe(
    dylib: Path,
    *,
    expected_exports: list[str],
    runtime_inputs: Iterable[dict[str, Any]],
    work_root: Path,
) -> dict[str, Any]:
    """Load the actual candidate with RTLD_NOW|RTLD_LOCAL and resolve exports."""
    probe_root = work_root / "rtld-now-probe"
    probe_root.mkdir(parents=True, exist_ok=False)
    staged_backend = probe_root / dylib.name
    shutil.copy2(dylib, staged_backend)
    staged: list[dict[str, Any]] = []
    for item in runtime_inputs:
        path = Path(str(item["path"]))
        if not path.name.endswith(".dylib"):
            continue
        resolved = path.resolve(strict=True) if path.is_symlink() else path
        regular(resolved, f"RTLD_NOW runtime dependency {path}")
        destination = probe_root / resolved.name
        if not destination.exists():
            shutil.copy2(resolved, destination)
            staged.append({"name": resolved.name, "sha256": sha256_file(destination, resolved.name)})
    script = (
        "import ctypes, json, os, sys\n"
        "handle = ctypes.CDLL(sys.argv[1], mode=os.RTLD_NOW | os.RTLD_LOCAL)\n"
        "missing = []\n"
        "for symbol in json.loads(sys.argv[2]):\n"
        "    try: getattr(handle, symbol[1:] if symbol.startswith('_') else symbol)\n"
        "    except AttributeError: missing.append(symbol)\n"
        "print(json.dumps({'missing': missing, 'found_count': len(json.loads(sys.argv[2])) - len(missing)}))\n"
    )
    output = run_capture_with_environment(
        [sys.executable, "-c", script, str(staged_backend), json.dumps(expected_exports)],
        cwd=probe_root,
        environment={**os.environ, "DYLD_LIBRARY_PATH": str(probe_root)},
    )
    try:
        result = json.loads(output.strip().splitlines()[-1])
    except (json.JSONDecodeError, IndexError) as exc:
        raise CandidateBuildError("RTLD_NOW probe returned malformed JSON") from exc
    missing = result.get("missing")
    if not isinstance(missing, list) or missing:
        raise CandidateBuildError(f"RTLD_NOW/dlsym probe missed exports: {missing!r}")
    return {
        "status": "pass",
        "path": str(dylib),
        "load": "RTLD_NOW",
        "scope": "RTLD_LOCAL",
        "implementation": "ctypes.CDLL(mode=os.RTLD_NOW | os.RTLD_LOCAL)",
        "found_count": int(result.get("found_count", 0)),
        "missing": [],
        "staged_dependency_count": len(staged),
        "staged_dependencies": staged,
    }


def atomic_create_json(path: Path, record: dict[str, Any]) -> None:
    """Create a JSON receipt without replacing an existing path."""
    path.parent.mkdir(parents=True, exist_ok=True)
    if lexists(path):
        raise CandidateBuildError(f"refusing to overwrite existing receipt: {path}")
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    if lexists(temporary):
        raise CandidateBuildError(f"temporary receipt path already exists: {temporary}")
    temporary.write_text(
        json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    try:
        os.link(temporary, path)
    except FileExistsError as exc:
        raise CandidateBuildError(f"receipt appeared during create-only write: {path}") from exc
    finally:
        if lexists(temporary):
            temporary.unlink()


def prepare_plan(args: argparse.Namespace) -> dict[str, Any]:
    repository = repo_root()
    patch = args.patch.expanduser().resolve()
    provenance_path = args.provenance.expanduser().resolve()
    source_root = args.source_root.expanduser().resolve()
    baseline_candidate = args.baseline_candidate.expanduser().resolve()
    candidate_root = args.candidate_root.expanduser().resolve()
    support_archive = (
        load_support_archive_manifest(args.support_archive_manifest)
        if args.support_archive_manifest is not None
        else None
    )
    provenance, entries, patch_paths = load_contract(source_root, patch, provenance_path)
    baseline = load_baseline(
        baseline_candidate, source_root=source_root, patch_paths=patch_paths
    )
    closure = dependency_closure(baseline, patch_paths, source_root)
    reuse = reuse_proof(baseline, closure, patch_paths, source_root)
    input_fingerprint = capture_input_fingerprint(
        baseline=baseline,
        closure=closure,
        patch=patch,
        provenance_path=provenance_path,
        entries=entries,
        patch_paths=patch_paths,
        preimage_root=args.preimage_root.expanduser().resolve(),
        source_root=source_root,
        support_archive=support_archive,
    )
    with tempfile.TemporaryDirectory(prefix="meomeo-gpu0042-plan-") as temporary:
        overlay = stage_overlay(
            Path(temporary),
            entries=entries,
            patch=patch,
            preimage_root=args.preimage_root.expanduser().resolve(),
            baseline=baseline,
            closure=closure,
            source_root=source_root,
        )
        # The plan overlay is intentionally deleted when this read-only
        # operation returns.  Keep the receipt honest instead of publishing a
        # path that looks like a durable build input.
        plan_overlay = dict(overlay)
        plan_overlay["project"] = "<temporary-plan-overlay>/hardware/google/gfxstream"
        plan_overlay["include_roots"] = [
            "<temporary-plan-overlay>/hardware/google/gfxstream",
            "<temporary-plan-overlay>/hardware/google/gfxstream/host",
        ]
        plan_overlay["ephemeral"] = True
    resource = resource_plan(baseline, closure, reuse, plan_overlay, candidate_root)
    resource_binding = resource_plan_binding(resource, reuse)
    link_preview_output = candidate_root / "build/backend-preserved-lineage-0042/lib64/libgfxstream_backend.dylib"
    preview_archive = candidate_root / "build/backend-static-current-0042/archives/libgfxstream_backend_static.current0042.a"
    link_command, runtime_inputs = build_link_command(
        baseline, preview_archive, link_preview_output, support_archive
    )
    build_command = [
        sys.executable,
        str(Path(__file__).resolve()),
        "--build",
        "--engine-root",
        str(args.engine_root),
        "--baseline-candidate",
        str(baseline_candidate),
        "--preimage-root",
        str(args.preimage_root),
        "--candidate-root",
        str(candidate_root),
        "--jobs",
        str(args.jobs),
    ]
    if args.support_archive_manifest is not None:
        build_command.extend(
            ["--support-archive-manifest", str(args.support_archive_manifest)]
        )
    return {
        "schema": SCHEMA_PLAN,
        "status": "plan_ready",
        "candidate": "GPU0042",
        "patch": {
            "path": str(patch),
            "sha256": PATCH_SHA256,
            "provenance_path": str(provenance_path),
            "provenance_sha256": sha256_file(provenance_path, "GPU0042 provenance"),
            "baseline_commit": BASELINE_GFXSTREAM_COMMIT,
            "inventory_count": len(entries),
            "inventory_paths": sorted(patch_paths),
        },
        "source_inputs": {
            "engine_root": str(args.engine_root),
            "source_root": str(source_root),
            "gfxstream_project": str(source_root / PROJECT),
            "baseline_candidate": str(baseline_candidate),
            "external_checkout_commit": BASELINE_GFXSTREAM_COMMIT,
            "preimage_snapshot": str(args.preimage_root.expanduser().resolve()),
            "preimage_snapshot_is_external": True,
        },
        "postimage_overlay": {
            "all_10_files_verified": True,
            "mirrored_affected_translation_units": True,
            "include_roots": plan_overlay["include_roots"],
            "source_resolution_policy": "all 14 affected TUs are compiled from the mirror; quoted includes cannot fall through for patched host headers",
        },
        "dependency_closure": {
            "affected_count": closure["affected_count"],
            "affected_members": closure["affected_members"],
            "expected_affected_count": EXPECTED_AFFECTED_COUNT,
            "reused_members": closure["reused_members"],
            "source_relative_paths": closure["source_relative_paths"],
        },
        "reuse_proof": reuse,
        "input_fingerprint": input_fingerprint,
        "support_archive": (
            support_archive_fingerprint(support_archive)
            if support_archive is not None
            else None
        ),
        "resource_binding": resource_binding,
        "resource_plan": resource,
        "link_preview": {
            "output": str(link_preview_output),
            "static_archive": str(preview_archive),
            "unrelated_runtime_inputs": runtime_inputs,
            "command": shlex.join(link_command),
        },
        "build_command": shlex.join(build_command),
        "validation_limits": [
            "plan mode performs no compilation, archive creation, dylib relink, VM, ADB, GUI, or installation",
            "a reusable object is accepted only when its recorded source, depfile, object, and complete dependency hashes remain valid; otherwise all 23 members are rebuilt",
            "build mode recomputes the complete source/dependency/link fingerprint before staging and after compilation/link; any drift rejects the candidate",
            "build mode rechecks the reviewed disk estimate at the actual build decision, including the all-23-member fallback",
            "the selected incremental or all-23 fallback member set is bound to the reviewed resource-plan digest; a mode change rejects the build rather than spending unreviewed disk",
            "link.status=verified is written only after strict ad-hoc codesign, embedded LC_CODE_SIGNATURE, retained exports/load commands, RTLD_NOW|RTLD_LOCAL loading, and the postlink input fence pass",
            "candidate output is isolated and is not an installed or runtime-validated engine",
            "this driver does not change the normal engine builder or its free-space policy",
        ],
    }


def compile_one(
    member: str,
    command: list[str],
    *,
    cwd: Path,
    log: Path,
) -> dict[str, Any]:
    started = dt.datetime.now(dt.timezone.utc)
    result = run_logged(command, cwd=cwd, log=log)
    if result.returncode != 0:
        raise CandidateBuildError(
            f"compile failed for {member}; inspect {log} (exit {result.returncode})"
        )
    output = Path(command[command.index("-o") + 1])
    depfile = Path(command[command.index("-MF") + 1])
    regular(output, f"compiled object {member}")
    regular(depfile, f"compiled depfile {member}")
    arch = architecture(output)
    return {
        "member": member,
        "status": "compiled",
        "command": command,
        "command_string": shlex.join(command),
        "source": command[command.index("-c") + 1],
        "object": str(output),
        "depfile": str(depfile),
        "object_sha256": sha256_file(output, f"compiled object {member}"),
        "object_size_bytes": output.stat().st_size,
        "depfile_sha256": sha256_file(depfile, f"compiled depfile {member}"),
        "depfile_size_bytes": depfile.stat().st_size,
        "architecture": arch,
        "started_at": started.isoformat(),
        "finished_at": dt.datetime.now(dt.timezone.utc).isoformat(),
        "log": str(log),
    }


def build_candidate(args: argparse.Namespace, plan: dict[str, Any]) -> dict[str, Any]:
    repository = repo_root()
    patch = args.patch.expanduser().resolve()
    provenance_path = args.provenance.expanduser().resolve()
    source_root = args.source_root.expanduser().resolve()
    baseline_candidate = args.baseline_candidate.expanduser().resolve()
    candidate_root = args.candidate_root.expanduser().resolve()
    support_archive = (
        load_support_archive_manifest(args.support_archive_manifest)
        if args.support_archive_manifest is not None
        else None
    )
    if lexists(candidate_root):
        raise CandidateBuildError(
            f"candidate root already exists; create-only build refuses to replace it: {candidate_root}"
        )
    provenance, entries, patch_paths = load_contract(source_root, patch, provenance_path)
    baseline = load_baseline(
        baseline_candidate, source_root=source_root, patch_paths=patch_paths
    )
    closure = dependency_closure(baseline, patch_paths, source_root)
    reuse = reuse_proof(baseline, closure, patch_paths, source_root)
    reviewed_fingerprint = plan.get("input_fingerprint")
    if not isinstance(reviewed_fingerprint, dict) or not isinstance(
        reviewed_fingerprint.get("sha256"), str
    ):
        raise CandidateBuildError("GPU0042 build requires a fingerprinted read-only plan")
    input_fingerprint_before = capture_input_fingerprint(
        baseline=baseline,
        closure=closure,
        patch=patch,
        provenance_path=provenance_path,
        entries=entries,
        patch_paths=patch_paths,
        preimage_root=args.preimage_root.expanduser().resolve(),
        source_root=source_root,
        support_archive=support_archive,
    )
    if input_fingerprint_before["sha256"] != reviewed_fingerprint["sha256"]:
        raise CandidateBuildError(
            "GPU0042 source/dependency/link inputs changed after the reviewed plan"
        )
    reviewed_resource = plan.get("resource_plan")
    if not isinstance(reviewed_resource, dict):
        raise CandidateBuildError("GPU0042 plan has no reviewed resource estimate")
    current_resource = revalidate_resource_plan(
        reviewed_resource,
        baseline=baseline,
        closure=closure,
        reuse=reuse,
        entries=entries,
        patch_paths=patch_paths,
        candidate_root=candidate_root,
    )
    reviewed_resource_binding = plan.get("resource_binding")
    if not isinstance(reviewed_resource_binding, dict):
        raise CandidateBuildError("GPU0042 plan has no reviewed resource-mode binding")
    current_resource_binding = resource_plan_binding(current_resource, reuse)
    if current_resource_binding["sha256"] != reviewed_resource_binding.get("sha256"):
        raise CandidateBuildError(
            "GPU0042 incremental/fallback resource mode changed after the reviewed plan; "
            "rerun plan mode before building"
        )
    if not current_resource["sufficient_for_plan"]:
        raise CandidateBuildError(
            "insufficient free space for the reviewed GPU0042 estimate at build decision: "
            f"free={current_resource['free_bytes']} "
            f"required={current_resource['required_free_bytes_with_headroom']}"
        )
    candidate_root.parent.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix=f".{candidate_root.name}.staging-", dir=candidate_root.parent))
    try:
        overlay = stage_overlay(
            stage,
            entries=entries,
            patch=patch,
            preimage_root=args.preimage_root.expanduser().resolve(),
            baseline=baseline,
            closure=closure,
            source_root=source_root,
        )
        input_fingerprint_staged = capture_input_fingerprint(
            baseline=baseline,
            closure=closure,
            patch=patch,
            provenance_path=provenance_path,
            entries=entries,
            patch_paths=patch_paths,
            preimage_root=args.preimage_root.expanduser().resolve(),
            source_root=source_root,
            support_archive=support_archive,
        )
        if input_fingerprint_staged["sha256"] != input_fingerprint_before["sha256"]:
            raise CandidateBuildError(
                "GPU0042 source/dependency/link inputs changed while staging the overlay"
            )
        static_root = stage / "build/backend-static-current-0042"
        objects_root = static_root / "objects"
        logs_root = stage / "logs"
        objects_root.mkdir(parents=True, exist_ok=True)
        compile_members = baseline["expected_members"] if not reuse["eligible"] else closure["affected_members"]
        reused_records: list[dict[str, Any]] = []
        if reuse["eligible"]:
            for member in closure["reused_members"]:
                record = baseline["records"][member]
                destination = objects_root / member
                dep_destination = objects_root / f"{member}.d"
                copy_regular(record["object"], destination, f"reused object {member}")
                copy_regular(record["depfile"], dep_destination, f"reused depfile {member}")
                if sha256_file(destination, f"reused object {member}") != record["object_sha256"]:
                    raise CandidateBuildError(f"reused object hash changed while staging: {member}")
                reused_records.append(
                    {
                        "member": member,
                        "status": "reused_verified",
                        "object": str(destination),
                        "depfile": str(dep_destination),
                        "object_sha256": record["object_sha256"],
                        "depfile_sha256": record["depfile_sha256"],
                    }
                )

        compile_tasks: list[tuple[str, list[str]]] = []
        for member in compile_members:
            command = compile_command(
                baseline["records"][member],
                member=member,
                overlay_project=Path(overlay["project"]),
                output_root=static_root,
                source_root=source_root,
                closure=closure,
                rebuild_all=not reuse["eligible"],
            )
            compile_tasks.append((member, command))
        compile_records: list[dict[str, Any]] = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as executor:
            futures = {
                executor.submit(
                    compile_one,
                    member,
                    command,
                    cwd=source_root,
                    log=logs_root / f"{member}.log",
                ): member
                for member, command in compile_tasks
            }
            for future in concurrent.futures.as_completed(futures):
                compile_records.append(future.result())
        compile_records.sort(key=lambda item: baseline["expected_members"].index(item["member"]))
        depfile_contract = verify_compiled_postimage_dependencies(
            compile_records,
            overlay_project=Path(overlay["project"]),
            entries=entries,
            affected_members=set(closure["affected_members"]),
        )
        input_fingerprint_after_compile = capture_input_fingerprint(
            baseline=baseline,
            closure=closure,
            patch=patch,
            provenance_path=provenance_path,
            entries=entries,
            patch_paths=patch_paths,
            preimage_root=args.preimage_root.expanduser().resolve(),
            source_root=source_root,
            support_archive=support_archive,
        )
        if input_fingerprint_after_compile["sha256"] != input_fingerprint_before["sha256"]:
            raise CandidateBuildError(
                "GPU0042 source/dependency/link inputs changed during compilation"
            )
        all_object_records = {item["member"]: item for item in reused_records + compile_records}
        if set(all_object_records) != set(baseline["expected_members"]):
            raise CandidateBuildError("candidate object set is not exactly the 23-member baseline")
        for member in baseline["expected_members"]:
            regular(objects_root / member, f"candidate object {member}")
            architecture(objects_root / member)

        archive_root = static_root / "archives"
        archive_root.mkdir(parents=True, exist_ok=True)
        archive = archive_root / "libgfxstream_backend_static.current0042.a"
        object_paths = [str(objects_root / member) for member in baseline["expected_members"]]
        ar_result = run_logged(
            ["/usr/bin/ar", "qc", str(archive), *object_paths],
            cwd=source_root,
            log=logs_root / "archive.log",
        )
        if ar_result.returncode != 0:
            raise CandidateBuildError("ar failed; inspect archive.log")
        ranlib_result = run_logged(
            ["/usr/bin/ranlib", str(archive)],
            cwd=source_root,
            log=logs_root / "archive.log",
        )
        if ranlib_result.returncode != 0:
            raise CandidateBuildError("ranlib failed; inspect archive.log")
        input_fingerprint_before_link = capture_input_fingerprint(
            baseline=baseline,
            closure=closure,
            patch=patch,
            provenance_path=provenance_path,
            entries=entries,
            patch_paths=patch_paths,
            preimage_root=args.preimage_root.expanduser().resolve(),
            source_root=source_root,
            support_archive=support_archive,
        )
        if input_fingerprint_before_link["sha256"] != input_fingerprint_before["sha256"]:
            raise CandidateBuildError(
                "GPU0042 source/dependency/link inputs changed before relink"
            )
        archive_listed = verify_member_order(
            archive_members(archive), baseline["expected_members"], "GPU0042 archive"
        )
        preserved_root = stage / "build/backend-preserved-lineage-0042/lib64"
        preserved_root.mkdir(parents=True, exist_ok=True)
        dylib = preserved_root / "libgfxstream_backend.dylib"
        link_command, runtime_inputs = build_link_command(
            baseline, archive, dylib, support_archive
        )
        link_result = run_logged(
            link_command,
            cwd=baseline["link_path"].parent,
            log=logs_root / "link.log",
        )
        if link_result.returncode != 0:
            raise CandidateBuildError("dylib relink failed; inspect link.log")
        regular(dylib, "GPU0042 relinked dylib")
        signature_contract = sign_and_validate_dylib(
            dylib,
            baseline["macho_contract"],
            logs_root / "codesign.log",
        )
        # Keep the probe outside the candidate tree.  The copied @rpath
        # libraries are disposable test inputs and must never become part of
        # the published engine package.
        with tempfile.TemporaryDirectory(
            prefix="meomeo-gpu0042-rtld-", dir=stage.parent
        ) as rtld_workspace:
            rtld_probe = run_rtld_now_probe(
                dylib,
                expected_exports=baseline["macho_contract"]["exports"],
                runtime_inputs=runtime_inputs,
                work_root=Path(rtld_workspace),
            )
        input_fingerprint_postlink = capture_input_fingerprint(
            baseline=baseline,
            closure=closure,
            patch=patch,
            provenance_path=provenance_path,
            entries=entries,
            patch_paths=patch_paths,
            preimage_root=args.preimage_root.expanduser().resolve(),
            source_root=source_root,
            support_archive=support_archive,
        )
        if input_fingerprint_postlink["sha256"] != input_fingerprint_before["sha256"]:
            raise CandidateBuildError(
                "GPU0042 source/dependency/link inputs changed after relink/signature/load probes"
            )
        dylib_arch = signature_contract["architecture"]
        final_dylib_path = candidate_root / dylib.relative_to(stage)
        signature_contract["path"] = str(final_dylib_path)
        rtld_probe["path"] = str(final_dylib_path)
        input_fence = {
            "plan_sha256": reviewed_fingerprint["sha256"],
            "before_build_sha256": input_fingerprint_before["sha256"],
            "after_staging_sha256": input_fingerprint_staged["sha256"],
            "after_compile_sha256": input_fingerprint_after_compile["sha256"],
            "before_relink_sha256": input_fingerprint_before_link["sha256"],
            "postlink_sha256": input_fingerprint_postlink["sha256"],
            "all_equal": len({
                reviewed_fingerprint["sha256"],
                input_fingerprint_before["sha256"],
                input_fingerprint_staged["sha256"],
                input_fingerprint_after_compile["sha256"],
                input_fingerprint_before_link["sha256"],
                input_fingerprint_postlink["sha256"],
            }) == 1,
            "contract": input_fingerprint_postlink["contract"],
        }
        receipt: dict[str, Any] = {
            "schema": SCHEMA_RECEIPT,
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "candidate": "GPU0042",
            "created_at": dt.datetime.now(dt.timezone.utc).isoformat(),
            "patch": {
                "path": str(patch),
                "sha256": PATCH_SHA256,
                "provenance_path": str(provenance_path),
                "provenance_sha256": sha256_file(provenance_path, "GPU0042 provenance"),
                "inventory": overlay["postimages"],
            },
            "source_inputs": {
                "engine_root": str(args.engine_root),
                "source_root": str(source_root),
                "gfxstream_commit": BASELINE_GFXSTREAM_COMMIT,
                "baseline_candidate": str(baseline_candidate),
                "preimage_snapshot": str(args.preimage_root.expanduser().resolve()),
            },
            "support_archive": (
                support_archive_fingerprint(support_archive)
                if support_archive is not None
                else None
            ),
            "replacement_not_historical_restoration": support_archive is not None,
            "dependency_closure": closure,
            "reuse_proof": reuse,
            "input_fence": input_fence,
            "resource_binding": {
                "reviewed": reviewed_resource_binding,
                "observed": current_resource_binding,
                "build_decision": current_resource,
            },
            "overlay": overlay,
            "compile_results": reused_records + compile_records,
            "depfile_contract": depfile_contract,
            "archive": {
                "path": str(archive),
                "sha256": sha256_file(archive, "GPU0042 archive"),
                "size_bytes": archive.stat().st_size,
                "members": archive_listed,
                "member_count": len(archive_listed),
                "status": "verified",
            },
            "link": {
                "path": str(final_dylib_path),
                "sha256": signature_contract["sha256"],
                "size_bytes": dylib.stat().st_size,
                "architecture": dylib_arch,
                "command": shlex.join(link_command),
                "unrelated_runtime_inputs": runtime_inputs,
                "signature": signature_contract,
                "rtld_now_probe": rtld_probe,
                "status": "verified",
            },
            "toolchain": {
                "jobs": args.jobs,
                "compiler_commands_from": str(baseline["receipt_path"]),
                "sdk": "/Applications/Xcode-beta.app/Contents/Developer",
            },
            "verification": {
                "all_10_postimages_match": True,
                "affected_translation_units_mirrored": True,
                "archive_member_order_match": True,
                "archive_members": len(archive_listed),
                "compiled_postimage_dependencies": depfile_contract["all_10_postimages_used"],
                "adhoc_codesign_strict_verify": signature_contract["strict_verify"],
                "macho_load_command_contract": True,
                "rtld_now_dlsym": rtld_probe["status"] == "pass",
                "input_fence_all_equal": input_fence["all_equal"],
                "full_engine_build": False,
                "vm_adb_gui_performed": False,
                "installed": False,
                "software_rendering_fallback": False,
            },
        }
        staged_receipt = stage / "candidate-receipt.json"
        staged_receipt.write_text(
            json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        if lexists(candidate_root):
            raise CandidateBuildError("candidate root appeared before publish; refusing replacement")
        os.replace(stage, candidate_root)
        stage = candidate_root
        receipt["candidate_root"] = str(candidate_root)
        # Update the receipt in the newly published, otherwise create-only,
        # candidate directory.  The path did not exist before this build.
        (candidate_root / "candidate-receipt.json").write_text(
            json.dumps(receipt, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        if args.receipt is not None:
            atomic_create_json(args.receipt.expanduser().resolve(), receipt)
        return receipt
    except Exception:
        # Keep the staging directory for post-mortem logs.  It is outside the
        # accepted candidate path and is never mistaken for a release artifact.
        raise


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", action="store_true", help="compile/archive/relink; plan is the default")
    parser.add_argument("--engine-root", type=Path, default=DEFAULT_ENGINE_ROOT)
    parser.add_argument("--source-root", type=Path, default=None, help="AOSP source root; defaults to ENGINE_ROOT/source")
    parser.add_argument("--baseline-candidate", type=Path, default=None)
    parser.add_argument("--candidate-root", type=Path, default=None)
    parser.add_argument("--preimage-root", type=Path, default=DEFAULT_PREIMAGE_ROOT)
    parser.add_argument("--patch", type=Path, default=repo_root() / PATCH_RELATIVE)
    parser.add_argument("--provenance", type=Path, default=repo_root() / PROVENANCE_RELATIVE)
    parser.add_argument("--receipt", type=Path, default=None, help="optional external create-only receipt path (build mode)")
    parser.add_argument(
        "--support-archive-manifest",
        type=Path,
        default=None,
        help="validated create-only fresh support recipe for the two reclaimed linker archives",
    )
    parser.add_argument(
        "--create-support-archive-manifest",
        type=Path,
        default=None,
        help="create a fresh support recipe and refuse to replace an existing path",
    )
    parser.add_argument("--gl-server-receipt", type=Path, default=None)
    parser.add_argument("--gles2-receipt", type=Path, default=None)
    parser.add_argument("--plan-output", type=Path, default=None, help="write the read-only plan to this path")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args(argv)
    args.engine_root = args.engine_root.expanduser().resolve()
    if args.source_root is None:
        args.source_root = args.engine_root / "source"
    args.source_root = args.source_root.expanduser().resolve()
    if args.baseline_candidate is None:
        args.baseline_candidate = args.engine_root / "candidates" / BASELINE_CANDIDATE_NAME
    args.baseline_candidate = args.baseline_candidate.expanduser().resolve()
    if args.candidate_root is None:
        args.candidate_root = args.engine_root / "candidates" / DEFAULT_CANDIDATE_NAME
    args.candidate_root = args.candidate_root.expanduser().resolve()
    if args.support_archive_manifest is not None:
        args.support_archive_manifest = args.support_archive_manifest.expanduser().resolve()
    if args.create_support_archive_manifest is not None:
        args.create_support_archive_manifest = args.create_support_archive_manifest.expanduser().resolve()
    if args.gl_server_receipt is not None:
        args.gl_server_receipt = args.gl_server_receipt.expanduser().resolve()
    if args.gles2_receipt is not None:
        args.gles2_receipt = args.gles2_receipt.expanduser().resolve()
    # Keep the requested ``--support-archive-manifest`` spelling useful for a
    # one-shot create-only recipe as well.  With both fresh receipts present,
    # the path is unambiguously an output; without them it is a read-only
    # manifest consumed by plan/build mode.
    if (
        args.create_support_archive_manifest is None
        and args.support_archive_manifest is not None
        and args.gl_server_receipt is not None
        and args.gles2_receipt is not None
    ):
        args.create_support_archive_manifest = args.support_archive_manifest
        args.support_archive_manifest = None
    if args.create_support_archive_manifest is not None:
        if args.build:
            parser.error("--create-support-archive-manifest cannot be combined with --build")
        if args.support_archive_manifest is not None:
            parser.error("--create-support-archive-manifest cannot be combined with --support-archive-manifest")
        if args.gl_server_receipt is None or args.gles2_receipt is None:
            parser.error("manifest creation requires --gl-server-receipt and --gles2-receipt")
    elif args.gl_server_receipt is not None or args.gles2_receipt is not None:
        parser.error("receipt inputs require --create-support-archive-manifest")
    if args.jobs < 1 or args.jobs > 64:
        parser.error("--jobs must be between 1 and 64")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        if args.create_support_archive_manifest is not None:
            record = create_support_archive_manifest(
                args.create_support_archive_manifest,
                gl_server_receipt=args.gl_server_receipt,
                gles2_receipt=args.gles2_receipt,
            )
            sys.stdout.write(json.dumps(record, indent=2, sort_keys=True) + "\n")
            return 0
        plan = prepare_plan(args)
        if not args.build:
            output = json.dumps(plan, indent=2, sort_keys=True) + "\n"
            if args.plan_output is not None:
                atomic_create_json(args.plan_output.expanduser().resolve(), plan)
            sys.stdout.write(output)
            return 0
        if not plan["resource_plan"]["sufficient_for_plan"]:
            raise CandidateBuildError(
                "insufficient free space for the measured candidate estimate: "
                f"free={plan['resource_plan']['free_bytes']} "
                f"required={plan['resource_plan']['required_free_bytes_with_headroom']}"
            )
        receipt = build_candidate(args, plan)
        sys.stdout.write(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        return 0
    except CandidateBuildError as exc:
        print(f"GPU0042 candidate build rejected: {exc}", file=sys.stderr)
        return 2
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"GPU0042 candidate build failed: {exc}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
