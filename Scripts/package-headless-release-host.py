#!/usr/bin/env python3
"""Create a source-bound, headless-only Darwin ARM64 host archive.

This recipe curates an already-built canonical GPU0046 host engine.  It never
claims a clean host rebuild: the compiled engine and gfxstream backend retain
their exact input hashes, while the source binding records the pinned source
archives and the GPU0045/GPU0046 source history.  The recipe deliberately
keeps the host GPU/ANGLE path and removes only the GUI QEMU executable and the
Qt runtime, because MeoMeoPlayer owns the host window and launches QEMU in
headless mode.

The output is host-only.  It contains no Android guest image, Google package,
userdata, signing key, ADB binary, or runtime credentials.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from typing import Any

PRODUCT = "MeoMeoPlayer"
HOST_RECEIPT_SCHEMA = "meomeoplayer.android-engine-receipt.v1"
HOST_BUILD_SCHEMA = "meomeoplayer.android-engine-build-provenance.v1"
HOST_SOURCE_SCHEMA = "meomeoplayer.android-engine-source-provenance.v1"
HOST_WRAPPER_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
EXPECTED_ENGINE_SHA = "3f8ec7548783386430490a4b3ae5bd1a89f9a19e9405d14d236463bd7b1375c5"
EXPECTED_GFXSTREAM_SHA = "f91fcd87e6ead575e37c4685c9cd247de95ca70cc0a8d7545824815ba4eb29bd"
EXCLUDED_SUFFIXES = {
    ".a", ".lib", ".jar", ".o", ".so", ".dylib", ".dll", ".exe",
    ".apk", ".img", ".bin",
}
ORIGINS = {
    "external/glib": "https://android.googlesource.com/platform/external/bluetooth/glib",
    "external/protobuf": "https://android.googlesource.com/platform/external/protobuf",
    "external/abseil-cpp": "https://android.googlesource.com/platform/external/abseil-cpp",
    "external/curl": "https://android.googlesource.com/platform/external/curl",
}


def die(message: str) -> "NoReturn":
    raise SystemExit(f"error: {message}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
    os.chmod(path, 0o600)


def run(command: list[str], *, cwd: Path | None = None, capture: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        cwd=cwd,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def git_value(project: Path, *args: str) -> str:
    return run(["/usr/bin/git", "-C", str(project), *args]).stdout.strip()


def canonical_json_digest(path: Path) -> str:
    value = json.loads(path.read_text(encoding="utf-8"))
    return sha256_bytes((json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode())


def validate_vulkan_loader(loader_path: Path, receipt_path: Path) -> dict[str, Any]:
    """Validate a separately source-built Host Vulkan loader before binding it.

    The loader is intentionally an explicit input. This keeps the curation
    recipe from silently carrying an SDK prebuilt and lets the output receipt
    bind the exact source-build receipt used for the replacement.
    """
    if not loader_path.is_file():
        die(f"Vulkan loader input is missing: {loader_path}")
    if not receipt_path.is_file():
        die(f"Vulkan loader build receipt is missing: {receipt_path}")
    try:
        loader_receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        die(f"cannot read Vulkan loader build receipt: {exc}")
    expected_sha = loader_receipt.get("output", {}).get("sha256")
    actual_sha = sha256_file(loader_path)
    if not expected_sha or expected_sha != actual_sha:
        die(f"Vulkan loader hash does not match its build receipt: {actual_sha}")
    file_kind = subprocess.run(["/usr/bin/file", "-b", str(loader_path)], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True).stdout.strip()
    if "Mach-O" not in file_kind or "arm64" not in file_kind:
        die(f"Vulkan loader is not a Darwin arm64 Mach-O: {file_kind}")
    dependencies = otool_dependencies(loader_path)
    if "@rpath/libvulkan.1.dylib" not in dependencies:
        die("Vulkan loader install name must be @rpath/libvulkan.1.dylib")
    forbidden = [dep for dep in dependencies if dep.startswith("/opt/homebrew/") or dep.startswith("/usr/local/") or dep.startswith("/Users/")]
    if forbidden:
        die(f"Vulkan loader has a non-system runtime dependency: {forbidden}")
    return {
        "input_path": str(loader_path),
        "input_sha256": actual_sha,
        "build_receipt_path": str(receipt_path),
        "build_receipt_sha256": sha256_file(receipt_path),
        "source": loader_receipt.get("source"),
        "build": loader_receipt.get("build"),
        "output": loader_receipt.get("output"),
        "otool_dependencies": dependencies,
        "runtime_path": "emulator/lib64/vulkan/libvulkan.dylib",
        "status": "source_built_loader_bound",
    }


def copy_filtered(source: Path, destination: Path, *, omit_qt: bool, omit_gui_qemu: bool) -> list[str]:
    """Copy source package root while preserving modes and recording exclusions."""
    excluded: list[str] = []
    if destination.exists():
        die(f"output already exists: {destination}")
    destination.mkdir(mode=0o700, parents=True)
    for top in ("_codesign", "emulator"):
        source_top = source / top
        if not source_top.is_dir():
            die(f"canonical host package lacks {top}: {source_top}")
        dest_top = destination / top
        shutil.copytree(source_top, dest_top, symlinks=True, copy_function=shutil.copy2)
    if omit_qt:
        qt = destination / "emulator" / "lib64" / "qt"
        if qt.exists():
            shutil.rmtree(qt)
            excluded.append("emulator/lib64/qt/**")
    if omit_gui_qemu:
        gui = destination / "emulator" / "qemu" / "darwin-aarch64" / "qemu-system-aarch64"
        if gui.exists():
            gui.unlink()
            excluded.append("emulator/qemu/darwin-aarch64/qemu-system-aarch64")
    os.chmod(destination, 0o700)
    return excluded


def list_files(root: Path) -> list[Path]:
    return sorted((path for path in root.rglob("*") if path.is_file() or path.is_symlink()), key=lambda p: p.relative_to(root).as_posix())


def inventory(root: Path) -> list[dict[str, Any]]:
    result: list[dict[str, Any]] = []
    for path in list_files(root):
        relative = path.relative_to(root).as_posix()
        if path.is_symlink():
            target = os.readlink(path)
            result.append({"path": relative, "kind": "symlink", "target": target, "sha256": sha256_bytes(target.encode())})
        else:
            result.append({"path": relative, "kind": "regular", "bytes": path.stat().st_size, "sha256": sha256_file(path)})
    return result


def otool_dependencies(path: Path) -> list[str]:
    result = subprocess.run(["/usr/bin/otool", "-L", str(path)], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode != 0:
        return [f"<otool failed: {result.stderr.strip()}>" ]
    dependencies: list[str] = []
    for line in result.stdout.splitlines()[1:]:
        stripped = line.strip()
        if not stripped:
            continue
        dependencies.append(stripped.split(" (compatibility", 1)[0])
    return dependencies


def static_dependency_audit(host_root: Path, output: Path) -> dict[str, Any]:
    emulator = host_root / "emulator"
    roots = [
        emulator / "emulator",
        emulator / "qemu/darwin-aarch64/qemu-system-aarch64-headless",
        emulator / "lib64/libgfxstream_backend.dylib",
        emulator / "lib64/gles_angle/libEGL.dylib",
        emulator / "lib64/gles_angle/libGLESv2.dylib",
    ]
    for root in roots:
        if not root.is_file():
            die(f"runtime dependency audit root missing: {root}")
    by_basename: dict[str, list[Path]] = {}
    for candidate in list_files(emulator):
        by_basename.setdefault(candidate.name, []).append(candidate)

    visited: set[Path] = set()
    queue = list(roots)
    records: list[dict[str, Any]] = []
    unresolved: list[dict[str, str]] = []
    qt_paths: list[str] = []
    while queue:
        current = queue.pop(0)
        current = current.resolve()
        if current in visited or not current.is_file():
            continue
        visited.add(current)
        deps = otool_dependencies(current)
        rel = current.relative_to(emulator).as_posix()
        records.append({"path": rel, "dependencies": deps})
        for dep in deps:
            if "qt" in dep.lower():
                qt_paths.append(dep)
            if dep.startswith("/System/") or dep.startswith("/usr/lib/"):
                continue
            if dep.startswith("@rpath/"):
                matches = by_basename.get(Path(dep).name, [])
                if len(matches) == 1:
                    queue.append(matches[0])
                elif not matches:
                    unresolved.append({"from": rel, "dependency": dep, "reason": "no bundled basename match"})
                else:
                    unresolved.append({"from": rel, "dependency": dep, "reason": f"ambiguous bundled basename ({len(matches)})"})
            elif dep.startswith("@loader_path/") or dep.startswith("@executable_path/"):
                unresolved.append({"from": rel, "dependency": dep, "reason": "non-rpath install name requires runtime QA"})
    package_machos: list[str] = []
    package_qt_dependencies: list[str] = []
    for candidate in list_files(emulator):
        file_kind = subprocess.run(["/usr/bin/file", "-b", str(candidate)], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
        if "Mach-O" not in file_kind:
            continue
        candidate_rel = candidate.relative_to(emulator).as_posix()
        package_machos.append(candidate_rel)
        for dependency in otool_dependencies(candidate):
            if "qt" in dependency.lower():
                package_qt_dependencies.append(dependency)
    runtime_root_names = {path.relative_to(emulator).as_posix() for path in roots}
    result = {
        "schema": "meomeoplayer.headless-host-static-dependency-audit.v1",
        "roots": [str(path.relative_to(host_root)) for path in roots],
        "package_macho_count": len(package_machos),
        "package_macho_paths": package_machos,
        "package_qt_dependency_count": len(set(package_qt_dependencies)),
        "package_qt_dependencies": sorted(set(package_qt_dependencies)),
        "optional_macho_count": len([path for path in package_machos if path not in runtime_root_names]),
        "optional_macho_source_gate": "not required by selected ANGLE Metal Host GPU closure; optional Vulkan/SwiftShader source closure is not asserted",
        "visited_runtime_macho_count": len(visited),
        "records": records,
        "unresolved": unresolved,
        "qt_dependencies": sorted(set(qt_paths)),
        "qt_dependency_count": len(set(qt_paths)),
        "static_qt_free": not qt_paths,
        "runtime_qt_qa": "pending_external_host_qa",
        "native_iosurface_transport": "not_promoted; host wrapper intentionally omits derived layer",
        "host_gpu": {
            "angle_marker": "emulator/lib64/meomeo-angle-metal.json",
            "angle_marker_sha256": sha256_file(emulator / "lib64/meomeo-angle-metal.json"),
            "gfxstream_backend_sha256": sha256_file(emulator / "lib64/libgfxstream_backend.dylib"),
            "software_rendering_fallback": False,
        },
    }
    if result["qt_dependency_count"]:
        die("Qt dependency remains in headless runtime closure")
    write_json(output, result)
    return result


def create_source_archive(checkout: Path, project: str, destination: Path) -> dict[str, Any]:
    project_root = checkout / project
    if not project_root.is_dir():
        die(f"source project is missing: {project_root}")
    if (project_root / ".git").exists() is False:
        die(f"source project is not a Git checkout: {project_root}")
    status = git_value(project_root, "status", "--short")
    if status:
        die(f"source project has a dirty worktree; refusing to bind it: {project}")
    commit = git_value(project_root, "rev-parse", "HEAD")
    # git archive output is binary, so capture it without text decoding.
    raw = subprocess.run(
        ["/usr/bin/git", "-C", str(project_root), "archive", "--format=tar", f"--prefix={project}/", commit],
        check=True,
        stdout=subprocess.PIPE,
    ).stdout
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    filtered = io.BytesIO()
    kept = 0
    omitted = 0
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as source_tar, tarfile.open(fileobj=filtered, mode="w:") as output_tar:
        for member in source_tar:
            suffix = Path(member.name).suffix.lower()
            if suffix in EXCLUDED_SUFFIXES:
                omitted += 1
                continue
            if member.isfile():
                handle = source_tar.extractfile(member)
                output_tar.addfile(member, handle)
            else:
                output_tar.addfile(member)
            kept += 1
    compressed = subprocess.run(["/opt/homebrew/bin/zstd", "-q", "-T0", "-19", "-o", str(destination)], input=filtered.getvalue(), check=True).returncode
    if compressed != 0:
        die(f"zstd failed for {project}")
    return {
        "project": project,
        "commit": commit,
        "origin": ORIGINS.get(project),
        "archive": destination.name,
        "archive_sha256": sha256_file(destination),
        "bytes": destination.stat().st_size,
        "members_kept": kept,
        "members_omitted_by_extension": omitted,
        "license_paths": [
            str(path.relative_to(project_root))
            for path in sorted(project_root.rglob("*"))
            if path.is_file() and (path.name.startswith("LICENSE") or path.name.startswith("COPYING") or path.name.startswith("NOTICE") or path.name.startswith("MODULE_LICENSE"))
        ],
    }


def build(args: argparse.Namespace) -> Path:
    source_package = args.source_package.resolve()
    host_build = args.output.resolve()
    host_root = host_build / "host-engine"
    host_sources = host_build / "sources"
    provenance = host_build / "provenance"
    if host_build.exists():
        die(f"output already exists; create-only: {host_build}")
    if not source_package.is_dir():
        die(f"source package is not a directory: {source_package}")
    engine = source_package / "emulator/emulator"
    backend = source_package / "emulator/lib64/libgfxstream_backend.dylib"
    marker = source_package / "emulator/lib64/meomeo-angle-metal.json"
    headless = source_package / "emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
    for required in (engine, backend, marker, headless):
        if not required.is_file():
            die(f"required host input missing: {required}")
    if sha256_file(engine) != EXPECTED_ENGINE_SHA:
        die("canonical engine hash changed; refusing to curate a different binary")
    if sha256_file(backend) != EXPECTED_GFXSTREAM_SHA:
        die("canonical gfxstream backend hash changed; refusing to curate a different binary")
    marker_value = json.loads(marker.read_text(encoding="utf-8"))
    if marker_value != {"backend": "angle-metal", "schema": "meomeoplayer.angle-metal-loader.v1"}:
        die("canonical ANGLE/Metal marker is not the expected Host GPU declaration")
    host_build.mkdir(mode=0o700, parents=True)
    excluded = copy_filtered(source_package, host_root, omit_qt=True, omit_gui_qemu=True)
    vulkan_loader_binding: dict[str, Any] | None = None
    if args.vulkan_loader is not None:
        if args.vulkan_loader_receipt is None:
            die("--vulkan-loader-receipt is required with --vulkan-loader")
        vulkan_loader_binding = validate_vulkan_loader(args.vulkan_loader.resolve(), args.vulkan_loader_receipt.resolve())
        destination_loader = host_root / "emulator/lib64/vulkan/libvulkan.dylib"
        if not destination_loader.is_file():
            die(f"curated host lacks the Vulkan loader destination: {destination_loader}")
        shutil.copy2(args.vulkan_loader.resolve(), destination_loader)
        os.chmod(destination_loader, destination_loader.stat().st_mode & 0o7777)
        vulkan_loader_binding["bound_sha256"] = sha256_file(destination_loader)
        if vulkan_loader_binding["bound_sha256"] != vulkan_loader_binding["input_sha256"]:
            die("Vulkan loader changed while binding it into the curated host")
    if (host_root / "emulator/lib64/qt").exists() or (host_root / "emulator/qemu/darwin-aarch64/qemu-system-aarch64").exists():
        die("curated host still contains an excluded Qt or GUI QEMU path")
    audit = static_dependency_audit(host_root, provenance / "static-dependency-audit.json")
    write_json(provenance / "host-engine-inventory.json", {
        "schema": "meomeoplayer.headless-host-engine-inventory.v1",
        "root": "host-engine",
        "entries": inventory(host_root),
    })
    source_manifest = args.source_staging / "MANIFEST.json"
    pinned_manifest = args.source_staging / "provenance/pinned-manifest.xml"
    if not source_manifest.is_file() or not pinned_manifest.is_file():
        die("source staging must contain MANIFEST.json and provenance/pinned-manifest.xml")
    additional_projects = ["external/glib", "external/protobuf", "external/abseil-cpp", "external/curl"]
    source_projects = [create_source_archive(args.source_checkout, project, host_sources / f"{project.replace('/', '__')}-{git_value(args.source_checkout / project, 'rev-parse', 'HEAD')[:12]}.tar.zst") for project in additional_projects]
    staging_record = json.loads(source_manifest.read_text(encoding="utf-8"))
    source_record = {
        "schema": HOST_SOURCE_SCHEMA,
        "product": PRODUCT,
        "component": "aosp-android-emulator-host-engine",
        "target": {"os": "Darwin", "arch": "arm64"},
        "source_staging": {
            "root": str(args.source_staging),
            "manifest": "MANIFEST.json",
            "manifest_sha256": sha256_file(source_manifest),
            "pinned_manifest": "provenance/pinned-manifest.xml",
            "pinned_manifest_sha256": sha256_file(pinned_manifest),
            "source_correspondence": "SOURCE_CORRESPONDENCE.md",
            "build_recipe": "BUILD-HOST-SOURCE.md",
        },
        "upstream_source_archives": staging_record.get("projects", []),
        "source_history": {
            "canonical_patches": staging_record.get("canonical_patches", []),
            "gpu0045_files": staging_record.get("gpu0045_files", []),
            "gpu0046_files": staging_record.get("gpu0046_files", []),
            "worktree_diffs": staging_record.get("worktree_diffs", []),
            "untracked_source_files": staging_record.get("untracked_source_files", []),
            "gpu0045_then_gpu0046_recipe": "recipes/reproduce-host-source.sh",
        },
        "dynamic_closure_source_archives": source_projects,
        "compiled_layer": {
            "status": "curated_existing_canonical_gpu0046_artifact",
            "full_rebuild": False,
            "source_history": "GPU0045_then_GPU0046 source overlays are bound by the source staging recipe",
            "origin_package": str(source_package),
            "engine_relative_path": "emulator/emulator",
            "engine_sha256": EXPECTED_ENGINE_SHA,
            "gfxstream_backend_path": "emulator/lib64/libgfxstream_backend.dylib",
            "gfxstream_backend_sha256": EXPECTED_GFXSTREAM_SHA,
            "guest_lineage_bound": False,
            "google_guest_preserved": False,
            "promotion_receipt_reused": False,
        },
        "curation": {
            "excluded": excluded,
            "host_vulkan_loader": vulkan_loader_binding,
            "headless_qemu_required": True,
            "qt_runtime_included": False,
            "gui_qemu_included": False,
            "static_dependency_audit": "provenance/static-dependency-audit.json",
            "runtime_qt_qa": "pending_external_host_qa",
        },
        "host_vulkan_loader": vulkan_loader_binding,
        "host_gpu": {
            "backend": "gfxstream",
            "angle": "angle-metal",
            "angle_marker": "emulator/lib64/meomeo-angle-metal.json",
            "native_iosurface_transport_verified": False,
            "software_rendering_fallback": False,
        },
        "distribution_boundary": {
            "google_components": "not_present",
            "guest_images": "not_present",
            "userdata": "not_present",
            "platform_tools_adb": "not_present; separately sourced",
            "credentials": "not_present",
        },
        "recorded_at_utc": dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    }
    write_json(provenance / "engine-source-provenance.json", source_record)
    archive = host_build / f"sdk-repo-darwin_aarch64-emulator-headless-gpu0046-{args.release_id}.zip"
    run(["/usr/bin/zip", "-qry", "-X", str(archive), "."], cwd=host_root)
    archive_sha = sha256_file(archive)
    artifact = {
        "filename": archive.name,
        "path": str(archive),
        "sha256": archive_sha,
        "bytes": archive.stat().st_size,
        "format": "zip",
    }
    build_record = {
        "schema": HOST_BUILD_SCHEMA,
        "product": PRODUCT,
        "component": "aosp-android-emulator-host-engine",
        "target": "darwin_aarch64",
        "configuration": "release",
        "recorded_at_utc": source_record["recorded_at_utc"],
        "build_kind": "curated_existing_artifact; no clean rebuild claimed",
        "artifact": artifact,
        "engine": {"path": str(engine), "sha256": EXPECTED_ENGINE_SHA},
        "gfxstream_backend": {"path": str(backend), "sha256": EXPECTED_GFXSTREAM_SHA},
        "source_provenance": {"path": str(provenance / "engine-source-provenance.json"), "sha256": sha256_file(provenance / "engine-source-provenance.json")},
        "pinned_manifest": {"path": str(pinned_manifest), "sha256": sha256_file(pinned_manifest)},
        "static_dependency_audit": {"path": str(provenance / "static-dependency-audit.json"), "sha256": sha256_file(provenance / "static-dependency-audit.json")},
        "host_engine_inventory": {"path": str(provenance / "host-engine-inventory.json"), "sha256": sha256_file(provenance / "host-engine-inventory.json")},
        "host_vulkan_loader": vulkan_loader_binding,
        "notes": [
            "Compiled engine/backend hashes are unchanged from canonical GPU0046 input.",
            "This is an incremental artifact curation, not a clean host rebuild.",
            "Runtime Qt absence and headless launch require external boot QA.",
        ],
    }
    write_json(provenance / "engine-build-provenance.json", build_record)
    receipt = {
        "schema": HOST_RECEIPT_SCHEMA,
        "product": PRODUCT,
        "component": "aosp-android-emulator-host-engine",
        "target": "darwin_aarch64",
        "configuration": "release",
        "archive_root": str(host_root),
        "archive_filename": archive.name,
        "archive_bytes": archive.stat().st_size,
        "archive_sha256": archive_sha,
        "zip_sha256": archive_sha,
        "engine_path": str(engine),
        "engine_relative_path": "emulator/emulator",
        "engine_sha256": EXPECTED_ENGINE_SHA,
        "source_provenance_path": str(provenance / "engine-source-provenance.json"),
        "source_provenance_sha256": sha256_file(provenance / "engine-source-provenance.json"),
        "pinned_manifest_path": str(pinned_manifest),
        "pinned_manifest_sha256": sha256_file(pinned_manifest),
        "build_provenance_path": str(provenance / "engine-build-provenance.json"),
        "build_provenance_schema": HOST_BUILD_SCHEMA,
        "sdk_binary_copy": False,
        "custom_guest_built": False,
        "game_compatibility": False,
        "play_store": False,
        "play_integrity": False,
        "claims": {"customGuestBuilt": False, "game": False, "integrity": False, "store": False},
        "host_vulkan_loader": vulkan_loader_binding,
    }
    write_json(provenance / "engine-receipt.json", receipt)
    wrapper = {
        "schema": HOST_WRAPPER_SCHEMA,
        "product": PRODUCT,
        "source_schema": HOST_SOURCE_SCHEMA,
        "source_path": "provenance/host/engine-source-provenance.json",
        "source_sha256": receipt["source_provenance_sha256"],
        "pinned_manifest_path": "provenance/host/engine-pinned-manifest.xml",
        "pinned_manifest_sha256": receipt["pinned_manifest_sha256"],
        "build_provenance_path": "provenance/host/engine-build-provenance.json",
        "build_provenance_sha256": sha256_file(provenance / "engine-build-provenance.json"),
        "engine_receipt_path": "provenance/host/engine-receipt.json",
        "engine_path": "emulator/emulator",
        "engine_sha256": EXPECTED_ENGINE_SHA,
        "archive_sha256": archive_sha,
        "target": "darwin_aarch64",
        "configuration": "release",
        "sdk_binary_copy": False,
        "custom_guest_built": False,
        "play_store": False,
        "play_integrity": False,
        "native_iosurface_transport_verified": False,
        "host_gpu_required": True,
        "software_rendering_fallback": False,
        "host_vulkan_loader": vulkan_loader_binding,
    }
    write_json(provenance / "managed-host-provenance.json", wrapper)
    shutil.copy2(pinned_manifest, provenance / "engine-pinned-manifest.xml")
    for name in ("THIRD_PARTY_NOTICES.md", "SOURCE_CORRESPONDENCE.md", "BUILD-HOST-SOURCE.md"):
        source = args.source_staging / name
        if source.is_file():
            shutil.copy2(source, host_build / name)
    notices = host_build / "notices"
    notices.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name in ("emulator-LICENSE", "emulator-NOTICE.csv", "emulator-NOTICE.txt"):
        source = args.source_staging / "notices/host-binary" / name
        if source.is_file():
            shutil.copy2(source, notices / name.removeprefix("emulator-"))
    (host_build / "README.md").write_text(
        "# Headless host archive\n\n"
        "This is a host-only, source-bound curation of the canonical GPU0046 ARM64 engine. "
        "It retains Host GPU/ANGLE/Metal inputs and QEMU headless runtime, while omitting GUI QEMU and Qt. "
        "It contains no guest image, Google package, userdata, credentials, or ADB.\n\n"
        "The compiled layer is preserved from the canonical artifact; no clean rebuild is claimed. "
        "Runtime boot, ADB integration, and Qt absence still require disposable-package QA.\n",
        encoding="utf-8",
    )
    sums: list[str] = []
    for path in sorted(host_build.rglob("*")):
        if path.is_file() and path.name != "SHA256SUMS":
            sums.append(f"{sha256_file(path)}  {path.relative_to(host_build).as_posix()}")
    (host_build / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")
    os.chmod(host_build, 0o700)
    return host_build


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-package", required=True, type=Path, help="canonical GPU0046 package root")
    parser.add_argument("--source-staging", required=True, type=Path, help="source-only host staging directory")
    parser.add_argument("--source-checkout", required=True, type=Path, help="clean Android emulator source checkout")
    parser.add_argument("--output", required=True, type=Path, help="new host-build directory")
    parser.add_argument("--release-id", default="20261030", help="short release identifier used in archive filename")
    parser.add_argument("--vulkan-loader", type=Path, help="optional source-built Darwin/arm64 libvulkan.dylib to bind into the new curation")
    parser.add_argument("--vulkan-loader-receipt", type=Path, help="build receipt for --vulkan-loader; its output.sha256 must match")
    return parser.parse_args(argv)


if __name__ == "__main__":
    try:
        result = build(parse_args(sys.argv[1:]))
    except subprocess.CalledProcessError as exc:
        die(f"command failed ({exc.returncode}): {' '.join(exc.cmd)}\n{exc.stderr or ''}")
    print(result)
