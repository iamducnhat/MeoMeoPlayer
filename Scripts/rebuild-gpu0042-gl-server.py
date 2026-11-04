#!/usr/bin/env python3
"""Rebuild only the GFXstream GL server archive in a new candidate directory.

This is deliberately narrower than an Android emulator build.  It consumes the
retained private Ninja recipes, normalizes them with the accepted macOS 27
toolchain policy, compiles the twenty GL server translation units serially, and
creates a new archive.  It never writes an accepted candidate or the historical
new0021 path.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


ENGINE = Path("/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine")
PRIVATE_NINJA = ENGINE / "build/private-ninja-commands-20261017.txt"
SDK = Path(
    "/Applications/Xcode-beta.app/Contents/Developer/Platforms/"
    "MacOSX.platform/Developer/SDKs/MacOSX27.0.sdk"
)
CANONICAL_SOURCE = ENGINE / "source"
OLD_OVERLAY = ENGINE / "candidates/new0021-gpu-compose-blit-diagnostics-20261022/source/gfxstream"
PATCH_FILE = Path(
    "/Users/nguyenducnhat/Documents/ChatGPT/AndroidEmulator/"
    "NativeRuntime/AndroidEngine/patches/new0021-gpu-compose-blit-diagnostics.patch"
)
SCRIPT_PATH = Path(__file__).resolve()

DEFAULT_CANDIDATE = ENGINE / "candidates/new0021-gl-server-rebuild-20261025"
FREE_GUARD_BYTES = 500 * 1024 * 1024
MAX_INCREMENT_BYTES = 500 * 1024 * 1024

TARGET_FILES = [
    "buffer_gl.cpp",
    "color_buffer_gl.cpp",
    "compositor_gl.cpp",
    "debug_gl.cpp",
    "display_gl.cpp",
    "display_surface_gl.cpp",
    "emulated_egl_config.cpp",
    "emulated_egl_context.cpp",
    "emulated_egl_fence_sync.cpp",
    "emulated_egl_image.cpp",
    "emulated_egl_window_surface.cpp",
    "emulation_gl.cpp",
    "gles_version_detector.cpp",
    "pixel_read_formats.cpp",
    "post_worker_gl.cpp",
    "readback_worker_gl.cpp",
    "render_thread_info_gl.cpp",
    "texture_draw.cpp",
    "texture_resize.cpp",
    "yuv_converter.cpp",
]

PATCHED_FILES = {
    "color_buffer_gl.cpp",
    "compositor_gl.cpp",
    "texture_draw.cpp",
}
OVERLAY_FILES = [*sorted(PATCHED_FILES), "meomeo_gpu_diagnostics.h"]

EXPECTED_BASE_SHA = {
    "color_buffer_gl.cpp": "f9ab769e5d08f142519316d0a94bcd94188898eec68b46da9f6bf24dce4a9cc0",
    "compositor_gl.cpp": "4952dbec7b072d6da4435ba0433fb230b770e487ea6b3b330753f0e20243b956",
    "texture_draw.cpp": "99ab594d1b4fb235ce14513e1eeaacaad2f19746da3167b7ddce6f0ea42eb94a",
}

EXPECTED_POSTIMAGE_SHA = {
    "color_buffer_gl.cpp": "7cbab50cae0c7a859aa39ae0d5f661f06a068f1f833a9395c33c7b0cd12e31fc",
    "compositor_gl.cpp": "ab828d03622b16437c1f01085e55139d7e26c17d95158972a4724301f0c4e2f9",
    "texture_draw.cpp": "8b8ee75df801c183529defdcb9bf68ac8ffb393dd30231aa3c3d145192b43029",
    "meomeo_gpu_diagnostics.h": "e719554af59ea219775526cf03a55808f2f108dce4e5d257ffb8706b47406207",
}

HISTORICAL_ARCHIVE = {
    "path": str(
        ENGINE
        / "candidates/new0021-gpu-compose-blit-diagnostics-20261022/build/libgfxstream-gl-server.a"
    ),
    "size_bytes": 11_495_968,
    "sha256": "441b2321bbfb21e200ca49b61a488e7e7a4a85166de2a9dbb16b23e103c673dd",
    "available": False,
}


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def file_record(path: Path, *, logical_path: str | None = None) -> dict[str, Any]:
    if not path.is_file() or path.is_symlink():
        raise RuntimeError(f"expected regular file: {path}")
    return {
        "path": logical_path or str(path),
        "physical_path": str(path),
        "size_bytes": path.stat().st_size,
        "sha256": sha256(path),
    }


def df_available_bytes(path: Path) -> int:
    output = subprocess.check_output(["/bin/df", "-Pk", str(path)], text=True)
    rows = [line.split() for line in output.splitlines() if line.strip()]
    if len(rows) < 2 or len(rows[-1]) < 4:
        raise RuntimeError(f"could not parse df output for {path}")
    return int(rows[-1][3]) * 1024


def available_sample(path: Path) -> dict[str, int]:
    stat = shutil.disk_usage(path)
    return {
        "df_available_bytes": df_available_bytes(path),
        "shutil_available_bytes": stat.free,
        "guard_basis_bytes": min(df_available_bytes(path), stat.free),
    }


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def parse_recipes() -> tuple[dict[str, list[str]], list[str], dict[str, str]]:
    compile_commands: dict[str, list[str]] = {}
    archive_members: list[str] = []
    raw_lines: dict[str, str] = {}
    for line_number, line in enumerate(PRIVATE_NINJA.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        if "gfxstream-gl-server.dir/" in line and " -c " in line:
            tokens = shlex.split(line)
            compiler = next(
                (
                    index
                    for index, token in enumerate(tokens)
                    if token.endswith("/build/objs/toolchain/g++")
                    or token.endswith("/build/objs/toolchain/gcc")
                ),
                None,
            )
            if compiler is None:
                continue
            command = tokens[compiler:]
            if "&&" in command:
                command = command[: command.index("&&")]
            if "-c" not in command or "-o" not in command:
                continue
            output = command[command.index("-o") + 1]
            if "gfxstream-gl-server.dir/" not in output:
                continue
            member = Path(output).name
            if member in compile_commands:
                raise RuntimeError(f"duplicate compile recipe for {member}")
            compile_commands[member] = command
            raw_lines[member] = f"line:{line_number} sha256:{hashlib.sha256(line.encode()).hexdigest()}"
            continue

        if "libgfxstream-gl-server.a" not in line or "/ar" not in line:
            continue
        tokens = shlex.split(line)
        ar_index = next((index for index, token in enumerate(tokens) if token.endswith("/ar")), None)
        if ar_index is None or ar_index + 2 >= len(tokens):
            continue
        if tokens[ar_index + 1] != "qc" or Path(tokens[ar_index + 2]).name != "libgfxstream-gl-server.a":
            continue
        members = [token for token in tokens[ar_index + 3 :] if token.endswith(".o")]
        if "&&" in members:
            members = members[: members.index("&&")]
        if archive_members and archive_members != members:
            raise RuntimeError("multiple inconsistent archive recipes for libgfxstream-gl-server.a")
        archive_members = members

    expected_compile_members = [f"{name}.o" for name in TARGET_FILES]
    if sorted(compile_commands) != sorted(expected_compile_members):
        raise RuntimeError(
            "private Ninja compile recipe set mismatch: "
            f"expected {expected_compile_members}, got {sorted(compile_commands)}"
        )
    if [Path(member).name for member in archive_members] != [f"{name}.o" for name in TARGET_FILES]:
        raise RuntimeError("private Ninja archive member order mismatch")
    return compile_commands, archive_members, raw_lines


def normalize_compile(
    command: list[str],
    output: Path,
    depfile: Path,
    source: Path,
) -> list[str]:
    original_source = command[command.index("-c") + 1]
    toolchain = next(
        (
            token
            for token in command
            if token.endswith("/build/objs/toolchain/g++")
            or token.endswith("/build/objs/toolchain/gcc")
        ),
        "",
    )
    driver = ["xcrun", "clang" if toolchain.endswith("/gcc") or original_source.endswith((".c", ".m")) else "clang++"]
    normalized: list[str] = []
    index = 0
    while index < len(command):
        token = command[index]
        if token.endswith("/build/objs/toolchain/g++") or token.endswith("/build/objs/toolchain/gcc"):
            normalized.extend(driver)
        elif token == "-isysroot" and index + 1 < len(command):
            normalized.extend([token, str(SDK)])
            index += 1
        elif token == "-o" and index + 1 < len(command):
            normalized.extend([token, str(output)])
            index += 1
        elif token == "-MF" and index + 1 < len(command):
            normalized.extend([token, str(depfile)])
            index += 1
        elif token == "-c" and index + 1 < len(command):
            normalized.extend([token, str(source)])
            index += 1
        else:
            normalized.append(token)
        index += 1
    if normalized[:2] != driver:
        raise RuntimeError(f"compiler normalization failed: {normalized[:3]}")
    if any(token in {":", "&&", "||", ";"} for token in normalized):
        raise RuntimeError("shell operator leaked into compile argv")
    return normalized


def run_logged(command: list[str], log_path: Path, cwd: Path) -> tuple[int, float]:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with log_path.open("w", encoding="utf-8") as log:
        log.write("$ " + shlex.join(command) + "\n")
        log.flush()
        result = subprocess.run(command, cwd=cwd, stdout=log, stderr=subprocess.STDOUT, check=False)
    return result.returncode, time.monotonic() - started


def source_manifest(canonical_root: Path, overlay_root: Path) -> list[dict[str, Any]]:
    rows: list[dict[str, Any]] = []
    logical_prefix = Path("hardware/google/gfxstream/host/gl")
    for name in TARGET_FILES:
        canonical = canonical_root / logical_prefix / name
        if name in PATCHED_FILES:
            source = overlay_root / logical_prefix / name
            row = file_record(source, logical_path=str(logical_prefix / name))
            row.update({"canonical_sha256": sha256(canonical), "source_role": "postimage-overlay"})
        else:
            source = canonical
            row = file_record(source, logical_path=str(logical_prefix / name))
            row.update({"canonical_sha256": row["sha256"], "source_role": "canonical"})
        rows.append(row)
    return rows


def ordered_manifest_hash(rows: list[dict[str, Any]]) -> str:
    payload = "".join(
        f"{row['path']}\0{row['size_bytes']}\0{row['sha256']}\n" for row in rows
    ).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def verify_canonical_unchanged(before: list[dict[str, Any]]) -> list[dict[str, Any]]:
    after: list[dict[str, Any]] = []
    root = CANONICAL_SOURCE / "hardware/google/gfxstream/host/gl"
    for row in before:
        path = root / Path(row["path"]).name
        after.append(file_record(path, logical_path=row["path"]))
    if [(x["path"], x["sha256"]) for x in after] != [
        (x["path"], x["sha256"]) for x in before
    ]:
        raise RuntimeError("canonical GL source changed during rebuild")
    return after


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", type=Path, default=DEFAULT_CANDIDATE)
    args = parser.parse_args()
    candidate: Path = args.candidate
    if candidate.exists() or candidate.is_symlink():
        raise RuntimeError(f"new candidate path already exists: {candidate}")
    if not PRIVATE_NINJA.is_file() or PRIVATE_NINJA.is_symlink():
        raise RuntimeError(f"private Ninja graph is not a regular file: {PRIVATE_NINJA}")
    if not PATCH_FILE.is_file() or PATCH_FILE.is_symlink():
        raise RuntimeError(f"patch is not a regular file: {PATCH_FILE}")
    if not SDK.exists():
        raise RuntimeError(f"SDK is unavailable: {SDK}")

    start_time = utc_now()
    script_sha_before = sha256(SCRIPT_PATH)
    free_before = available_sample(candidate.parent)
    if free_before["guard_basis_bytes"] < FREE_GUARD_BYTES:
        raise RuntimeError(f"free-space guard failed before candidate creation: {free_before}")

    canonical_gl = CANONICAL_SOURCE / "hardware/google/gfxstream/host/gl"
    old_gl = OLD_OVERLAY / "hardware/google/gfxstream/host/gl"
    for name, expected in EXPECTED_POSTIMAGE_SHA.items():
        source = old_gl / name
        if sha256(source) != expected:
            raise RuntimeError(f"retained postimage hash mismatch for {name}")
    for name, expected in EXPECTED_BASE_SHA.items():
        source = canonical_gl / name
        if sha256(source) != expected:
            raise RuntimeError(f"canonical preimage hash mismatch for {name}")

    compile_recipes, archive_recipe_members, raw_line_records = parse_recipes()
    before_rows = []
    for name in TARGET_FILES:
        path = canonical_gl / name
        before_rows.append(file_record(path, logical_path=f"hardware/google/gfxstream/host/gl/{name}"))
    before_manifest_hash = ordered_manifest_hash(before_rows)

    # Candidate-owned directories are the only paths created by this runner.
    overlay_gl = candidate / "source-overlay/gfxstream/hardware/google/gfxstream/host/gl"
    build_root = candidate / "build"
    objects = build_root / "objects/libgfxstream-gl-server"
    logs = build_root / "logs/libgfxstream-gl-server"
    archive = build_root / "libgfxstream-gl-server.a"
    candidate.mkdir(parents=True)
    overlay_gl.mkdir(parents=True)
    objects.mkdir(parents=True)
    logs.mkdir(parents=True)
    for name in OVERLAY_FILES:
        shutil.copy2(old_gl / name, overlay_gl / name, follow_symlinks=False)
    overlay_rows = [file_record(overlay_gl / name, logical_path=f"hardware/google/gfxstream/host/gl/{name}") for name in OVERLAY_FILES]
    if {row["path"].rsplit("/", 1)[-1]: row["sha256"] for row in overlay_rows} != EXPECTED_POSTIMAGE_SHA:
        raise RuntimeError("candidate overlay hash verification failed")

    write_json(candidate / "source-overlay-manifest.json", {
        "schema": "meomeoplayer.gfxstream-gl-server-source-overlay.v1",
        "created_at_utc": utc_now(),
        "patch": file_record(PATCH_FILE),
        "files": overlay_rows,
    })
    write_json(candidate / "source-manifest-before.json", {
        "schema": "meomeoplayer.gfxstream-gl-server-source-manifest.v1",
        "files": before_rows,
        "ordered_manifest_sha256": before_manifest_hash,
    })

    compile_records: list[dict[str, Any]] = []
    try:
        for index, name in enumerate(TARGET_FILES):
            member = f"{name}.o"
            raw = compile_recipes[member]
            canonical_source = canonical_gl / name
            source = overlay_gl / name if name in PATCHED_FILES else canonical_source
            output = objects / f"{index:03d}-{member}"
            depfile = objects / f"{index:03d}-{member}.d"
            log_path = logs / f"{index:03d}-{member}.log"
            command = normalize_compile(raw, output, depfile, source)
            free_now = available_sample(candidate.parent)
            if free_now["guard_basis_bytes"] < FREE_GUARD_BYTES:
                raise RuntimeError(f"free-space guard failed before {member}: {free_now}")
            status, elapsed = run_logged(command, log_path, build_root)
            record: dict[str, Any] = {
                "member": member,
                "source": file_record(source, logical_path=f"hardware/google/gfxstream/host/gl/{name}"),
                "canonical_source_sha256": sha256(canonical_source),
                "raw_ninja_line": raw_line_records[member],
                "normalized_command": shlex.join(command),
                "normalized_command_sha256": hashlib.sha256(shlex.join(command).encode()).hexdigest(),
                "output_path": str(output),
                "depfile_path": str(depfile),
                "log_path": str(log_path),
                "status": status,
                "elapsed_seconds": round(elapsed, 3),
                "free_after_bytes": available_sample(candidate.parent),
            }
            if status == 0:
                record["object"] = file_record(output)
                record["depfile"] = file_record(depfile)
            compile_records.append(record)
            write_json(candidate / "build/compile-progress.json", {
                "schema": "meomeoplayer.gfxstream-gl-server-rebuild-progress.v1",
                "updated_at_utc": utc_now(),
                "completed": len(compile_records),
                "total": len(TARGET_FILES),
                "compile_results": compile_records,
            })
            if status != 0:
                raise RuntimeError(f"compile failed for {member}; see {log_path}")

        if archive.exists() or archive.is_symlink():
            raise RuntimeError(f"candidate archive unexpectedly exists: {archive}")
        archive_command = ["/usr/bin/ar", "qc", str(archive), *[r["output_path"] for r in compile_records]]
        archive_log = logs / "archive.log"
        archive_status, archive_elapsed = run_logged(archive_command, archive_log, build_root)
        if archive_status != 0:
            raise RuntimeError(f"ar failed; see {archive_log}")
        ranlib_command = ["/usr/bin/ranlib", str(archive)]
        ranlib_status, ranlib_elapsed = run_logged(ranlib_command, archive_log, build_root)
        if ranlib_status != 0:
            raise RuntimeError(f"ranlib failed; see {archive_log}")
        listing = subprocess.run(["/usr/bin/ar", "t", str(archive)], cwd=build_root, capture_output=True, text=True, check=False)
        listed_members = [line for line in listing.stdout.splitlines() if line and line != "__.SYMDEF"]
        expected_members = [f"{index:03d}-{name}.o" for index, name in enumerate(TARGET_FILES)]
        if listing.returncode != 0 or listed_members != expected_members:
            raise RuntimeError(f"archive member verification failed: {listed_members}")

        after_rows = verify_canonical_unchanged(before_rows)
        overlay_after = [file_record(overlay_gl / name, logical_path=f"hardware/google/gfxstream/host/gl/{name}") for name in OVERLAY_FILES]
        script_sha_after = sha256(SCRIPT_PATH)
        if script_sha_after != script_sha_before:
            raise RuntimeError("rebuild script changed while build was running")
        free_after = available_sample(candidate.parent)
        increment = free_before["guard_basis_bytes"] - free_after["guard_basis_bytes"]
        if increment > MAX_INCREMENT_BYTES:
            raise RuntimeError(f"incremental disk allowance exceeded: {increment} bytes")

        receipt = {
            "schema": "meomeoplayer.gfxstream-gl-server-fresh-rebuild.v1",
            "status": "fresh-rebuild-verified",
            "created_at_utc": start_time,
            "completed_at_utc": utc_now(),
            "candidate": str(candidate),
            "scope": {
                "translation_units": 20,
                "jobs": 1,
                "software_rendering_fallback": False,
                "full_engine_build": False,
                "old_candidate_modified": False,
                "accepted_receipts_modified": False,
            },
            "historical_input": HISTORICAL_ARCHIVE,
            "historical_restoration": {
                "requested": False,
                "possible": False,
                "reason": "historical archive bytes and old direct command files are absent",
            },
            "recipe": {
                "private_ninja": file_record(PRIVATE_NINJA),
                "private_ninja_target_compile_lines": [8128, 8147],
                "private_ninja_archive_line": 8220,
                "normalizer": file_record(SCRIPT_PATH),
                "cmake": file_record(canonical_gl / "CMakeLists.txt", logical_path="hardware/google/gfxstream/host/gl/CMakeLists.txt"),
                "sdk_path": str(SDK),
                "sdk_version": "27.0",
                "compiler": "xcrun clang++",
                "architecture": "arm64",
                "archive_tool": "/usr/bin/ar",
                "ranlib_tool": "/usr/bin/ranlib",
                "archive_member_order": expected_members,
                "archive_recipe_members": [Path(x).name for x in archive_recipe_members],
            },
            "patch": file_record(PATCH_FILE),
            "source": {
                "canonical_root": str(CANONICAL_SOURCE),
                "overlay_root": str(candidate / "source-overlay/gfxstream"),
                "before": before_rows,
                "after": after_rows,
                "before_ordered_manifest_sha256": before_manifest_hash,
                "after_ordered_manifest_sha256": ordered_manifest_hash(after_rows),
                "overlay_before": overlay_rows,
                "overlay_after": overlay_after,
            },
            "compile_results": compile_records,
            "archive": {
                "path": str(archive),
                "size_bytes": archive.stat().st_size,
                "sha256": sha256(archive),
                "members": listed_members,
                "archive_command": shlex.join(archive_command),
                "archive_command_sha256": hashlib.sha256(shlex.join(archive_command).encode()).hexdigest(),
                "archive_status": archive_status,
                "archive_elapsed_seconds": round(archive_elapsed, 3),
                "ranlib_command": shlex.join(ranlib_command),
                "ranlib_status": ranlib_status,
                "ranlib_elapsed_seconds": round(ranlib_elapsed, 3),
            },
            "disk": {
                "free_before": free_before,
                "free_after": free_after,
                "increment_basis_bytes": increment,
                "free_guard_bytes": FREE_GUARD_BYTES,
                "max_increment_bytes": MAX_INCREMENT_BYTES,
            },
        }
        write_json(candidate / "rebuild-receipt.json", receipt)
        return 0
    except Exception as error:
        write_json(candidate / "build/failure-receipt.json", {
            "schema": "meomeoplayer.gfxstream-gl-server-fresh-rebuild-failure.v1",
            "status": "failed",
            "created_at_utc": start_time,
            "updated_at_utc": utc_now(),
            "candidate": str(candidate),
            "error": str(error),
            "compile_results": compile_records,
        })
        raise


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"rebuild-gpu0042-gl-server.py: {error}", file=sys.stderr)
        raise SystemExit(1)
