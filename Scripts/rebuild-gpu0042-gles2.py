#!/usr/bin/env python3
"""Fresh GPU0042 GLES2 translator archive rebuild.

This script is candidate-scoped.  It reads the accepted GPU0041 recovery
parser and retained Ninja command graph, compiles every member of the GLES_V2
translator archive serially with the macOS 27 SDK, and writes only
candidate-owned objects, dependency files, logs, archive, and receipt.  The
input and output candidates are explicit command-line arguments so a fresh
rebuild cannot accidentally write into a historical candidate.

The retained new0029 source tree is used as the source variant for the one
patched translation unit.  All other GLES_V2 translation units are compiled
from the canonical engine source after an exact inventory comparison proves
that the retained candidate tree has no other source/header changes.
"""

from __future__ import annotations

import datetime as dt
import argparse
import hashlib
import json
import os
import runpy
import shlex
import shutil
import subprocess
import sys
from pathlib import Path


SCRIPT = Path(__file__).resolve()
DEFAULT_ENGINE = Path(
    os.environ.get("MEOMEOPLAYER_ENGINE", str(SCRIPT.parents[4] / "AndroidEngine"))
)
DEFAULT_SOURCE_RECOVERY = Path(
    os.environ.get("MEOMEOPLAYER_SOURCE_RECOVERY", str(SCRIPT.parents[1]))
)
ENGINE = DEFAULT_ENGINE
CANONICAL_SOURCE = ENGINE / "source"
RETAINED_CANDIDATE = Path()
RETAINED_SOURCE = RETAINED_CANDIDATE / "source"
PATCH = DEFAULT_SOURCE_RECOVERY / "NativeRuntime/AndroidEngine/patches/new0029-final-gl-error-probe.patch"
RETAINED_RECEIPT = PATCH.with_name("new0029-final-gl-error-probe-build-receipt.json")
PRIVATE_NINJA = ENGINE / "build/private-ninja-commands-20261017.txt"
ACCEPTED_RECOVERY = Path()
SDK = Path(
    "/Applications/Xcode-beta.app/Contents/Developer/Platforms/MacOSX.platform/"
    "Developer/SDKs/MacOSX27.0.sdk"
)
DEVELOPER_DIR = "/Applications/Xcode-beta.app/Contents/Developer"
CANDIDATE = Path()
BUILD = CANDIDATE / "build"
OBJECTS = BUILD / "objects"
DEPS = BUILD / "deps"
LOGS = BUILD / "logs"
ARCHIVES = BUILD / "archives"
RECEIPT = BUILD / "gpu0042-gles2-rebuild-receipt.json"
SOURCE_MANIFEST = BUILD / "source-inventory.json"
RECIPE_MANIFEST = BUILD / "recipe-manifest.json"
ARCHIVE = ARCHIVES / "libGLES_V2_translator_static.a"
AR = Path("/usr/bin/ar")
RANLIB = Path("/usr/bin/ranlib")
MIN_FREE_BYTES = 500 * 1024 * 1024
MAX_INCREMENT_BYTES = 500 * 1024 * 1024
HISTORICAL_SHA = "4b98891595fc771a9fbba92bf1d240eae32a8eca24ac35a6356633597c008075"
HISTORICAL_SIZE = 12_756_768
TARGET_RELROOT = Path("hardware/google/gfxstream/host/gl/glestranslator/gles_v2")
PATCHED_NAME = "gles_v2_imp.cpp"
ORIGINAL_HELPER_SHA256 = "797855b0f5b7553123ac4a7776512073ee5af23153ce043f4548f9db2a1afe08"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Rebuild the GLES_V2 translator archive into a fresh candidate."
    )
    parser.add_argument(
        "--candidate",
        type=Path,
        required=True,
        help="fresh output candidate directory (created if absent)",
    )
    parser.add_argument(
        "--retained-candidate",
        type=Path,
        required=True,
        help="retained new0029 candidate containing the patched source variant",
    )
    parser.add_argument(
        "--accepted-recovery",
        type=Path,
        required=True,
        help="accepted recovery helper that parses the retained Ninja graph",
    )
    parser.add_argument(
        "--engine",
        type=Path,
        default=DEFAULT_ENGINE,
        help="AndroidEngine root (default: sibling engine or MEOMEOPLAYER_ENGINE)",
    )
    parser.add_argument(
        "--source-recovery",
        type=Path,
        default=DEFAULT_SOURCE_RECOVERY,
        help="source-recovery root (default: this helper's repository)",
    )
    parser.add_argument(
        "--patch",
        type=Path,
        default=None,
        help="retained new0029 patch (default: source-recovery NativeRuntime path)",
    )
    parser.add_argument(
        "--retained-receipt",
        type=Path,
        default=None,
        help="retained new0029 receipt (default: adjacent to --patch)",
    )
    parser.add_argument(
        "--private-ninja",
        type=Path,
        default=None,
        help="retained private Ninja command graph (default: engine build path)",
    )
    parser.add_argument(
        "--sdk",
        type=Path,
        default=SDK,
        help="macOS SDK used for normalization (default: Xcode beta macOS 27 SDK)",
    )
    parser.add_argument(
        "--developer-dir",
        default=os.environ.get("DEVELOPER_DIR", DEVELOPER_DIR),
        help="Xcode developer directory for xcrun (default: DEVELOPER_DIR or beta)",
    )
    return parser.parse_args()


