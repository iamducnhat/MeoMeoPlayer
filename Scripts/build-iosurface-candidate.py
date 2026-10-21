#!/usr/bin/env python3
"""Build the reviewed gfxstream IOSurface fence-poll candidate off-tree.

The normal Android Engine build deliberately does not apply this patch.  This
helper verifies the exact composed-v3 source preimage, copies only the changed
translation unit into an external candidate overlay, applies new0017 there,
and reuses the existing Ninja compile/link command lines without touching the
shared source or build trees.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Iterable


BASELINE_GFXSTREAM_COMMIT = "04d0287b04f72d908c621a919fa2ea5c563b1a66"
TARGET_MEMBER = "meomeo_iosurface_capture.cpp.o"
STATIC_ARCHIVE_RELATIVE = Path("archives/libgfxstream_backend_static.a")
DYLIB_RELATIVE = Path("lib64/libgfxstream_backend.dylib")


def digest(path: Path) -> str:
    if not path.is_file() or path.is_symlink():
        raise RuntimeError(f"expected a regular file: {path}")
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(chunk)
    return hasher.hexdigest()


def size(path: Path) -> int:
    return path.stat().st_size


def regular(path: Path, label: str) -> None:
    if not path.is_file() or path.is_symlink():
        raise RuntimeError(f"{label} is missing, symlinked, or not a regular file: {path}")


def run(
    argv: list[str],
    *,
    cwd: Path | None = None,
    output: Path | None = None,
) -> subprocess.CompletedProcess[str]:
    rendered = shlex.join(argv)
    print(f"+ {rendered}")
    if output is None:
        return subprocess.run(argv, cwd=cwd, check=True, text=True)
    with output.open("a", encoding="utf-8") as log:
        log.write(f"$ {rendered}\n")
        result = subprocess.run(
            argv,
            cwd=cwd,
            check=False,
            text=True,
            stdout=log,
            stderr=subprocess.STDOUT,
        )
        log.write(f"# exit {result.returncode}\n")
    if result.returncode != 0:
        raise subprocess.CalledProcessError(result.returncode, argv)
    return result


def command_output(argv: list[str], *, cwd: Path | None = None) -> str:
    print(f"+ {shlex.join(argv)}")
    result = subprocess.run(
        argv,
        cwd=cwd,
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return result.stdout


def find_token(tokens: list[str], value: str, label: str) -> int:
    try:
        return tokens.index(value)
    except ValueError as exc:
        raise RuntimeError(f"{label} command has no {value!r} token") from exc


def replace_option(tokens: list[str], option: str, value: str, label: str) -> None:
    index = find_token(tokens, option, label)
    if index + 1 >= len(tokens):
        raise RuntimeError(f"{label} command has a dangling {option} option")
    tokens[index + 1] = value


def parse_command_lines(output: str) -> Iterable[list[str]]:
    for line in output.splitlines():
        if not line.strip():
            continue
        try:
            yield shlex.split(line)
        except ValueError as exc:
            raise RuntimeError(f"Ninja emitted an unparsable command line: {exc}") from exc


def find_compile_command(
    output: str,
    source_file: Path,
) -> list[str]:
    source_text = str(source_file)
    for tokens in parse_command_lines(output):
        if "-c" in tokens and source_text in tokens:
            return tokens
    raise RuntimeError(
        "Ninja dependency graph did not expose the expected "
        f"compile command for {source_file}"
    )


def find_archive_tools(output: str) -> tuple[str, str]:
    archive_token = str(STATIC_ARCHIVE_RELATIVE)
    ar_path: str | None = None
    ranlib_path: str | None = None
    for tokens in parse_command_lines(output):
        if archive_token not in tokens:
            continue
        for token in tokens:
            name = Path(token).name
            if name == "ar":
                ar_path = token
            elif name == "ranlib":
                ranlib_path = token
        if ar_path and ranlib_path:
            return ar_path, ranlib_path
    raise RuntimeError(
        "Ninja dependency graph did not expose ar/ranlib for "
        f"{STATIC_ARCHIVE_RELATIVE}"
    )


def find_link_command(output: str, target_name: str) -> list[str]:
    for tokens in parse_command_lines(output):
        if "-dynamiclib" not in tokens or "-o" not in tokens:
            continue
        output_index = tokens.index("-o")
        if output_index + 1 < len(tokens) and Path(tokens[output_index + 1]).name == target_name:
            dynamic_index = tokens.index("-dynamiclib")
            compiler_index = None
            for index in range(dynamic_index - 1, -1, -1):
                if Path(tokens[index]).name in {"g++", "clang++", "clang", "c++"}:
                    compiler_index = index
                    break
            if compiler_index is None:
                raise RuntimeError(f"could not isolate the linker command for {target_name}")
            try:
                end_index = tokens.index("&&", dynamic_index)
            except ValueError:
                end_index = len(tokens)
            return tokens[compiler_index:end_index]
    raise RuntimeError(f"Ninja dependency graph did not expose the {target_name} link command")


def command_for_record(tokens: list[str], temporary_root: Path, final_root: Path) -> str:
    return shlex.join(
        token.replace(str(temporary_root), str(final_root)) for token in tokens
    )


def architecture(path: Path) -> str:
    try:
        output = subprocess.check_output(["/usr/bin/lipo", "-archs", str(path)], text=True)
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"could not inspect arm64 architecture for {path}: {exc}") from exc
    archs = output.split()
    if "arm64" not in archs:
        raise RuntimeError(f"{path} is not an arm64 artifact: {output.strip()}")
    return " ".join(archs)


def file_description(path: Path) -> str:
    try:
        return subprocess.check_output(["/usr/bin/file", str(path)], text=True).strip()
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"could not inspect {path}: {exc}") from exc


def atomic_json(path: Path, record: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, path)


def validate_patch(
    patch: Path,
    provenance: Path,
    source_root: Path,
    project: str,
) -> tuple[dict[str, Any], str, str, str, str]:
    regular(patch, "new0017 patch")
    regular(provenance, "new0017 provenance")
    metadata = json.loads(provenance.read_text(encoding="utf-8"))
    if metadata.get("scope_status") != "prepared_not_applied":
        raise RuntimeError(
            "new0017 provenance must remain prepared_not_applied before candidate build; "
            f"got {metadata.get('scope_status')!r}"
        )
    patch_sha = digest(patch)
    expected_patch_sha = metadata.get("patch_sha256")
    if patch_sha != expected_patch_sha:
        raise RuntimeError(
            f"new0017 patch SHA-256 mismatch: expected {expected_patch_sha}, got {patch_sha}"
        )
    target = metadata.get("target")
    expected_target = f"{project}/host/meomeo_iosurface_capture.cpp"
    if target != expected_target:
        raise RuntimeError(f"new0017 target mismatch: expected {expected_target}, got {target!r}")
    preimage = metadata.get("preimage_sha256")
    postimage = metadata.get("postimage_sha256")
    if not isinstance(preimage, str) or len(preimage) != 64:
        raise RuntimeError("new0017 provenance has no valid preimage SHA-256")
    if not isinstance(postimage, str) or len(postimage) != 64:
        raise RuntimeError("new0017 provenance has no valid postimage SHA-256")
    project_root = source_root / project
    patch_paths: set[str] = set()
    patch_lines = patch.read_text(encoding="utf-8").splitlines()
    for index, line in enumerate(patch_lines):
        if not line.startswith("--- a/"):
            continue
        if index + 1 >= len(patch_lines) or not patch_lines[index + 1].startswith("+++ b/"):
            raise RuntimeError("new0017 has a malformed unified-diff header")
        old_path = line.split()[1][2:]
        new_path = patch_lines[index + 1].split()[1][2:]
        if old_path != new_path:
            raise RuntimeError("new0017 changes a path; the candidate contract permits one in-place TU")
        patch_paths.add(old_path)
    relative_target = "host/meomeo_iosurface_capture.cpp"
    if patch_paths != {relative_target}:
        raise RuntimeError(
            "new0017 touched paths do not match the bounded candidate target: "
            f"{sorted(patch_paths)}"
        )
    regular(project_root / relative_target, "new0017 source preimage")
    actual_source_hash = digest(project_root / relative_target)
    if actual_source_hash != preimage:
        raise RuntimeError(
            "shared gfxstream source is not the exact new0017 preimage; "
            f"expected {preimage}, got {actual_source_hash}"
        )
    expected_commit = (
        metadata.get("source_checkout", {}).get("baseline_commit")
        or BASELINE_GFXSTREAM_COMMIT
    )
    actual_commit = command_output(["/usr/bin/git", "-C", str(project_root), "rev-parse", "HEAD"]).strip()
    if actual_commit != expected_commit:
        raise RuntimeError(
            "gfxstream checkout commit is outside the reviewed baseline: "
            f"expected {expected_commit}, got {actual_commit}"
        )
    return metadata, patch_sha, preimage, postimage, actual_commit


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--build-root", type=Path, required=True)
    parser.add_argument("--patch", type=Path, required=True)
    parser.add_argument("--provenance", type=Path, required=True)
    parser.add_argument("--candidate-root", type=Path, required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()

    source_root = args.source_root.resolve()
    build_root = args.build_root.resolve()
    patch = args.patch.resolve()
    provenance = args.provenance.resolve()
    candidate_root = args.candidate_root
    if candidate_root.is_symlink():
        raise RuntimeError(f"candidate root may not be a symlink: {candidate_root}")
    if source_root == candidate_root or build_root == candidate_root:
        raise RuntimeError("candidate root must be outside the shared source/build roots")
    if not (source_root / ".repo").is_dir():
        raise RuntimeError(f"no synced AOSP checkout at {source_root}")
    if not build_root.is_dir():
        raise RuntimeError(f"no configured native build root at {build_root}")
    if not (build_root / "build.ninja").is_file():
        raise RuntimeError(f"configured Ninja graph is missing: {build_root / 'build.ninja'}")
    if args.jobs < 1 or args.jobs > 4:
        raise RuntimeError("--jobs must be between 1 and 4")

    project = "hardware/google/gfxstream"
    metadata, patch_sha, preimage_sha, postimage_sha, actual_commit = validate_patch(
        patch, provenance, source_root, project
    )
    source_project = source_root / project
    source_target = source_project / "host/meomeo_iosurface_capture.cpp"
    baseline_archive = build_root / STATIC_ARCHIVE_RELATIVE
    baseline_dylib = build_root / DYLIB_RELATIVE
    regular(baseline_archive, "composed-v3 static archive")
    regular(baseline_dylib, "composed-v3 gfxstream dylib")
    if candidate_root.exists():
        existing_receipt = candidate_root / "candidate-receipt.json"
        if not existing_receipt.is_file() or existing_receipt.is_symlink():
            raise RuntimeError(
                f"candidate root already exists without a complete receipt: {candidate_root}"
            )
        try:
            existing = json.loads(existing_receipt.read_text(encoding="utf-8"))
            if (
                existing.get("status") != "built_candidate_external_incremental"
                or existing.get("scope_status") != "candidate_only_not_installed"
                or existing.get("patch", {}).get("sha256") != patch_sha
                or existing.get("patch", {}).get("preimage_sha256") != preimage_sha
                or existing.get("patch", {}).get("postimage_sha256") != postimage_sha
            ):
                raise RuntimeError("candidate receipt identity does not match new0017")
            artifact_records = [
                existing["candidate_source"]["target"],
                existing["build"]["object"]["path"],
                existing["build"]["static_archive"]["path"],
                existing["build"]["dylib"]["path"],
                existing["build"]["log"]["path"],
            ]
            artifact_hashes = [
                existing["candidate_source"]["target_sha256"],
                existing["build"]["object"]["sha256"],
                existing["build"]["static_archive"]["sha256"],
                existing["build"]["dylib"]["sha256"],
                existing["build"]["log"]["sha256"],
            ]
            for artifact_path, expected_hash in zip(artifact_records, artifact_hashes):
                artifact = Path(artifact_path)
                regular(artifact, "existing candidate artifact")
                if digest(artifact) != expected_hash:
                    raise RuntimeError(f"existing candidate artifact hash changed: {artifact}")
        except (KeyError, TypeError, ValueError) as exc:
            raise RuntimeError(f"existing candidate receipt is malformed: {existing_receipt}") from exc
        print(f"Verified existing candidate; refusing to mutate it: {candidate_root}")
        print(f"Candidate receipt: {existing_receipt}")
        return 0

    parent = candidate_root.parent
    parent.mkdir(parents=True, exist_ok=True)
    temporary_root = Path(tempfile.mkdtemp(prefix=f".{candidate_root.name}.", dir=parent))
    log_path = temporary_root / "build.log"
    log_path.write_text(
        "MeoMeoPlayer external new0017 candidate build\n"
        f"shared source: {source_root}\n"
        f"shared build: {build_root}\n"
        f"patch: {patch}\n",
        encoding="utf-8",
    )
    try:
        candidate_project = temporary_root / "source" / project
        candidate_target = candidate_project / "host/meomeo_iosurface_capture.cpp"
        candidate_target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source_target, candidate_target)
        candidate_preimage_sha = digest(candidate_target)
        if candidate_preimage_sha != preimage_sha:
            raise RuntimeError(
                f"candidate copy changed before patch: expected {preimage_sha}, got {candidate_preimage_sha}"
            )
        run(
            ["/usr/bin/git", "-C", str(candidate_project), "apply", "--check", "--whitespace=error", "-p1", str(patch)],
            output=log_path,
        )
        run(
            ["/usr/bin/git", "-C", str(candidate_project), "apply", "-p1", str(patch)],
            output=log_path,
        )
        candidate_postimage_sha = digest(candidate_target)
        if candidate_postimage_sha != postimage_sha:
            raise RuntimeError(
                f"candidate postimage mismatch: expected {postimage_sha}, got {candidate_postimage_sha}"
            )

        ninja = source_root / "prebuilts/ninja/darwin-x86/ninja"
        regular(ninja, "pinned Ninja")
        static_commands = command_output(
            [str(ninja), "-C", str(build_root), "-t", "commands", "gfxstream_backend_static"]
        )
        compile_tokens = find_compile_command(static_commands, source_target)
        candidate_build = temporary_root / "build"
        candidate_object = candidate_build / "gfxstream_backend_static" / TARGET_MEMBER
        candidate_depfile = candidate_object.with_suffix(candidate_object.suffix + ".d")
        candidate_object.parent.mkdir(parents=True, exist_ok=True)
        compile_tokens = list(compile_tokens)
        compile_tokens[compile_tokens.index(str(source_target))] = str(candidate_target)
        replace_option(compile_tokens, "-o", str(candidate_object), "new0017 compile")
        replace_option(compile_tokens, "-MF", str(candidate_depfile), "new0017 compile")
        if "-MT" in compile_tokens:
            replace_option(compile_tokens, "-MT", str(candidate_object), "new0017 compile")
        run(compile_tokens, cwd=build_root, output=log_path)
        regular(candidate_object, "new0017 candidate object")
        object_arches = architecture(candidate_object)

        candidate_archive = temporary_root / "artifacts" / STATIC_ARCHIVE_RELATIVE
        candidate_archive.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(baseline_archive, candidate_archive)
        archive_commands = command_output(
            [str(ninja), "-C", str(build_root), "-t", "commands", "gfxstream_backend_static"]
        )
        ar_path, ranlib_path = find_archive_tools(archive_commands)
        members = command_output([ar_path, "-t", str(candidate_archive)]).splitlines()
        if TARGET_MEMBER not in members:
            raise RuntimeError(
                f"composed-v3 archive has no expected member {TARGET_MEMBER}: {members[-8:]}"
            )
        run([ar_path, "-d", str(candidate_archive), TARGET_MEMBER], output=log_path)
        run([ar_path, "q", str(candidate_archive), str(candidate_object)], output=log_path)
        run([ranlib_path, str(candidate_archive)], output=log_path)
        regular(candidate_archive, "new0017 candidate static archive")

        link_commands = command_output(
            [str(ninja), "-C", str(build_root), "-t", "commands", str(DYLIB_RELATIVE)]
        )
        link_tokens = find_link_command(link_commands, DYLIB_RELATIVE.name)
        link_tokens = list(link_tokens)
        candidate_dylib = temporary_root / "artifacts" / DYLIB_RELATIVE
        candidate_dylib.parent.mkdir(parents=True, exist_ok=True)
        replace_option(link_tokens, "-o", str(candidate_dylib), "new0017 link")
        static_token = str(STATIC_ARCHIVE_RELATIVE)
        if static_token not in link_tokens:
            raise RuntimeError(
                f"new0017 link command has no {static_token} input"
            )
        link_tokens[link_tokens.index(static_token)] = str(candidate_archive)
        run(link_tokens, cwd=build_root, output=log_path)
        regular(candidate_dylib, "new0017 candidate gfxstream dylib")
        dylib_arches = architecture(candidate_dylib)
        dylib_file_description = file_description(candidate_dylib)

        static_archive_hash = digest(candidate_archive)
        candidate_object_hash = digest(candidate_object)
        candidate_dylib_hash = digest(candidate_dylib)
        recorded_at = dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat()
        final_root = candidate_root

        def final_path(path: Path) -> str:
            return str(final_root / path.relative_to(temporary_root))

        record: dict[str, Any] = {
            "schema": "meomeoplayer.android-engine.iosurface-new0017-candidate-build.v1",
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "generated_at": recorded_at,
            "patch": {
                "path": str(patch),
                "sha256": patch_sha,
                "provenance_path": str(provenance),
                "provenance_sha256": digest(provenance),
                "target": f"{project}/host/meomeo_iosurface_capture.cpp",
                "preimage_sha256": preimage_sha,
                "postimage_sha256": postimage_sha,
            },
            "source_checkout": {
                "root": str(source_root),
                "project": project,
                "baseline_commit": actual_commit,
                "target_sha256_before": digest(source_target),
                "target_sha256_after": digest(source_target),
                "shared_checkout_mutated": False,
            },
            "candidate_source": {
                "root": final_path(temporary_root / "source"),
                "target": final_path(candidate_target),
                "target_sha256": candidate_postimage_sha,
                "target_sha256_before_apply": candidate_preimage_sha,
            },
            "build": {
                "procedure": (
                    "Read-only ninja -t commands discovery followed by the exact "
                    "native compiler and linker command lines; only the changed "
                    "gfxstream translation unit is recompiled."
                ),
                "build_root_inputs": str(build_root),
                "compile_command": command_for_record(compile_tokens, temporary_root, final_root),
                "link_command": command_for_record(link_tokens, temporary_root, final_root),
                "jobs": args.jobs,
                "architecture": "arm64",
                "object_architectures": object_arches,
                "dylib_architectures": dylib_arches,
                "object": {
                    "path": final_path(candidate_object),
                    "sha256": candidate_object_hash,
                    "bytes": size(candidate_object),
                },
                "static_archive": {
                    "path": final_path(candidate_archive),
                    "sha256": static_archive_hash,
                    "bytes": size(candidate_archive),
                    "baseline_sha256": digest(baseline_archive),
                },
                "dylib": {
                    "path": final_path(candidate_dylib),
                    "sha256": candidate_dylib_hash,
                    "bytes": size(candidate_dylib),
                    "baseline_sha256": digest(baseline_dylib),
                    "file": dylib_file_description.replace(str(temporary_root), str(final_root)),
                },
                "log": {
                    "path": final_path(log_path),
                    "sha256": digest(log_path),
                    "bytes": size(log_path),
                },
                "install": False,
                "runtime_launch": False,
                "full_release_build": False,
                "software_rendering_fallback": False,
            },
            "candidate_root": str(final_root),
            "limitations": [
                "This is a bounded external incremental gfxstream candidate, not a production install.",
                "The shared source and existing build output were not modified.",
                "The full darwin_aarch64 release graph and runtime/long-soak GPU test remain pending.",
                "No software or CPU rendering fallback was enabled.",
            ],
        }
        os.replace(temporary_root, candidate_root)
        atomic_json(candidate_root / "candidate-receipt.json", record)
        atomic_json(args.receipt, record)
        print(f"Built external candidate: {candidate_root}")
        print(f"Candidate receipt: {candidate_root / 'candidate-receipt.json'}")
        print(f"Repository build receipt: {args.receipt}")
        return 0
    except Exception:
        print(f"Candidate build failed; temporary workspace retained for inspection: {temporary_root}", file=sys.stderr)
        raise


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (RuntimeError, json.JSONDecodeError, OSError, subprocess.CalledProcessError) as exc:
        print(f"build-iosurface-candidate: {exc}", file=sys.stderr)
        raise SystemExit(1)
