#!/usr/bin/env python3
"""Plan and build the bounded GPU0043 gfxstream candidate.

GPU0043 is a host-only successor of the accepted GPU0042 backend.  This
driver deliberately consumes the *final* GPU0042 object/depfile closure, then
compiles only translation units reached by the new patch.  It never invokes
the normal Android engine build and it refuses a full-member fallback.  The
candidate remains external and QA-only; packaging, promotion, VM launch, and
ADB validation are separate operations.

The script is useful in plan mode before a native patch is ready.  Build mode
is intentionally explicit and uses a temporary overlay and temporary output
root, so an interrupted build cannot modify GPU0042 or the shared checkout.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from typing import Any, Iterable, NoReturn


PROJECT = Path("hardware/google/gfxstream")
BASELINE_SCHEMA = "meomeoplayer.android-engine.gpu0042-candidate-build.v1"
SCHEMA_PLAN = "meomeoplayer.android-engine.gpu0043-candidate-plan.v1"
SCHEMA_RECEIPT = "meomeoplayer.android-engine.gpu0043-candidate-build.v1"
SOURCE_COMMIT = "04d0287b04f72d908c621a919fa2ea5c563b1a66"
BACKEND_RELATIVE = Path("build/backend-preserved-lineage-0043/lib64/libgfxstream_backend.dylib")
STATIC_RELATIVE = Path("build/backend-static-current-0043/archives/libgfxstream_backend_static.current0043.a")
OBJECT_RELATIVE = Path("build/backend-static-current-0043/objects")
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")


class CandidateBuildError(RuntimeError):
    """A bounded GPU0043 input, closure, or build contract failure."""


def fail(message: str) -> NoReturn:
    raise CandidateBuildError(message)


def absolute(value: str | Path, label: str) -> Path:
    path = Path(value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be absolute: {path}")
    if "\x00" in os.fspath(path) or "\\" in os.fspath(path):
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(os.fspath(path)))


def regular(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} must be a non-symlink regular file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    if path.is_symlink() or not path.is_dir():
        fail(f"{label} must be a non-symlink directory: {path}")
    return path


def sha256_file(path: Path, label: str = "file") -> str:
    regular(path, label)
    digest = hashlib.sha256()
    try:
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {label} {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def receipt_artifact_paths(
    stage: Path, candidate_root: Path, relative: Path
) -> dict[str, str]:
    """Describe an artifact after publication without losing staging provenance.

    ``path`` is the durable path that consumers can resolve after the atomic
    stage-to-candidate rename.  ``staging_path`` records the path used by the
    compiler/linker while the receipt was assembled; it is deliberately kept
    as trace evidence even though that temporary path is removed on success.
    Keeping these two roles explicit prevents a published receipt from
    pointing at a deleted staging directory while preserving the historical
    command and build trace verbatim.
    """

    return {
        "path": str(candidate_root / relative),
        "staging_path": str(stage / relative),
    }


def require_hash(value: Any, label: str) -> str:
    if not isinstance(value, str) or not HEX64.fullmatch(value):
        fail(f"{label} is not a SHA-256 digest")
    return value.lower()


def read_json(path: Path, label: str) -> dict[str, Any]:
    regular(path, label)
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object: {path}")
    return value


def write_json_create_only(path: Path, value: dict[str, Any], *, mode: int = 0o644) -> None:
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    if os.path.lexists(path):
        fail(f"refusing to overwrite existing file: {path}")
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    if os.path.lexists(temporary):
        fail(f"temporary path already exists: {temporary}")
    try:
        temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.chmod(temporary, mode)
        os.link(temporary, path)
    except OSError as exc:
        fail(f"could not create JSON {path}: {exc}")
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def run(argv: list[str], *, cwd: Path | None = None) -> str:
    result = subprocess.run(
        argv, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        fail(f"command failed ({result.returncode}): {shlex.join(argv)}\n{detail}")
    return result.stdout


def stable_tree_entry(path: Path, relative: Path) -> dict[str, Any]:
    """Capture one tree entry while rejecting a bounded copy-time mutation."""

    try:
        before = path.lstat()
    except OSError as exc:
        fail(f"could not stat tree entry {path}: {exc}")
    if stat.S_ISLNK(before.st_mode):
        try:
            target = os.readlink(path)
            after = path.lstat()
        except OSError as exc:
            fail(f"could not read symlink tree entry {path}: {exc}")
        identity_before = (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns)
        identity_after = (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns)
        if identity_before != identity_after or target != os.readlink(path):
            fail(f"tree entry mutated while being captured: {path}")
        return {"kind": "symlink", "path": relative.as_posix(), "target": target}
    if not stat.S_ISREG(before.st_mode):
        fail(f"tree contains an unsupported entry: {path}")
    digest = sha256_file(path, f"tree entry {relative}")
    try:
        after = path.lstat()
    except OSError as exc:
        fail(f"could not re-stat tree entry {path}: {exc}")
    identity_before = (before.st_dev, before.st_ino, before.st_size, before.st_mtime_ns)
    identity_after = (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns)
    if identity_before != identity_after:
        fail(f"tree entry mutated while being hashed: {path}")
    return {
        "kind": "regular",
        "path": relative.as_posix(),
        "sha256": digest,
        "size_bytes": before.st_size,
    }


def tree_manifest(root: Path, label: str) -> list[dict[str, Any]]:
    """Return a deterministic manifest for a source or staged project tree."""

    root = directory(root, label)
    entries: list[dict[str, Any]] = []
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root)
        if ".git" in relative.parts:
            continue
        if path.is_dir() and not path.is_symlink():
            continue
        entries.append(stable_tree_entry(path, relative))
    return entries


def source_project_manifest(source_project: Path) -> tuple[str, list[dict[str, Any]]]:
    """Hash the pinned gfxstream project used to seed a complete overlay.

    The AndroidEngine checkout intentionally carries reviewed working-tree
    postimages outside the small GPU0042 overlay.  A complete staged project
    must therefore be reproducible from the exact tree that was inspected at
    plan time.  The nested gfxstream repository HEAD binds the source lineage;
    the manifest digest also binds its current tracked and untracked
    postimages without copying the repository metadata into the build stage.
    """

    source_project = directory(source_project, "gfxstream source project")
    try:
        git_head = run(["/usr/bin/git", "-C", str(source_project), "rev-parse", "HEAD"]).strip()
    except CandidateBuildError:
        raise
    if git_head != SOURCE_COMMIT:
        fail(
            "gfxstream source project is not at the reviewed commit: "
            f"expected {SOURCE_COMMIT}, got {git_head or '<empty>'}"
        )

    entries = tree_manifest(source_project, "gfxstream source project")
    return git_head, entries


def manifest_digest(entries: list[dict[str, Any]]) -> str:
    return sha256_bytes(json.dumps(entries, sort_keys=True, separators=(",", ":")).encode("utf-8"))


def reviewed_source_snapshot(
    source_project: Path, entries: list[dict[str, Any]]
) -> dict[str, Any]:
    """Bind a pre-captured tree manifest to the reviewed nested-repo HEAD."""

    source_project = directory(source_project, "gfxstream source project")
    git_head = run(["/usr/bin/git", "-C", str(source_project), "rev-parse", "HEAD"]).strip()
    if git_head != SOURCE_COMMIT:
        fail(
            "gfxstream source project is not at the reviewed commit: "
            f"expected {SOURCE_COMMIT}, got {git_head or '<empty>'}"
        )
    return {
        "git_head": git_head,
        "file_count": len(entries),
        "manifest_sha256": manifest_digest(entries),
    }


def source_project_snapshot(source_project: Path) -> dict[str, Any]:
    """Hash the pinned gfxstream project used to seed a complete overlay."""

    git_head, entries = source_project_manifest(source_project)
    return {
        "git_head": git_head,
        "file_count": len(entries),
        "manifest_sha256": manifest_digest(entries),
    }


def parse_patch_paths(patch: Path) -> set[str]:
    """Return project-relative patch paths, rejecting renames and escapes."""

    regular(patch, "GPU0043 patch")
    lines = patch.read_text(encoding="utf-8").splitlines()
    result: set[str] = set()
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.startswith("--- a/"):
            index += 1
            continue
        if index + 1 >= len(lines) or not lines[index + 1].startswith("+++ b/"):
            fail("GPU0043 patch has a malformed file header")
        old = line[6:].split("\t", 1)[0]
        new = lines[index + 1][6:].split("\t", 1)[0]
        if old != new:
            fail(f"GPU0043 patch changes a path: {old} -> {new}")
        for raw in (old, new):
            if Path(raw).is_absolute() or ".." in Path(raw).parts:
                fail(f"GPU0043 patch contains an unsafe path: {raw}")
        relative = old
        project_prefix = PROJECT.as_posix() + "/"
        if relative.startswith(project_prefix):
            relative = relative[len(project_prefix):]
        elif relative.startswith("host/") or relative.startswith("common/"):
            pass
        else:
            fail(
                "GPU0043 patch must target hardware/google/gfxstream or its "
                f"project-relative files: {relative}"
            )
        result.add(relative)
        index += 2
    if not result:
        fail("GPU0043 patch has no file headers")
    return result


def parse_depfile(path: Path) -> list[Path]:
    """Parse a compiler depfile while preserving escaped spaces."""

    regular(path, "dependency file")
    flattened = path.read_text(encoding="utf-8").replace("\\\n", " ")
    if ":" not in flattened:
        fail(f"dependency file has no target separator: {path}")
    _, body = flattened.split(":", 1)
    try:
        tokens = shlex.split(body)
    except ValueError as exc:
        fail(f"could not parse dependency file {path}: {exc}")
    result: list[Path] = []
    seen: set[str] = set()
    for token in tokens:
        dependency = Path(token)
        if not dependency.is_absolute():
            dependency = (path.parent / dependency).resolve()
        key = os.path.realpath(os.fspath(dependency))
        if key not in seen:
            seen.add(key)
            result.append(Path(key))
    return result


def dependency_identity(path: Path) -> dict[str, Any]:
    if not os.path.lexists(path):
        fail(f"dependency is missing: {path}")
    if path.is_symlink():
        resolved = path.resolve(strict=True)
        return {
            "path": str(path),
            "kind": "symlink",
            "link_target": os.readlink(path),
            "resolved_path": str(resolved),
            "sha256": sha256_file(resolved, f"resolved dependency {path}"),
            "size_bytes": resolved.stat().st_size,
        }
    return {
        "path": str(path),
        "kind": "regular",
        "sha256": sha256_file(path, f"dependency {path}"),
        "size_bytes": path.stat().st_size,
    }


def dependency_identity_key(
    identity: dict[str, Any],
    *,
    source_root: Path,
    baseline: Path,
    additional_projects: Iterable[Path] = (),
) -> tuple[str, ...]:
    """Return the stable identity used when comparing depfile snapshots.

    Compiler depfiles are allowed to spell the same input differently.  In
    particular, clang may canonicalize an ancestor SDK symlink while the
    persisted receipt records the symlink spelling, and a staged overlay may
    be used for one invocation while the original source tree is used for the
    accepted GPU0042 invocation.  The baseline loader still verifies the
    recorded path, type, size, and bytes exactly.  Reuse proof then compares
    equivalent path spellings by project-relative path (or canonical external
    path) plus content digest.
    """

    raw_path = identity.get("path")
    if not isinstance(raw_path, str) or not raw_path:
        fail("dependency identity has no path")
    path = Path(raw_path)
    relative = project_relative(
        path,
        source_root=source_root,
        baseline=baseline,
        additional_projects=additional_projects,
    )
    if relative is not None:
        location = ("project", relative)
    else:
        resolved = identity.get("resolved_path")
        if not isinstance(resolved, str) or not resolved:
            resolved = os.path.realpath(os.fspath(path))
        location = ("external", os.path.realpath(resolved))
    digest = require_hash(identity.get("sha256"), f"dependency {raw_path}.sha256")
    size = identity.get("size_bytes")
    if not isinstance(size, int) or size < 0:
        fail(f"dependency {raw_path}.size_bytes is invalid")
    return (*location, digest, str(size))


def validate_persisted_dependency_records(
    raw_records: Any,
    *,
    member: str,
    source_root: Path,
    baseline: Path,
    additional_projects: Iterable[Path] = (),
) -> list[dict[str, Any]]:
    """Verify and normalize a receipt's dependency snapshot.

    The returned records retain the receipt's type/link metadata but use the
    stable path that actually exists in the current baseline.  That lets the
    reuse proof distinguish a real content change from a deleted staging path
    without treating a symlink spelling change as a source change.
    """

    if not isinstance(raw_records, list) or not raw_records:
        fail(f"GPU0042 persisted dependency records are missing for {member}")
    validated: list[dict[str, Any]] = []
    for item in raw_records:
        if not isinstance(item, dict) or not isinstance(item.get("path"), str):
            fail(f"GPU0042 persisted dependency record is malformed for {member}")
        dependency = normalize_dependency_path(
            Path(item["path"]),
            source_root=source_root,
            baseline=baseline,
            additional_projects=additional_projects,
        )
        actual_identity = dependency_identity(dependency)
        expected_identity = dict(item)
        expected_identity["path"] = str(dependency)
        if actual_identity != expected_identity:
            fail(f"GPU0042 persisted dependency hash drifted for {member}: {dependency}")
        validated.append(expected_identity)
    return validated


def project_relative(
    path: Path,
    *,
    source_root: Path,
    baseline: Path,
    additional_projects: Iterable[Path] = (),
) -> str | None:
    """Normalize source/overlay/depfile paths to gfxstream-relative spelling."""

    candidates = [
        source_root / PROJECT,
        baseline / "overlay" / PROJECT,
        baseline / "source" / PROJECT,
        *additional_projects,
    ]
    resolved = Path(os.path.realpath(os.fspath(path)))
    for root in candidates:
        root_resolved = Path(os.path.realpath(os.fspath(root)))
        try:
            return resolved.relative_to(root_resolved).as_posix()
        except ValueError:
            continue
    return None


def normalize_dependency_path(
    path: Path,
    *,
    source_root: Path,
    baseline: Path,
    additional_projects: Iterable[Path] = (),
) -> Path:
    """Map deleted GPU0041/GPU0042 staging paths to stable source origins."""

    if os.path.lexists(path):
        # Canonicalize ancestor symlinks (for example MacOSX27.0.sdk ->
        # MacOSX.sdk) while retaining a direct symlink as a typed dependency.
        return path if path.is_symlink() else Path(os.path.realpath(os.fspath(path)))
    raw = os.fspath(path)
    marker = "/hardware/google/gfxstream/"
    if marker not in raw:
        return path
    relative = raw.split(marker, 1)[1]
    roots = [baseline / "overlay" / PROJECT, *additional_projects, source_root / PROJECT]
    for root in roots:
        candidate = root / relative
        if os.path.lexists(candidate):
            return candidate
    return path


def receipt_member_paths(receipt: dict[str, Any]) -> list[str]:
    archive = receipt.get("archive")
    if not isinstance(archive, dict):
        fail("GPU0042 receipt has no archive record")
    members = archive.get("members")
    if not isinstance(members, list) or not members:
        fail("GPU0042 archive.members must be a non-empty list")
    if any(not isinstance(member, str) or not member.endswith(".o") for member in members):
        fail("GPU0042 archive.members contains an invalid member")
    if len(set(members)) != len(members):
        fail("GPU0042 archive.members contains duplicates")
    return list(members)


def resolve_baseline_receipt(baseline: Path, explicit: Path | None) -> Path:
    if explicit is not None:
        path = absolute(explicit, "GPU0042 receipt")
        regular(path, "GPU0042 receipt")
        return path
    for path in (baseline / "candidate-receipt.json", baseline / "build/backend-static-current-0042/receipt.json"):
        if path.is_file() and not path.is_symlink():
            return path
    fail("GPU0042 candidate receipt was not found")


def load_gpu0042_baseline(baseline: Path, receipt_path: Path, source_root: Path) -> dict[str, Any]:
    directory(baseline, "GPU0042 baseline candidate")
    receipt = read_json(receipt_path, "GPU0042 candidate receipt")
    if receipt.get("schema") != BASELINE_SCHEMA or receipt.get("candidate") != "GPU0042":
        fail("baseline receipt is not the accepted GPU0042 candidate schema")
    if receipt.get("status") != "built_candidate_external_incremental":
        fail("GPU0042 baseline receipt is not an external incremental candidate")
    if receipt.get("scope_status") != "candidate_only_not_installed":
        fail("GPU0042 baseline receipt is not candidate_only_not_installed")
    source_inputs = receipt.get("source_inputs")
    if not isinstance(source_inputs, dict) or source_inputs.get("gfxstream_commit") != SOURCE_COMMIT:
        fail("GPU0042 baseline does not bind the reviewed gfxstream commit")
    source_origins: list[Path] = []
    baseline_source = source_inputs.get("baseline_candidate")
    if isinstance(baseline_source, str) and baseline_source:
        source_origins.append(Path(baseline_source).expanduser().resolve() / "source" / PROJECT)
    members = receipt_member_paths(receipt)
    object_root = baseline / "build/backend-static-current-0042/objects"
    archive_path = baseline / "build/backend-static-current-0042/archives/libgfxstream_backend_static.current0042.a"
    regular(archive_path, "GPU0042 static archive")
    archive_record = receipt.get("archive")
    if not isinstance(archive_record, dict):
        fail("GPU0042 receipt has no archive record")
    if sha256_file(archive_path, "GPU0042 static archive") != require_hash(archive_record.get("sha256"), "GPU0042 archive.sha256"):
        fail("GPU0042 static archive hash drifted from its receipt")
    if archive_record.get("size_bytes") not in (None, archive_path.stat().st_size):
        fail("GPU0042 static archive size drifted from its receipt")
    records: dict[str, dict[str, Any]] = {}
    closure = receipt.get("dependency_closure")
    source_paths = closure.get("source_relative_paths", {}) if isinstance(closure, dict) else {}
    if not isinstance(source_paths, dict):
        source_paths = {}
    persisted_dependencies = closure.get("dependency_records", {}) if isinstance(closure, dict) else {}
    if not isinstance(persisted_dependencies, dict):
        fail("GPU0042 dependency_closure.dependency_records is missing")
    compile_results = receipt.get("compile_results")
    if not isinstance(compile_results, list):
        fail("GPU0042 receipt has no compile_results")
    compile_by_member = {
        item.get("member"): item
        for item in compile_results
        if isinstance(item, dict) and isinstance(item.get("member"), str)
    }
    if set(compile_by_member) != set(members):
        fail("GPU0042 compile_results do not cover archive.members")
    baseline_reuse = receipt.get("reuse_proof")
    reuse_checks = baseline_reuse.get("checks") if isinstance(baseline_reuse, dict) else None
    if not isinstance(reuse_checks, dict):
        fail("GPU0042 reuse_proof.checks is missing")
    receipt_reused = receipt.get("dependency_closure", {}).get("reused_members")
    if not isinstance(receipt_reused, list) or any(not isinstance(item, str) for item in receipt_reused):
        fail("GPU0042 dependency_closure.reused_members is missing")
    reused_members = set(receipt_reused)
    if not reused_members.issubset(set(members)):
        fail("GPU0042 dependency_closure.reused_members contains an unknown member")
    depfile_contract = receipt.get("depfile_contract")
    depfile_contract_by_member = {
        item.get("member"): item
        for item in depfile_contract.get("depfiles", [])
        if isinstance(depfile_contract, dict)
        and isinstance(depfile_contract.get("depfiles"), list)
        and isinstance(item, dict)
        and isinstance(item.get("member"), str)
    }
    overlay = receipt.get("overlay")
    overlay = overlay if isinstance(overlay, dict) else {}
    mirrored_sources = {
        item.get("member"): item
        for item in overlay.get("mirrored_affected_sources", [])
        if isinstance(overlay.get("mirrored_affected_sources"), list)
        and isinstance(item, dict)
        and isinstance(item.get("member"), str)
    }
    postimages = {
        item.get("path"): item
        for item in overlay.get("postimages", [])
        if isinstance(overlay.get("postimages"), list)
        and isinstance(item, dict)
        and isinstance(item.get("path"), str)
    }
    baseline_affected = receipt.get("dependency_closure", {}).get("affected_members")
    if not isinstance(baseline_affected, list) or any(not isinstance(item, str) for item in baseline_affected):
        fail("GPU0042 dependency_closure.affected_members is missing")
    baseline_affected_members = set(baseline_affected)
    if not baseline_affected_members.issubset(set(members)):
        fail("GPU0042 dependency_closure.affected_members contains an unknown member")
    for member in members:
        object_path = object_root / member
        depfile_path = object_root / f"{member}.d"
        regular(object_path, f"GPU0042 object {member}")
        regular(depfile_path, f"GPU0042 depfile {member}")
        compile_record = compile_by_member[member]
        recorded_object_sha = require_hash(compile_record.get("object_sha256"), f"GPU0042 compile_results.{member}.object_sha256")
        recorded_depfile_sha = require_hash(compile_record.get("depfile_sha256"), f"GPU0042 compile_results.{member}.depfile_sha256")
        actual_object_sha = sha256_file(object_path, f"GPU0042 object {member}")
        actual_depfile_sha = sha256_file(depfile_path, f"GPU0042 depfile {member}")
        if actual_object_sha != recorded_object_sha or actual_depfile_sha != recorded_depfile_sha:
            fail(f"GPU0042 persisted compile hash does not match final object/depfile for {member}")
        contract = depfile_contract_by_member.get(member)
        if isinstance(contract, dict):
            if require_hash(contract.get("sha256"), f"GPU0042 depfile_contract.{member}.sha256") != actual_depfile_sha:
                fail(f"GPU0042 depfile_contract hash does not match final depfile for {member}")
        persisted = validate_persisted_dependency_records(
            persisted_dependencies.get(member),
            member=member,
            source_root=source_root,
            baseline=baseline,
            additional_projects=source_origins,
        )
        source_rel = source_paths.get(member)
        if not isinstance(source_rel, str) or not source_rel:
            source_value = compile_record.get("source")
            if not isinstance(source_value, str):
                fail(f"GPU0042 source path is missing for {member}")
            normalized = project_relative(
                Path(source_value),
                source_root=source_root,
                baseline=baseline,
                additional_projects=source_origins,
            )
            if normalized is None:
                fail(f"GPU0042 source path is outside gfxstream for {member}")
            source_rel = normalized
        source_candidates = [baseline / "overlay" / PROJECT / source_rel]
        source_candidates.extend(origin / source_rel for origin in source_origins)
        source_candidates.append(source_root / PROJECT / source_rel)
        source_candidate = next((path for path in source_candidates if path.is_file() and not path.is_symlink()), None)
        if source_candidate is None:
            fail(f"GPU0042 source is not available for {member}: {source_rel}")
        regular(source_candidate, f"GPU0042 source {member}")
        # The accepted GPU0042 receipt has two dependency snapshots.  The
        # closure records describe the preimage graph used to select affected
        # members; its postimage depfiles are authoritative for members that
        # were reused after GPU0042's own overlay was compiled.  Reusing the
        # preimage list here would silently omit headers introduced by that
        # overlay (for example meomeo_surface_transport.h).
        reuse_check = reuse_checks.get(member)
        expected_source_sha: str | None = None
        if isinstance(reuse_check, dict) and reuse_check.get("source_sha256") is not None:
            expected_source_sha = require_hash(reuse_check.get("source_sha256"), f"GPU0042 reuse source {member}")
        mirrored = mirrored_sources.get(member)
        if expected_source_sha is None and isinstance(mirrored, dict) and mirrored.get("sha256") is not None:
            expected_source_sha = require_hash(mirrored.get("sha256"), f"GPU0042 mirrored source {member}")
        postimage = postimages.get(source_rel)
        if expected_source_sha is None and isinstance(postimage, dict) and postimage.get("sha256") is not None:
            expected_source_sha = require_hash(postimage.get("sha256"), f"GPU0042 postimage source {member}")
        actual_source_sha = sha256_file(source_candidate, f"GPU0042 source {member}")
        if expected_source_sha is not None and actual_source_sha != expected_source_sha:
            fail(f"GPU0042 source hash does not match final source evidence for {member}")
        final_dependencies = [
            dependency_identity(
                normalize_dependency_path(
                    dependency,
                    source_root=source_root,
                    baseline=baseline,
                    additional_projects=source_origins,
                )
            )
            for dependency in parse_depfile(depfile_path)
        ]
        if isinstance(contract, dict):
            contract_count = contract.get("dependency_count")
            if not isinstance(contract_count, int) or contract_count < len(final_dependencies):
                fail(f"GPU0042 depfile dependency count drifted for {member}")
        dependency_snapshot_source = "gpu0042_final_depfile_revalidated"
        if member in reused_members:
            if not isinstance(reuse_check, dict) or reuse_check.get("passed") is not True:
                fail(f"GPU0042 reuse proof is not passed for reused member {member}")
            reuse_raw = reuse_check.get("dependency_hashes")
            persisted = validate_persisted_dependency_records(
                reuse_raw,
                member=member,
                source_root=source_root,
                baseline=baseline,
                additional_projects=source_origins,
            )
            if reuse_check.get("dependency_count") != len(persisted):
                fail(f"GPU0042 reuse dependency count drifted for {member}")
            if require_hash(reuse_check.get("object_sha256"), f"GPU0042 reuse object {member}") != actual_object_sha:
                fail(f"GPU0042 reuse object hash does not match final object for {member}")
            if require_hash(reuse_check.get("depfile_sha256"), f"GPU0042 reuse depfile {member}") != actual_depfile_sha:
                fail(f"GPU0042 reuse depfile hash does not match final depfile for {member}")
            if not reuse_check.get("dependency_hashes_rechecked_against_closure"):
                fail(f"GPU0042 reuse dependency records were not rechecked for {member}")
            current = [
                dependency_identity(
                    normalize_dependency_path(
                        dependency,
                        source_root=source_root,
                        baseline=baseline,
                        additional_projects=source_origins,
                    )
                )
                for dependency in parse_depfile(depfile_path)
            ]
            expected_keys = {
                dependency_identity_key(
                    item,
                    source_root=source_root,
                    baseline=baseline,
                    additional_projects=source_origins,
                )
                for item in persisted
            }
            actual_keys = {
                dependency_identity_key(
                    item,
                    source_root=source_root,
                    baseline=baseline,
                    additional_projects=source_origins,
                )
                for item in current
            }
            if actual_keys != expected_keys:
                fail(f"GPU0042 final depfile does not match persisted reuse records for {member}")
            dependency_snapshot_source = "gpu0042_reuse_proof"
        else:
            # GPU0042's affected-member proof intentionally stores the
            # preimage closure, while its final depfile contract stores only
            # counts/hashes.  Capture the final depfile's complete dependency
            # identities now so GPU0043 can prove no patched path is reached;
            # the receipt still binds the object, depfile, and source bytes.
            persisted = final_dependencies
        source_matches = [
            item for item in persisted
            if project_relative(
                Path(item["path"]),
                source_root=source_root,
                baseline=baseline,
                additional_projects=source_origins,
            ) == source_rel
        ]
        if not source_matches or any(
            require_hash(item.get("sha256"), f"GPU0042 source dependency {member}") != sha256_file(source_candidate, f"GPU0042 source {member}")
            for item in source_matches
        ):
            fail(f"GPU0042 source hash is not bound by persisted dependency records for {member}")
        records[member] = {
            "member": member,
            "source_rel": source_rel,
            "source": source_candidate,
            "object": object_path,
            "depfile": depfile_path,
            "object_sha256": actual_object_sha,
            "depfile_sha256": actual_depfile_sha,
            "source_sha256": actual_source_sha,
            "expected_source_sha256": expected_source_sha,
            "expected_object_sha256": recorded_object_sha,
            "expected_depfile_sha256": recorded_depfile_sha,
            "command": compile_record.get("command"),
            "compile_record": compile_record,
            "persisted_dependencies": persisted,
            "dependency_snapshot_source": dependency_snapshot_source,
        }
    backend = baseline / "build/backend-preserved-lineage-0042/lib64/libgfxstream_backend.dylib"
    if not backend.is_file():
        backend = baseline / "emulator/lib64/libgfxstream_backend.dylib"
    regular(backend, "GPU0042 backend")
    link_record = receipt.get("link")
    if not isinstance(link_record, dict) or require_hash(link_record.get("sha256"), "GPU0042 link.sha256") != sha256_file(backend, "GPU0042 backend"):
        fail("GPU0042 backend hash drifted from its receipt")
    return {
        "candidate": baseline,
        "receipt_path": receipt_path,
        "receipt": receipt,
        "members": members,
        "records": records,
        "object_root": object_root,
        "archive": archive_path,
        "backend": backend,
        "backend_sha256": sha256_file(backend, "GPU0042 backend"),
        "source_root": source_root,
        "source_origins": source_origins,
    }


def dependency_closure(baseline: dict[str, Any], patch_paths: set[str]) -> dict[str, Any]:
    affected: set[str] = set()
    dependency_records: dict[str, list[dict[str, Any]]] = {}
    source_relative_paths: dict[str, str] = {}
    for member in baseline["members"]:
        record = baseline["records"][member]
        source_relative_paths[member] = record["source_rel"]
        if record["source_rel"] in patch_paths:
            affected.add(member)
        dependencies = [
            normalize_dependency_path(
                dependency,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            )
            for dependency in parse_depfile(record["depfile"])
        ]
        dependency_records[member] = []
        for dependency in dependencies:
            identity = dependency_identity(dependency)
            dependency_records[member].append(identity)
            relative = project_relative(
                dependency,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            )
            if relative in patch_paths:
                affected.add(member)
    if not affected:
        fail("GPU0043 patch does not reach any GPU0042 translation unit")
    reused = [member for member in baseline["members"] if member not in affected]
    return {
        "affected_members": sorted(affected),
        "affected_count": len(affected),
        "reused_members": reused,
        "reused_count": len(reused),
        "member_count": len(baseline["members"]),
        "source_relative_paths": source_relative_paths,
        "dependency_records": dependency_records,
        "closure_policy": "depfile_reachability_from_gpu0042_final_objects",
    }


def reuse_proof(baseline: dict[str, Any], closure: dict[str, Any], patch_paths: set[str]) -> dict[str, Any]:
    failures: list[dict[str, Any]] = []
    checks: dict[str, Any] = {}
    affected = set(closure["affected_members"])
    for member in closure["reused_members"]:
        record = baseline["records"][member]
        reasons: list[str] = []
        expected_source = record.get("expected_source_sha256")
        expected_object = record.get("expected_object_sha256")
        expected_depfile = record.get("expected_depfile_sha256")
        if not isinstance(expected_source, str):
            reasons.append("missing_expected_source_sha256")
        elif sha256_file(record["source"], f"GPU0042 source {member}") != expected_source:
            reasons.append("source_sha256")
        if not isinstance(expected_object, str):
            reasons.append("missing_expected_object_sha256")
        elif sha256_file(record["object"], f"GPU0042 object {member}") != expected_object:
            reasons.append("object_sha256")
        if not isinstance(expected_depfile, str):
            reasons.append("missing_expected_depfile_sha256")
        elif sha256_file(record["depfile"], f"GPU0042 depfile {member}") != expected_depfile:
            reasons.append("depfile_sha256")
        current_dependencies = [
            normalize_dependency_path(
                dependency,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            )
            for dependency in parse_depfile(record["depfile"])
        ]
        recorded = {
            dependency_identity_key(
                item,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            ): item
            for item in record["persisted_dependencies"]
        }
        for dependency in current_dependencies:
            identity = dependency_identity(dependency)
            key = dependency_identity_key(
                identity,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            )
            if key not in recorded:
                reasons.append(f"dependency:{identity['path']}")
            relative = project_relative(
                dependency,
                source_root=baseline["source_root"],
                baseline=baseline["candidate"],
                additional_projects=baseline.get("source_origins", ()),
            )
            if relative in patch_paths:
                reasons.append(f"reaches_patch:{relative}")
        checks[member] = {
            "passed": not reasons,
            "failure_reasons": reasons,
            "dependency_count": len(current_dependencies),
            "baseline_dependency_snapshot": record.get(
                "dependency_snapshot_source", "unknown"
            ),
        }
        if reasons:
            failures.append({"member": member, "reasons": reasons})
    return {
        "eligible": not failures and len(checks) == len(closure["reused_members"]),
        "reused_members": closure["reused_members"] if not failures else [],
        "checks": checks,
        "failures": failures,
        "fallback": "rejected_full_rebuild_not_allowed",
        "full_engine_build": False,
    }


def load_patch_provenance(path: Path) -> dict[str, Any]:
    provenance = read_json(path, "GPU0043 patch provenance")
    if provenance.get("scope_status") not in {"prepared_not_applied", "candidate_only_not_installed"}:
        fail("GPU0043 patch provenance must be prepared_not_applied or candidate_only_not_installed")
    if provenance.get("target_project") not in {None, PROJECT.as_posix()}:
        fail("GPU0043 patch provenance targets a different project")
    commit = provenance.get("baseline_commit")
    if commit is not None and commit != SOURCE_COMMIT:
        fail("GPU0043 patch provenance baseline commit differs from the GPU0042 source")
    return provenance


def validate_identity_lineage(provenance: dict[str, Any], patch_paths: set[str]) -> dict[str, Any] | None:
    identity = provenance.get("native_identity_lineage")
    if identity is None:
        identity = provenance.get("identity_scope")
    if identity is None:
        identity = provenance.get("identity")
    identity_paths = {path for path in patch_paths if Path(path).name in {"render_control.cpp", "render_thread.cpp", "render_thread_info.cpp"}}
    if identity is None and identity_paths:
        fail("GPU0043 native identity patch requires a native_identity_lineage record")
    if identity is None:
        return None
    if not isinstance(identity, dict):
        fail("GPU0043 native identity lineage must be an object")
    if identity.get("scope") != "android-package-list":
        fail("GPU0043 native identity lineage scope must be android-package-list")
    for key in ("target_packages_environment", "scope_environment"):
        if not isinstance(identity.get(key), str) or not identity[key]:
            fail(f"GPU0043 native identity lineage has no {key}")
    return identity


def make_plan(args: argparse.Namespace) -> dict[str, Any]:
    patch = absolute(args.patch, "GPU0043 patch")
    provenance_path = absolute(args.provenance, "GPU0043 patch provenance")
    source_root = absolute(args.source_root, "Android Engine source root")
    baseline_path = absolute(args.baseline_candidate, "GPU0042 baseline candidate")
    receipt_path = resolve_baseline_receipt(baseline_path, args.baseline_receipt)
    patch_paths = parse_patch_paths(patch)
    provenance = load_patch_provenance(provenance_path)
    identity = validate_identity_lineage(provenance, patch_paths)
    baseline = load_gpu0042_baseline(baseline_path, receipt_path, source_root)
    source_snapshot = source_project_snapshot(source_root / PROJECT)
    closure = dependency_closure(baseline, patch_paths)
    reuse = reuse_proof(baseline, closure, patch_paths)
    if not reuse["eligible"]:
        fail("GPU0043 reuse proof failed; full engine rebuild is prohibited by this driver")
    if args.candidate_root is not None:
        candidate_root = absolute(args.candidate_root, "GPU0043 candidate root")
        if os.path.lexists(candidate_root):
            fail(f"GPU0043 candidate root already exists: {candidate_root}")
    else:
        candidate_root = None
    return {
        "schema": SCHEMA_PLAN,
        "status": "plan_ready",
        "candidate": "GPU0043",
        "baseline": {
            "candidate_root": str(baseline_path),
            "receipt_path": str(receipt_path),
            "receipt_sha256": sha256_file(receipt_path, "GPU0042 receipt"),
            "backend_sha256": baseline["backend_sha256"],
            "member_count": len(baseline["members"]),
            "members": baseline["members"],
        },
        "patch": {
            "path": str(patch),
            "sha256": sha256_file(patch, "GPU0043 patch"),
            "provenance_path": str(provenance_path),
            "provenance_sha256": sha256_file(provenance_path, "GPU0043 patch provenance"),
            "source_commit": SOURCE_COMMIT,
            "project": PROJECT.as_posix(),
            "paths": sorted(patch_paths),
        },
        "native_identity_lineage": identity,
        "source_inputs": {
            "source_root": str(source_root),
            "gfxstream_project": str(source_root / PROJECT),
            "gfxstream_project_snapshot": source_snapshot,
            "baseline_candidate": str(baseline_path),
            "baseline_closure": "GPU0042 final object/depfile directory",
            "staged_overlay_mode": "complete_pinned_project_plus_verified_gpu0042_overlay",
        },
        "dependency_closure": closure,
        "reuse_proof": reuse,
        "resource_binding": {
            "mode": "incremental_only",
            "compile_member_count": closure["affected_count"],
            "reused_member_count": closure["reused_count"],
            "full_engine_build": False,
            "full_rebuild_fallback": False,
        },
        "candidate_output": str(candidate_root) if candidate_root else None,
        "validation_limits": [
            "plan mode performs no compiler, linker, VM, ADB, GUI, install, or package mutation",
            "the closure is derived from GPU0042 final depfiles and never uses a fixed 14/9 partition",
            "reuse is rejected if any recorded source/object/depfile/dependency hash drifts",
            "GPU0042 members without a historical postimage dependency list use a final depfile revalidation bound to the receipt object/depfile/source hashes",
            "full engine rebuild and software-rendering fallback are prohibited",
            "the active model marker and package scope marker are created by the separate typed derive step",
        ],
    }


def replace_command_path(command: list[str], old: str, new: str) -> list[str]:
    return [new if token == old else token.replace(old, new) for token in command]


def baseline_compile_command(baseline: dict[str, Any], member: str) -> list[str]:
    record = baseline["records"][member]
    command = record.get("command")
    if isinstance(command, list) and all(isinstance(token, str) for token in command):
        return list(command)
    # Reused GPU0042 members intentionally have no compiler command.  The
    # accepted GPU0041 receipt carries the recipe for the same member.
    baseline_candidate = Path(str(baseline["receipt"].get("source_inputs", {}).get("baseline_candidate", "")))
    receipt_path = baseline_candidate / "build/backend-static-current-0041/receipt.json"
    if not receipt_path.is_file():
        fail(f"no compile recipe is available for {member}")
    receipt = read_json(receipt_path, "GPU0041 compile recipe receipt")
    for item in receipt.get("compile_results", []) if isinstance(receipt.get("compile_results"), list) else []:
        if isinstance(item, dict) and item.get("member") == member and isinstance(item.get("command"), list):
            return list(item["command"])
    for item in receipt.get("recipes", []) if isinstance(receipt.get("recipes"), list) else []:
        if isinstance(item, dict) and item.get("member") == member and isinstance(item.get("command"), list):
            return list(item["command"])
    fail(f"GPU0041 receipt has no compile recipe for {member}")


def rewrite_compile_command(
    command: list[str],
    *,
    source: Path,
    object_path: Path,
    depfile: Path,
    old_source: Path | None = None,
    new_overlay_project: Path | None = None,
    canonical_project: Path | None = None,
) -> list[str]:
    rewritten = list(command)
    for option, value in (("-MT", str(object_path)), ("-MF", str(depfile)), ("-o", str(object_path))):
        if option in rewritten:
            index = rewritten.index(option)
            if index + 1 >= len(rewritten):
                fail(f"compiler command has incomplete {option}")
            rewritten[index + 1] = value
    if "-c" not in rewritten:
        fail("compiler command has no -c")
    source_index = rewritten.index("-c") + 1
    if source_index >= len(rewritten):
        fail("compiler command has no source after -c")
    rewritten[source_index] = str(source)
    if old_source is not None:
        rewritten = [token.replace(str(old_source), str(source)) for token in rewritten]
    if new_overlay_project is not None:
        # The GPU0042 compiler recipes point at their temporary overlay.  The
        # new candidate must resolve patched headers from its own overlay,
        # while retaining the original source tree for unpatched dependencies.
        marker = "/overlay/hardware/google/gfxstream"
        new_prefix = str(new_overlay_project)
        rewritten_tokens: list[str] = []
        for token in rewritten:
            if marker not in token:
                rewritten_tokens.append(token)
                continue
            suffix = token[token.index(marker) + len(marker):]
            option_prefix = "-I" if token.startswith("-I") else ""
            rewritten_tokens.append(option_prefix + new_prefix + suffix)
        rewritten = rewritten_tokens
        if canonical_project is not None:
            # The accepted command line contains both direct gfxstream roots
            # and roots spelled through external/qemu/../../hardware.  The
            # latter normalize to the canonical source tree and therefore
            # bypass the staged project even when the overlay roots appear
            # first.  Rewrite every absolute argument that resolves inside
            # the canonical project, including attached -Ifoo spellings, to
            # the corresponding path in the complete staged project.  Keep
            # unrelated Android/QEMU dependencies on their original roots.
            canonical_root = Path(os.path.abspath(os.fspath(canonical_project)))
            staged_root = Path(os.path.abspath(os.fspath(new_overlay_project)))

            def rewrite_project_argument(token: str) -> str:
                option = ""
                raw = token
                for prefix in (
                    "-isystem",
                    "-iquote",
                    "-idirafter",
                    "-include",
                    "-imacros",
                    "-I",
                    "-F",
                ):
                    if token.startswith(prefix) and len(token) > len(prefix):
                        option = prefix
                        raw = token[len(prefix):]
                        break
                if not os.path.isabs(raw):
                    return token
                # Keep the command's lexical /var versus /private spelling;
                # realpath would rewrite that macOS alias and make the
                # generated command needlessly differ from the receipt.
                resolved = Path(os.path.abspath(os.path.normpath(raw)))
                try:
                    relative = resolved.relative_to(canonical_root)
                except ValueError:
                    return token
                return option + str(staged_root / relative)

            rewritten = [rewrite_project_argument(token) for token in rewritten]
        include_indices = [
            index
            for index, token in enumerate(rewritten)
            if token == "-I"
            or token.startswith("-I")
            or token in {"-isystem", "-iquote", "-idirafter"}
            or token.startswith(("-isystem", "-iquote", "-idirafter"))
        ]
        if include_indices:
            index = include_indices[0]
            rewritten[index:index] = [
                f"-I{new_overlay_project}",
                f"-I{new_overlay_project / 'host/include'}",
            ]
    return rewritten


def materialize_complete_project_overlay(
    source_project: Path,
    destination_project: Path,
    expected_source_snapshot: dict[str, Any] | None = None,
) -> Path:
    """Copy and verify the pinned project before any postimage is layered.

    The source is captured before and after the copy, and the destination is
    compared against the complete source manifest.  This bounded three-way
    check catches a source mutation during copying as well as a partial or
    altered staged copy.  GPU0042 postimages are deliberately layered by the
    caller only after this seed verification succeeds.
    """

    directory(source_project, "gfxstream source project")
    source_entries = tree_manifest(source_project, "gfxstream source project")
    source_snapshot = None
    if expected_source_snapshot is not None:
        source_snapshot = reviewed_source_snapshot(source_project, source_entries)
        if source_snapshot != expected_source_snapshot:
            fail(
                "gfxstream source snapshot changed between GPU0043 plan and build: "
                f"expected {expected_source_snapshot}, got {source_snapshot}"
            )
    if os.path.lexists(destination_project):
        fail(f"refusing to overwrite staged gfxstream project: {destination_project}")
    destination_project.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    # The nested .git metadata is not a source input and must not be copied
    # into the candidate staging root.
    shutil.copytree(
        source_project,
        destination_project,
        symlinks=True,
        ignore=shutil.ignore_patterns(".git"),
    )
    staged_entries = tree_manifest(destination_project, "staged gfxstream project")
    if staged_entries != source_entries:
        fail("staged gfxstream seed manifest does not match the planned source manifest")
    source_after_entries = tree_manifest(source_project, "gfxstream source project")
    if source_after_entries != source_entries:
        fail("gfxstream source project changed during staged copy")
    if expected_source_snapshot is not None:
        source_after = reviewed_source_snapshot(source_project, source_after_entries)
        if source_after != source_snapshot:
            fail(
                "gfxstream source project changed during staged copy: "
                f"before {source_snapshot}, after {source_after}"
            )
    return destination_project


def stage_overlay(
    stage: Path,
    baseline: Path,
    patch: Path,
    source_root: Path,
    baseline_receipt: Path,
    expected_source_snapshot: dict[str, Any] | None = None,
) -> Path:
    """Materialize a complete, immutable project overlay before patching.

    GPU0042's overlay is intentionally sparse.  Copying only its changed
    translation units lets quoted includes escape into the canonical source
    tree, so a transitive recompilation can silently consume a preimage
    header.  Seed the staged project from the pinned gfxstream tree, overlay
    the verified GPU0042 postimages, then apply GPU0043.  This keeps every
    quoted include inside one project root while preserving the existing
    baseline source/object/hash checks.
    """

    overlay = stage / "overlay"
    baseline_overlay = baseline / "overlay"
    source_project = source_root / PROJECT
    baseline_overlay_project = baseline_overlay / PROJECT if baseline_overlay.is_dir() else None
    if baseline_overlay_project is not None and not baseline_overlay_project.is_dir():
        fail("GPU0042 overlay has no gfxstream project tree")
    overlay_project = materialize_complete_project_overlay(
        source_project,
        overlay / PROJECT,
        expected_source_snapshot,
    )
    if baseline_overlay_project is not None:
        shutil.copytree(
            baseline_overlay_project,
            overlay_project,
            symlinks=True,
            dirs_exist_ok=True,
        )
    # The accepted GPU0042 overlay intentionally contains only its own
    # postimages.  GPU0043's process-scope patch updates the identity header
    # inherited from the GPU0041 source tree, so materialize any missing patch
    # paths from that recorded source origin before applying the patch.
    receipt = read_json(baseline_receipt, "GPU0042 candidate receipt")
    old_candidate = receipt.get("source_inputs", {}).get("baseline_candidate")
    if isinstance(old_candidate, str) and old_candidate:
        old_project = Path(old_candidate).expanduser().resolve() / "source" / PROJECT
        for relative in parse_patch_paths(patch):
            source = old_project / relative
            destination = overlay_project / relative
            if source.is_file() and not destination.exists():
                destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
                shutil.copy2(source, destination)
    for relative in parse_patch_paths(patch):
        if not (overlay_project / relative).exists():
            fail(f"GPU0043 patch path is absent from staged overlay: {relative}")
    # Patches are normally repository-root paths.  The fallback handles a
    # project-relative patch emitted by the native worker.
    probe = subprocess.run(
        ["/usr/bin/git", "-C", str(stage), "apply", "--check", "--directory=overlay", str(patch)],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if probe.returncode == 0:
        run(["/usr/bin/git", "-C", str(stage), "apply", "--directory=overlay", str(patch)])
        return overlay / PROJECT
    probe = subprocess.run(
        ["/usr/bin/git", "-C", str(overlay_project), "apply", "--check", str(patch)],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
    )
    if probe.returncode != 0:
        fail(f"GPU0043 patch does not apply to the GPU0042 overlay: {(probe.stderr or probe.stdout).strip()}")
    run(["/usr/bin/git", "-C", str(overlay_project), "apply", str(patch)])
    return overlay_project


def build_candidate(args: argparse.Namespace, plan: dict[str, Any]) -> dict[str, Any]:
    if args.candidate_root is None:
        fail("--candidate-root is required with --build")
    candidate_root = absolute(args.candidate_root, "GPU0043 candidate root")
    if os.path.lexists(candidate_root):
        fail(f"GPU0043 candidate root already exists: {candidate_root}")
    baseline = load_gpu0042_baseline(
        absolute(args.baseline_candidate, "GPU0042 baseline candidate"),
        absolute(args.baseline_receipt, "GPU0042 receipt") if args.baseline_receipt else resolve_baseline_receipt(absolute(args.baseline_candidate, "GPU0042 baseline candidate"), None),
        absolute(args.source_root, "Android Engine source root"),
    )
    closure = plan["dependency_closure"]
    stage = candidate_root.parent / f".{candidate_root.name}.{os.getpid()}.staging"
    if os.path.lexists(stage):
        fail(f"build staging path already exists: {stage}")
    published = False
    try:
        stage.mkdir(mode=0o700, parents=True)
        overlay_project = stage_overlay(
            stage,
            baseline["candidate"],
            absolute(args.patch, "GPU0043 patch"),
            baseline["source_root"],
            baseline["receipt_path"],
            plan.get("source_inputs", {}).get("gfxstream_project_snapshot"),
        )
        object_root = stage / OBJECT_RELATIVE
        object_root.mkdir(mode=0o755, parents=True)
        compile_results: list[dict[str, Any]] = []
        affected = set(closure["affected_members"])
        for member in baseline["members"]:
            record = baseline["records"][member]
            destination_object = object_root / member
            destination_depfile = object_root / f"{member}.d"
            if member not in affected:
                shutil.copy2(record["object"], destination_object)
                shutil.copy2(record["depfile"], destination_depfile)
                compile_results.append({
                    "member": member,
                    "status": "reused_verified",
                    "object": str(destination_object),
                    "object_sha256": sha256_file(destination_object, f"reused object {member}"),
                    "depfile": str(destination_depfile),
                    "depfile_sha256": sha256_file(destination_depfile, f"reused depfile {member}"),
                })
                continue
            source = overlay_project / record["source_rel"]
            regular(source, f"GPU0043 overlay source {member}")
            command = rewrite_compile_command(
                baseline_compile_command(baseline, member),
                source=source,
                object_path=destination_object,
                depfile=destination_depfile,
                old_source=record["source"],
                new_overlay_project=overlay_project,
                canonical_project=baseline["source_root"] / PROJECT,
            )
            run(command, cwd=overlay_project)
            regular(destination_object, f"compiled object {member}")
            regular(destination_depfile, f"compiled depfile {member}")
            postimage_dependencies = []
            for dependency in parse_depfile(destination_depfile):
                relative = project_relative(
                    dependency,
                    source_root=baseline["source_root"],
                    baseline=baseline["candidate"],
                    additional_projects=[overlay_project, *baseline.get("source_origins", ())],
                )
                if relative in plan["patch"]["paths"] and str(dependency).startswith(str(overlay_project) + os.sep):
                    postimage_dependencies.append(relative)
            compile_results.append({
                "member": member,
                "status": "compiled",
                "architecture": "arm64",
                "source": str(source),
                "object": str(destination_object),
                "object_sha256": sha256_file(destination_object, f"compiled object {member}"),
                "depfile": str(destination_depfile),
                "depfile_sha256": sha256_file(destination_depfile, f"compiled depfile {member}"),
                "postimage_dependencies": sorted(set(postimage_dependencies)),
            })

        postimage_evidence = sorted({
            dependency
            for result in compile_results
            for dependency in result.get("postimage_dependencies", [])
        })
        if postimage_evidence != sorted(plan["patch"]["paths"]):
            fail(
                "GPU0043 compiled depfiles do not prove use of every patch postimage: "
                f"expected {sorted(plan['patch']['paths'])}, got {postimage_evidence}"
            )

        archive = stage / STATIC_RELATIVE
        archive.parent.mkdir(mode=0o755, parents=True)
        run(["/usr/bin/ar", "-rcs", str(archive), *[str(object_root / member) for member in baseline["members"]]])
        if shutil.which("ranlib"):
            run(["/usr/bin/ranlib", str(archive)])

        output = stage / BACKEND_RELATIVE
        output.parent.mkdir(mode=0o755, parents=True)
        link_command = baseline["receipt"].get("link", {}).get("command")
        if not isinstance(link_command, str) or not link_command:
            fail("GPU0042 receipt link.command is missing")
        command = shlex.split(link_command)
        command = [
            str(archive) if "backend-static-current-0042" in token and token.endswith(".a") else token
            for token in command
        ]
        if "-o" not in command:
            fail("GPU0042 link command has no -o")
        command[command.index("-o") + 1] = str(output)
        run(command)
        regular(output, "GPU0043 linked backend")
        candidate_sha = sha256_file(output, "GPU0043 linked backend")
        if Path("/usr/bin/codesign").is_file():
            run(["/usr/bin/codesign", "--verify", "--strict", str(output)])
        input_fingerprint = sha256_bytes(
            json.dumps(plan, sort_keys=True, separators=(",", ":")).encode("utf-8")
        )
        receipt = {
            "schema": SCHEMA_RECEIPT,
            "candidate": "GPU0043",
            "status": "built_candidate_external_incremental",
            "scope_status": "candidate_only_not_installed",
            "created_at": dt.datetime.now(dt.timezone.utc).isoformat(),
            "candidate_root": str(candidate_root),
            "source_inputs": plan["source_inputs"],
            "baseline_gpu0042": plan["baseline"],
            "patch": plan["patch"],
            "native_identity_lineage": plan.get("native_identity_lineage"),
            "input_fingerprint_sha256": input_fingerprint,
            "dependency_closure": closure,
            "reuse_proof": plan["reuse_proof"],
            "compile_results": compile_results,
            "postimage_dependency_evidence": postimage_evidence,
            "archive": {
                **receipt_artifact_paths(stage, candidate_root, STATIC_RELATIVE),
                "sha256": sha256_file(archive, "GPU0043 static archive"),
                "size_bytes": archive.stat().st_size,
                "members": baseline["members"],
                "member_count": len(baseline["members"]),
                "status": "verified",
            },
            "link": {
                **receipt_artifact_paths(stage, candidate_root, BACKEND_RELATIVE),
                "sha256": candidate_sha,
                "size_bytes": output.stat().st_size,
                "status": "verified",
                "command": shlex.join(command),
                "signature": {"strict_verify": Path("/usr/bin/codesign").is_file()},
            },
            "verification": {
                "full_engine_build": False,
                "software_rendering_fallback": False,
                "vm_adb_gui_performed": False,
                "dynamic_depfile_closure": True,
            },
        }
        receipt_path = stage / "candidate-receipt.json"
        write_json_create_only(receipt_path, receipt, mode=0o600)
        os.replace(stage, candidate_root)
        published = True
        receipt["candidate_root"] = str(candidate_root)
        return {"status": "built_candidate_external_incremental", "candidate_root": str(candidate_root), "backend": str(candidate_root / BACKEND_RELATIVE), "backend_sha256": candidate_sha, "receipt": str(candidate_root / "candidate-receipt.json"), "affected_members": closure["affected_members"], "reused_members": closure["reused_members"]}
    finally:
        if not published and os.path.lexists(stage):
            shutil.rmtree(stage)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", required=True, type=Path)
    parser.add_argument("--baseline-candidate", required=True, type=Path)
    parser.add_argument("--baseline-receipt", type=Path)
    parser.add_argument("--patch", required=True, type=Path)
    parser.add_argument("--provenance", required=True, type=Path)
    parser.add_argument("--candidate-root", type=Path)
    parser.add_argument("--plan-output", type=Path)
    parser.add_argument("--build", action="store_true")
    parser.add_argument("--jobs", type=int, default=1)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        args = parse_args(sys.argv[1:] if argv is None else argv)
        if args.jobs < 1:
            fail("--jobs must be positive")
        plan = make_plan(args)
        if args.plan_output is not None:
            write_json_create_only(absolute(args.plan_output, "plan output"), plan)
        if args.build:
            print(json.dumps(build_candidate(args, plan), indent=2, sort_keys=True))
        else:
            print(json.dumps(plan, indent=2, sort_keys=True))
        return 0
    except CandidateBuildError as exc:
        print(f"build-gpu0043-candidate.py: error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