def configure(args: argparse.Namespace) -> None:
    global ACCEPTED_RECOVERY, ARCHIVE, ARCHIVES, BUILD, CANDIDATE
    global CANONICAL_SOURCE, DEPS, DEVELOPER_DIR, ENGINE, LOGS, OBJECTS
    global PATCH, PRIVATE_NINJA, RECEIPT, RECIPE_MANIFEST, RETAINED_CANDIDATE
    global RETAINED_RECEIPT, RETAINED_SOURCE, SDK, SOURCE_MANIFEST

    ENGINE = args.engine.expanduser().resolve()
    CANONICAL_SOURCE = ENGINE / "source"
    RETAINED_CANDIDATE = args.retained_candidate.expanduser().resolve()
    RETAINED_SOURCE = RETAINED_CANDIDATE / "source"
    source_recovery = args.source_recovery.expanduser().resolve()
    PATCH = (
        args.patch.expanduser().resolve()
        if args.patch is not None
        else source_recovery / "NativeRuntime/AndroidEngine/patches/new0029-final-gl-error-probe.patch"
    )
    RETAINED_RECEIPT = (
        args.retained_receipt.expanduser().resolve()
        if args.retained_receipt is not None
        else PATCH.with_name("new0029-final-gl-error-probe-build-receipt.json")
    )
    PRIVATE_NINJA = (
        args.private_ninja.expanduser().resolve()
        if args.private_ninja is not None
        else ENGINE / "build/private-ninja-commands-20261017.txt"
    )
    ACCEPTED_RECOVERY = args.accepted_recovery.expanduser().resolve()
    SDK = args.sdk.expanduser().resolve()
    DEVELOPER_DIR = str(args.developer_dir)
    CANDIDATE = args.candidate.expanduser().resolve()
    BUILD = CANDIDATE / "build"
    OBJECTS = BUILD / "objects"
    DEPS = BUILD / "deps"
    LOGS = BUILD / "logs"
    ARCHIVES = BUILD / "archives"
    RECEIPT = BUILD / "gpu0042-gles2-rebuild-receipt.json"
    SOURCE_MANIFEST = BUILD / "source-inventory.json"
    RECIPE_MANIFEST = BUILD / "recipe-manifest.json"
    ARCHIVE = ARCHIVES / "libGLES_V2_translator_static.a"


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_path(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")


def write_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def disk_free() -> int:
    return shutil.disk_usage(ENGINE).free


def check_free(start_free: int, stage: str) -> None:
    free = disk_free()
    if free < MIN_FREE_BYTES:
        raise RuntimeError(f"free-space guard failed at {stage}: {free} bytes")
    if start_free - free > MAX_INCREMENT_BYTES:
        raise RuntimeError(
            f"increment guard failed at {stage}: consumed {start_free - free} bytes"
        )


def run_logged(command: list[str], log: Path, cwd: Path, env: dict[str, str]) -> int:
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open("w", encoding="utf-8") as stream:
        stream.write("$ " + shlex.join(command) + "\n")
        stream.flush()
        result = subprocess.run(
            command,
            cwd=cwd,
            env=env,
            stdout=stream,
            stderr=subprocess.STDOUT,
            check=False,
        )
    return result.returncode


def parse_depfile(path: Path) -> list[str]:
    text = path.read_text(encoding="utf-8", errors="replace")
    text = text.replace("\\\n", " ")
    if ":" not in text:
        raise RuntimeError(f"dependency file has no target delimiter: {path}")
    body = text.split(":", 1)[1]
    values = shlex.split(body, posix=True)
    return sorted(dict.fromkeys(values))


def file_manifest(paths: list[Path]) -> dict[str, dict[str, object]]:
    manifest: dict[str, dict[str, object]] = {}
    for path in sorted(dict.fromkeys(paths), key=str):
        if not path.is_file():
            raise RuntimeError(f"required input is missing: {path}")
        manifest[str(path)] = {"size": path.stat().st_size, "sha256": sha256_path(path)}
    return manifest


def source_inventory(root: Path) -> dict[str, dict[str, object]]:
    if not root.is_dir():
        raise RuntimeError(f"retained source directory is missing: {root}")
    return {
        str(path.relative_to(root)): {
            "size": path.stat().st_size,
            "sha256": sha256_path(path),
        }
        for path in sorted(root.rglob("*"))
        if path.is_file()
    }


def source_inventory_check() -> tuple[dict[str, object], dict[str, object]]:
    retained_root = RETAINED_SOURCE / TARGET_RELROOT
    canonical_root = CANONICAL_SOURCE / TARGET_RELROOT
    retained = source_inventory(retained_root)
    canonical = source_inventory(canonical_root)
    if set(retained) != set(canonical):
        missing = sorted(set(canonical) - set(retained))
        extra = sorted(set(retained) - set(canonical))
        raise RuntimeError(f"ambiguous source inventory; missing={missing}; extra={extra}")
    changed = sorted(
        name for name in retained if retained[name]["sha256"] != canonical[name]["sha256"]
    )
    if changed != [PATCHED_NAME]:
        raise RuntimeError(f"ambiguous changed source set; expected only {PATCHED_NAME}, got {changed}")
    cpp_names = sorted(name for name in retained if name.endswith(".cpp"))
    expected_cpp = [
        "angle_shader_parser.cpp",
        "gles_v2_context.cpp",
        "gles_v2_imp.cpp",
        "gles_v2_validate.cpp",
        "gles_v30_imp.cpp",
        "gles_v31_imp.cpp",
        "gles_v32_imp.cpp",
        "program_data.cpp",
        "sampler_data.cpp",
        "shader_parser.cpp",
        "shader_validator.cpp",
        "transform_feedback_data.cpp",
    ]
    if cpp_names != expected_cpp:
        raise RuntimeError(f"ambiguous retained GLES2 source inventory; cpp={cpp_names}")
    return retained, canonical


def normalize_source_command(
    command: list[str], output: Path, depfile: Path, source: Path
) -> list[str]:
    if "-c" not in command or "-o" not in command:
        raise RuntimeError("Ninja recipe is not a compile command")
    normalized: list[str] = []
    index = 0
    while index < len(command):
        token = command[index]
        if token.endswith("/build/objs/toolchain/g++") or token.endswith("/build/objs/toolchain/gcc"):
            normalized.extend(["xcrun", "clang" if token.endswith("/gcc") else "clang++"])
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
    if normalized[:2] != ["xcrun", "clang++"]:
        raise RuntimeError(f"compiler normalization failed: {normalized[:3]}")
    if "-arch" not in normalized or normalized[normalized.index("-arch") + 1] != "arm64":
        raise RuntimeError("compile recipe is not arm64")
    if str(SDK) not in normalized:
        raise RuntimeError("compile recipe was not normalized to the macOS 27 SDK")
    if any(token in {"&&", "||", ";", ":"} for token in normalized):
        raise RuntimeError("shell operator leaked into compiler argv")
    return normalized


def dependency_command(command: list[str], depfile: Path) -> list[str]:
    result: list[str] = []
    index = 0
    while index < len(command):
        token = command[index]
        if token in {"-MD", "-MMD"}:
            result.append("-M")
        elif token == "-MT" and index + 1 < len(command):
            index += 1
        elif token == "-MF" and index + 1 < len(command):
            result.extend(["-MF", str(depfile)])
            index += 1
        elif token == "-o" and index + 1 < len(command):
            result.extend(["-o", "/dev/null"])
            index += 1
        else:
            result.append(token)
        index += 1
    if "-M" not in result:
        result.insert(1, "-M")
    return result


def main() -> int:
    configure(parse_args())
    start_free = disk_free()
    receipt: dict[str, object] = {
        "schema": "meomeoplayer.gpu0042.gles2-rebuild.v1",
        "candidate": str(CANDIDATE),
        "created_at_utc": now(),
        "status": "preflight",
        "historical_artifact": {
            "path": str(RETAINED_CANDIDATE / "build/archives/libGLES_V2_translator_static.a"),
            "sha256": HISTORICAL_SHA,
            "size": HISTORICAL_SIZE,
            "available": False,
            "used": False,
        },
        "guards": {
            "minimum_free_bytes": MIN_FREE_BYTES,
            "maximum_increment_bytes": MAX_INCREMENT_BYTES,
            "free_at_start_bytes": start_free,
            "jobs": 1,
            "process_cap": 2,
        },
        "runtime_policy": {"vm": False, "adb": False, "gui": False, "launch": False},
    }
    try:
        if not CANDIDATE.exists():
            CANDIDATE.mkdir(parents=True)
        if not CANDIDATE.is_dir():
            raise RuntimeError(f"candidate path is not a directory: {CANDIDATE}")
        existing = {p.relative_to(CANDIDATE) for p in CANDIDATE.rglob("*") if p.is_file() or p.is_symlink()}
        unexpected = [
            path for path in existing
            if path != Path("Scripts/rebuild-gpu0042-gles2.py")
            and (not path.parts or path.parts[0] != "build")
        ]
        if unexpected:
            raise RuntimeError(f"candidate is not create-only; unexpected entries: {sorted(map(str, unexpected))}")
        if not ACCEPTED_RECOVERY.is_file() or not PRIVATE_NINJA.is_file() or not SDK.is_dir():
            raise RuntimeError("accepted recovery script, retained Ninja graph, or SDK is unavailable")
        if not PATCH.is_file() or not RETAINED_RECEIPT.is_file():
            raise RuntimeError("retained new0029 patch or build receipt is unavailable")
        if sha256_path(PATCH) != "61f612f11b67814ed0df244c15d3630e0f7811b77d0f30e03064846bb796fd0e":
            raise RuntimeError("retained new0029 patch hash is unexpected")
        retained_receipt = json.loads(RETAINED_RECEIPT.read_text(encoding="utf-8"))
        if retained_receipt["build"]["compile_object"]["sha256"] != "c7218044c17d4f672f7ebcc4fcf06100612a76e03b9c3d816394caf71f5b8dab":
            raise RuntimeError("retained new0029 object recipe hash is unexpected")
        retained_source, canonical_source = source_inventory_check()
        retained_root = RETAINED_SOURCE / TARGET_RELROOT
        canonical_root = CANONICAL_SOURCE / TARGET_RELROOT
        receipt["source"] = {
            "canonical_root": str(CANONICAL_SOURCE),
            "retained_candidate_root": str(RETAINED_SOURCE),
            "target_relative_root": str(TARGET_RELROOT),
            "retained_inventory_before": retained_source,
            "canonical_inventory_before": canonical_source,
            "changed_paths": [PATCHED_NAME],
            "patch": {
                "path": str(PATCH),
                "sha256": sha256_path(PATCH),
                "size": PATCH.stat().st_size,
                "target_count": 1,
                "target": "hardware/google/gfxstream/host/gl/glestranslator/gles_v2/gles_v2_imp.cpp",
            },
        }
        receipt["provenance"] = {
            "rebuild_script": {
                "path": str(SCRIPT),
                "sha256": sha256_path(SCRIPT),
                "original_candidate_copy_sha256": ORIGINAL_HELPER_SHA256,
            },
            "accepted_recovery_script": {
                "path": str(ACCEPTED_RECOVERY),
                "sha256": sha256_path(ACCEPTED_RECOVERY),
                "size": ACCEPTED_RECOVERY.stat().st_size,
            },
            "private_ninja": {
                "path": str(PRIVATE_NINJA),
                "sha256_before": sha256_path(PRIVATE_NINJA),
                "size": PRIVATE_NINJA.stat().st_size,
            },
            "sdk": str(SDK),
            "developer_dir": DEVELOPER_DIR,
            "ar": str(AR),
            "ranlib": str(RANLIB),
        }
        SOURCE_MANIFEST.parent.mkdir(parents=True, exist_ok=True)
        write_json(SOURCE_MANIFEST, receipt["source"])
        accepted = runpy.run_path(str(ACCEPTED_RECOVERY), run_name="accepted_gpu0041_recovery")
        compile_recipes, archive_recipes = accepted["parse_recipes"]()
        archive_key = next((key for key in archive_recipes if key.endswith("/libGLES_V2_translator_static.a")), None)
        if archive_key is None:
            raise RuntimeError("retained Ninja graph has no GLES_V2_translator_static archive producer")
        members = archive_recipes[archive_key]
        expected_members = [
            "android/android-emugl/combined/gfxstream-host/gl/glestranslator/gles_v2/CMakeFiles/GLES_V2_translator_static.dir/" + name
            for name in [
                "angle_shader_parser.cpp.o",
                "gles_v2_context.cpp.o",
                "gles_v2_imp.cpp.o",
                "gles_v2_validate.cpp.o",
                "program_data.cpp.o",
                "sampler_data.cpp.o",
                "shader_parser.cpp.o",
                "shader_validator.cpp.o",
                "transform_feedback_data.cpp.o",
            ]
        ]
        if members != expected_members:
            raise RuntimeError(f"unexpected GLES2 archive member order or set: {members}")
        jobs: list[dict[str, object]] = []
        for index, member in enumerate(members):
            raw = compile_recipes.get(member)
            if raw is None or "-c" not in raw:
                raise RuntimeError(f"compile recipe missing for {member}")
            source = Path(raw[raw.index("-c") + 1])
            if source.parent != canonical_root or not source.is_file():
                raise RuntimeError(f"unexpected or missing canonical source for {member}: {source}")
            base = Path(member).name
            source_variant = retained_root / base.removesuffix(".o") if base == PATCHED_NAME.replace(".cpp", ".cpp.o") else source
            if base == "gles_v2_imp.cpp.o":
                source_variant = retained_root / PATCHED_NAME
            if not source_variant.is_file():
                raise RuntimeError(f"source variant is missing for {member}: {source_variant}")
            output = OBJECTS / base
            depfile = DEPS / (base + ".d")
            command = normalize_source_command(raw, output, depfile, source_variant)
            jobs.append({
                "index": index,
                "member": member,
                "archive_member": base,
                "canonical_source": str(source),
                "source": str(source_variant),
                "source_variant": "retained_new0029_patch" if base == "gles_v2_imp.cpp.o" else "canonical",
                "command": command,
                "command_sha256": sha256_bytes(shlex.join(command).encode()),
                "output": str(output),
                "depfile": str(depfile),
            })
        recipe_manifest = {
            "archive_key": archive_key,
            "member_order": [job["archive_member"] for job in jobs],
            "members": jobs,
            "private_ninja_sha256": sha256_path(PRIVATE_NINJA),
            "sdk": str(SDK),
        }
        receipt["recipe"] = recipe_manifest
        write_json(RECIPE_MANIFEST, recipe_manifest)
        receipt["status"] = "dependency-preflight"
        write_json(RECEIPT, receipt)
        check_free(start_free, "before-dependency-preflight")
        env = os.environ.copy()
        env["DEVELOPER_DIR"] = DEVELOPER_DIR
        dependency_before: dict[str, dict[str, object]] = {}
        for job in jobs:
            dep = Path(job["depfile"])
            preflight_dep = dep.with_suffix(".preflight.d")
            preflight_log = LOGS / "preflight" / (dep.name + ".log")
            command = dependency_command(job["command"], preflight_dep)
            status = run_logged(command, preflight_log, BUILD, env)
            if status != 0:
                raise RuntimeError(f"dependency preflight failed for {job['archive_member']}: {status}")
            dependencies = parse_depfile(preflight_dep)
            paths = [Path(path) for path in dependencies]
            missing = [str(path) for path in paths if not path.is_file()]
            if missing:
                raise RuntimeError(f"dependency preflight has missing inputs for {job['archive_member']}: {missing[:10]}")
            job["dependency_preflight"] = {"status": status, "path": str(preflight_dep), "sha256": sha256_path(preflight_dep), "count": len(paths)}
            dependency_before.update(file_manifest(paths))
            check_free(start_free, f"dependency-preflight-{job['archive_member']}")
        receipt["dependencies"] = {"before": dependency_before, "before_count": len(dependency_before)}
        receipt["status"] = "compiling"
        write_json(RECEIPT, receipt)
        compiled: list[dict[str, object]] = []
        for job in jobs:
            check_free(start_free, f"before-compile-{job['archive_member']}")
            command = list(job["command"])
            output = Path(job["output"])
            depfile = Path(job["depfile"])
            output.parent.mkdir(parents=True, exist_ok=True)
            depfile.parent.mkdir(parents=True, exist_ok=True)
            status = run_logged(command, LOGS / "compile" / (output.name + ".log"), BUILD, env)
            if status != 0:
                job["compile_status"] = status
                receipt["compiled"] = compiled + [job]
                receipt["status"] = "compile-failed"
                write_json(RECEIPT, receipt)
                return 1
            if not output.is_file() or not depfile.is_file():
                raise RuntimeError(f"compiler did not produce object/dependency output for {job['archive_member']}")
            dep_paths = [Path(path) for path in parse_depfile(depfile)]
            job["compile_status"] = status
            job["object"] = {
                "path": str(output),
                "size": output.stat().st_size,
                "sha256": sha256_path(output),
                "file": subprocess.run(["/usr/bin/file", str(output)], capture_output=True, text=True, check=False).stdout.strip(),
            }
            job["dependency_after_compile"] = {"path_count": len(dep_paths), "paths": [str(path) for path in dep_paths]}
            compiled.append(job)
            receipt["compiled"] = compiled
            receipt["status"] = "compiling"
            write_json(RECEIPT, receipt)
            print(f"compiled {job['archive_member']} {job['object']['sha256']}", flush=True)
        dependency_after = file_manifest([Path(path) for path in dependency_before])
        if dependency_after != dependency_before:
            changed_dependencies = [
                path for path in sorted(set(dependency_before) | set(dependency_after))
                if dependency_before.get(path) != dependency_after.get(path)
            ]
            raise RuntimeError(f"dependency inputs changed during compile: {changed_dependencies[:20]}")
        receipt["dependencies"]["after"] = dependency_after
        receipt["dependencies"]["after_count"] = len(dependency_after)
        receipt["status"] = "archiving"
        write_json(RECEIPT, receipt)
        check_free(start_free, "before-archive")
        ARCHIVES.mkdir(parents=True, exist_ok=True)
        if ARCHIVE.exists():
            raise RuntimeError(f"candidate archive unexpectedly exists before fresh archive: {ARCHIVE}")
        objects = [Path(job["output"]) for job in jobs]
        archive_log = LOGS / "archive.log"
        archive_cmd = [str(AR), "qc", str(ARCHIVE), *map(str, objects)]
        archive_status = run_logged(archive_cmd, archive_log, BUILD, env)
        ranlib_status = run_logged([str(RANLIB), str(ARCHIVE)], LOGS / "ranlib.log", BUILD, env) if archive_status == 0 else 1
        listing = subprocess.run([str(AR), "t", str(ARCHIVE)], cwd=BUILD, capture_output=True, text=True, check=False)
        actual_members = [line for line in listing.stdout.splitlines() if line]
        expected_names = [job["archive_member"] for job in jobs]
        index_members = [name for name in actual_members if name.startswith("__.")]
        actual_nonindex = [name for name in actual_members if not name.startswith("__.")]
        if archive_status != 0 or ranlib_status != 0 or listing.returncode != 0 or actual_nonindex != expected_names or len(index_members) != 1:
            raise RuntimeError(f"archive verification failed: ar={archive_status}, ranlib={ranlib_status}, list={actual_members}")
        member_records = []
        for name in actual_nonindex:
            data = subprocess.check_output([str(AR), "p", str(ARCHIVE), name], cwd=BUILD)
            member_records.append({"name": name, "size": len(data), "sha256": sha256_bytes(data)})
        archive_sha = sha256_path(ARCHIVE)
        archive_size = ARCHIVE.stat().st_size
        if archive_sha == HISTORICAL_SHA:
            raise RuntimeError("fresh archive unexpectedly equals unavailable historical new0029 SHA")
        receipt["archive"] = {
            "path": str(ARCHIVE),
            "before_exists": False,
            "after_exists": True,
            "archive_status": archive_status,
            "ranlib_status": ranlib_status,
            "listing_status": listing.returncode,
            "member_order": actual_members,
            "member_records": member_records,
            "sha256": archive_sha,
            "size": archive_size,
            "historical_sha256_match": False,
            "ar_command": archive_cmd,
            "ranlib_command": [str(RANLIB), str(ARCHIVE)],
        }
        check_free(start_free, "after-archive")
        receipt["source"]["retained_inventory_after"] = source_inventory(retained_root)
        receipt["source"]["canonical_inventory_after"] = source_inventory(canonical_root)
        receipt["provenance"]["private_ninja"]["sha256_after"] = sha256_path(PRIVATE_NINJA)
        if receipt["provenance"]["private_ninja"]["sha256_after"] != receipt["provenance"]["private_ninja"]["sha256_before"]:
            raise RuntimeError("retained Ninja graph changed during rebuild")
        if receipt["source"]["retained_inventory_after"] != retained_source or receipt["source"]["canonical_inventory_after"] != canonical_source:
            raise RuntimeError("source inventory changed during rebuild")
        receipt["guards"]["free_after_bytes"] = disk_free()
        receipt["status"] = "built_fresh_gpu0042_candidate"
        receipt["historical_artifact"]["fresh_hash_distinct"] = True
        write_json(SOURCE_MANIFEST, receipt["source"])
        write_json(RECIPE_MANIFEST, receipt["recipe"])
        write_json(RECEIPT, receipt)
        print(f"archive {ARCHIVE} sha256={archive_sha} size={archive_size}", flush=True)
        return 0
    except Exception as exc:
        receipt["status"] = "stopped-before-completion"
        receipt["error"] = str(exc)
        try:
            write_json(RECEIPT, receipt)
        except Exception:
            pass
        print(f"ERROR: {exc}", file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
