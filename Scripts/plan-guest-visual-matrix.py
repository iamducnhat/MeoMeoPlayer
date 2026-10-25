#!/usr/bin/env python3
"""Build the bounded, restore-first Android visual QA matrix.

The planner is offline.  It never starts a guest, connects to ADB, changes a
guest setting, captures a screenshot, or opens a UI.  The opt-in audit worker
(``Scripts/audit-guest-visual-matrix.py``) consumes this plan only after it has
bound an explicit disposable session.

The matrix is intentionally honest about two boundaries in this checkout:

* portrait can be inspected through guest ADB, but the current native display
  transport has no orientation metadata, so it cannot be accepted as a host
  presentation pass;
* the 320 x 180 dp stress workspace is below MeoMeoHome's 225 dp support floor
  and is recorded as host-policy blocked rather than silently clamped or
  counted as rendered acceptance.

Every runnable case keeps Android's dynamic-color state intact.  The runner
captures the existing Monet/overlay state and restores every state it mutates;
it never installs a palette, changes a wallpaper, grants broad permissions,
force-stops the Root watcher, wipes guest data, or reconfigures the VM.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import sys
from typing import Any, NoReturn
from urllib.parse import unquote, urlparse


PLAN_SCHEMA = "meomeoplayer.guest-visual-matrix-plan.v3"
EXPECTED_MEMBERSHIP_SCHEMA = "meomeoplayer.b629-image-membership-readonly.v1"
RUNTIME_BINDING_SCHEMA = "meomeoplayer.runtime-app-binding-readonly.v1"
RUNTIME_BINDING_KIND = "runtime_app_binding"
IMAGE_MEMBERSHIP_KIND = "image_membership"
RUNTIME_BINDING_PRODUCER_CONTRACT = {
    "schema": RUNTIME_BINDING_SCHEMA,
    "binding_kind": RUNTIME_BINDING_KIND,
    "status": "PASSED",
    "required_top_level": (
        "release_id",
        "distribution_identity",
        "distribution_manifest",
        "source_contracts",
        "apps",
        "session_binding",
    ),
    "required_session_binding": ("deviceID", "epoch", "distribution_inventory_sha256"),
    "required_distribution_identity": (
        "kind",
        "release_id",
        "manifest_sha256",
        "engine_sha256",
        "adb_sha256",
        "distribution_inventory_sha256",
        "package_root",
    ),
    "required_app_fields": (
        "package",
        "version_name",
        "version_code",
        "apk_sha256",
        "resource_proof_path",
        "resource_proof_sha256",
        "signer_cert_sha256",
        "source_manifest_sha256",
    ),
    "required_resource_proof": {
        "schema": "meomeoplayer.android-app-resource-proof.v1",
        "status": "PASSED",
        "apps": ("home", "root"),
        "source_contracts": ("home", "root"),
    },
    "note": (
        "The runtime binding proves the exact APK bytes and source/resource evidence "
        "observed for one live session. The distribution inventory fingerprint is "
        "separate from any raw system image file hash. It is deliberately not an "
        "image-membership claim and must never be used as one."
    ),
}
RESOURCE_PROOF_SCHEMA = "meomeoplayer.android-app-resource-proof.v1"
EXPECTED_HOME = {
    "package": "dev.meomeoplayer.home",
    "version_name": "0.9.5",
    "version_code": 2026102209,
}
# The immutable b629 membership receipt currently tracked in recovery still
# contains Home 0.9.4.  Accept that receipt only as a legacy binding while the
# parent composes the 0.9.5 image; the plan always reports the version read
# from the actual receipt.  This prevents a stale receipt from being presented
# as the new APK while keeping the offline planner runnable during the handoff.
LEGACY_HOME = {
    "package": "dev.meomeoplayer.home",
    "version_name": "0.9.4",
    "version_code": 2026102208,
}
EXPECTED_ROOT = {
    "package": "dev.meomeoplayer.root",
    "version_name": "0.5.8",
    "version_code": 2026102207,
}
DEFAULT_MEMBERSHIP = Path(
    "Documentation/PrivateRecovery/AndroidImageMembership-20261022.json"
)

# This is the product's compact accessibility envelope, not an Android
# platform limitation.  The host's physical envelope is kept separately so a
# case can be classified as blocked without pretending it passed.
MIN_LOGICAL_EDGE_DP = 225
MIN_PHYSICAL_WIDTH_PX = 320
MIN_PHYSICAL_HEIGHT_PX = 240
MAX_PHYSICAL_WIDTH_PX = 7680
MAX_PHYSICAL_HEIGHT_PX = 4320
ALLOWED_DENSITIES = {72, 120, 160, 240, 320, 480, 640}
ALLOWED_FONT_SCALES = {1.0, 1.3, 2.0}
REQUIRED_SURFACES = (
    "home",
    "drawer_empty",
    "drawer_filled",
    "root",
    "quick_settings",
)
BLOCKED_ORIENTATION_SURFACES = REQUIRED_SURFACES
PORTRAIT_900X1600_640_CASES = {
    "portrait-900x1600-640-font1-light": (1.0, "light"),
    "portrait-900x1600-640-font1-dark": (1.0, "dark"),
    "portrait-900x1600-640-font2-light": (2.0, "light"),
    "portrait-900x1600-640-font2-dark": (2.0, "dark"),
}


class MatrixPlanError(RuntimeError):
    """The offline plan or its immutable image binding is incomplete."""


def fail(message: str) -> NoReturn:
    raise MatrixPlanError(message)


def _read_json(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot read JSON membership {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"JSON membership must be an object: {path}")
    return value


def _is_sha256(value: Any) -> bool:
    return (
        isinstance(value, str)
        and len(value) == 64
        and all(character in "0123456789abcdefABCDEF" for character in value)
    )


def _safe_artifact_label(raw: Any, *, fallback: str) -> str:
    """Return a path label safe to persist in a portable plan.

    Runtime receipts may be produced on a workstation with private absolute
    paths.  The plan records the canonical artifact's final path component and
    its cryptographic digest; it never copies the workstation path into the
    portable QA artifact.
    """

    if not isinstance(raw, str) or not raw.strip():
        return fallback
    value = raw.strip().replace("\\", "/")
    label = value.rstrip("/").rsplit("/", 1)[-1]
    return label or fallback


def _relative_path_label(path: Path, root: Path) -> str:
    try:
        return path.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return path.name


def _local_path(raw: Any, *, root: Path, label: str) -> Path:
    if not isinstance(raw, str) or not raw.strip():
        fail(f"{label} is empty")
    parsed = urlparse(raw)
    if parsed.scheme and parsed.scheme != "file":
        fail(f"{label} must be a local file URL or path")
    value = unquote(parsed.path if parsed.scheme == "file" else raw)
    path = Path(value).expanduser()
    if not path.is_absolute():
        path = root / path
    return path.resolve()


def _image_inventory_sha256(manifest: dict[str, Any], image_directory: Path, package_root: Path) -> str:
    """Match AndroidRuntimeDistributionBinding.imageInventorySHA256 exactly."""

    try:
        relative_image_directory = image_directory.relative_to(package_root).as_posix()
    except ValueError:
        relative_image_directory = image_directory.as_posix()
    prefix = relative_image_directory.rstrip("/") + "/"
    entries = manifest.get("files")
    if not isinstance(entries, list):
        fail("distribution manifest has no files list")
    selected: list[dict[str, Any]] = []
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get("path"), str):
            fail("distribution manifest contains an invalid file record")
        if entry["path"] == relative_image_directory or entry["path"].startswith(prefix):
            selected.append(entry)
    records: list[str] = []
    for entry in sorted(selected, key=lambda item: str(item["path"])):
        path = entry.get("path")
        kind = entry.get("kind")
        size = entry.get("size")
        digest = entry.get("sha256")
        target = entry.get("target") or ""
        if not isinstance(kind, str) or isinstance(size, bool) or not isinstance(size, (int, float)):
            fail("distribution manifest image record has invalid kind or size")
        if not _is_sha256(digest):
            fail("distribution manifest image record has an invalid sha256")
        records.append("\x1f".join((path, kind, str(size), str(digest).lower(), str(target))))
    return hashlib.sha256("\n".join(records).encode("utf-8")).hexdigest()


def _verify_distribution_manifest(
    raw_manifest: Any,
    identity: dict[str, Any],
    *,
    root: Path,
) -> dict[str, Any]:
    if not isinstance(raw_manifest, dict):
        fail("runtime app binding has no distribution_manifest object")
    if raw_manifest.get("kind") != "managed_distribution_manifest":
        fail("runtime app binding distribution_manifest has an unexpected kind")
    manifest_path = _local_path(raw_manifest.get("path"), root=root, label="distribution manifest path")
    package_root = _local_path(identity.get("package_root"), root=root, label="distribution package root")
    image_directory = _local_path(
        raw_manifest.get("image_directory"),
        root=root,
        label="distribution image directory",
    )
    expected_manifest_sha = identity["manifest_sha256"]
    if raw_manifest.get("sha256") != expected_manifest_sha:
        fail("runtime app binding distribution manifest hash disagrees with distribution_identity")
    if not manifest_path.is_file():
        fail(f"distribution manifest is unavailable: {manifest_path}")
    if manifest_path.parent != package_root:
        fail("distribution manifest is outside the canonical distribution package_root")
    try:
        image_directory.relative_to(package_root)
    except ValueError:
        fail("distribution image directory is outside the canonical distribution package_root")
    try:
        observed_manifest_sha = hashlib.sha256(manifest_path.read_bytes()).hexdigest()
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot read distribution manifest {manifest_path}: {exc}")
    if observed_manifest_sha.lower() != str(expected_manifest_sha).lower():
        fail(
            "distribution manifest SHA-256 mismatch: "
            f"expected {expected_manifest_sha!r}, observed {observed_manifest_sha!r}"
        )
    if not isinstance(manifest, dict):
        fail("distribution manifest must be a JSON object")
    computed_inventory = _image_inventory_sha256(manifest, image_directory, manifest_path.parent)
    if computed_inventory != str(identity["distribution_inventory_sha256"]).lower():
        fail(
            "distribution inventory SHA-256 mismatch: "
            f"expected {identity['distribution_inventory_sha256']!r}, observed {computed_inventory!r}"
        )
    return {
        "kind": "managed_distribution_manifest",
        "path": _safe_artifact_label(str(manifest_path), fallback="system.json"),
        "image_directory": _safe_artifact_label(str(image_directory), fallback="image-directory"),
        "sha256": observed_manifest_sha.lower(),
        "distribution_inventory_sha256": computed_inventory,
    }


def _verify_manifest_source(
    root: Path,
    source: dict[str, Any],
    key: str,
) -> dict[str, Any]:
    """Validate one canonical source manifest and return a portable record."""

    manifest_path_raw = source.get("manifest_path")
    if not isinstance(manifest_path_raw, str) or not manifest_path_raw.strip():
        fail(f"runtime binding {key} source contract has no manifest_path")
    manifest_path = Path(manifest_path_raw).expanduser()
    if not manifest_path.is_absolute():
        manifest_path = root / manifest_path
    manifest_path = manifest_path.resolve()
    if not manifest_path.is_file():
        fail(f"runtime binding {key} manifest is unavailable: {manifest_path}")
    expected_sha = source.get("manifest_sha256")
    if not _is_sha256(expected_sha):
        fail(f"runtime binding {key} manifest_sha256 is not a 256-bit digest")
    try:
        digest = hashlib.sha256(manifest_path.read_bytes()).hexdigest()
    except OSError as exc:
        fail(f"cannot read runtime binding {key} manifest {manifest_path}: {exc}")
    if digest.lower() != str(expected_sha).lower():
        fail(
            f"runtime binding {key} manifest SHA-256 mismatch: "
            f"expected {expected_sha!r}, observed {digest!r}"
        )
    package = source.get("package")
    expected_package = EXPECTED_HOME["package"] if key == "home" else EXPECTED_ROOT["package"]
    if package != expected_package:
        fail(f"runtime binding {key} manifest package is not {expected_package!r}")
    version_name = source.get("version_name")
    version_code = source.get("version_code")
    if not isinstance(version_name, str) or not version_name.strip():
        fail(f"runtime binding {key} manifest has no version_name")
    if not isinstance(version_code, int) or isinstance(version_code, bool) or version_code <= 0:
        fail(f"runtime binding {key} manifest has no positive version_code")
    return {
        "manifest_path": _relative_path_label(manifest_path, root),
        "manifest_file": _relative_path_label(manifest_path, root),
        "manifest_sha256": str(expected_sha).lower(),
        "package": package,
        "version_name": version_name,
        "version_code": version_code,
    }


def _runtime_apps_by_package(raw_apps: Any) -> dict[str, dict[str, Any]]:
    """Normalize the producer's required list while rejecting duplicates."""

    if not isinstance(raw_apps, list):
        fail("runtime binding apps must be a list")
    apps: dict[str, dict[str, Any]] = {}
    for item in raw_apps:
        if not isinstance(item, dict):
            fail("runtime binding app entry must be an object")
        package = item.get("package")
        if not isinstance(package, str):
            fail("runtime binding app entry has no package")
        if package in apps:
            fail(f"runtime binding contains duplicate app {package!r}")
        if package not in {EXPECTED_HOME["package"], EXPECTED_ROOT["package"]}:
            fail(f"runtime binding contains an unexpected package: {package!r}")
        apps[package] = item
    if set(apps) != {EXPECTED_HOME["package"], EXPECTED_ROOT["package"]}:
        fail("runtime binding must contain exactly Home and Root app entries")
    return apps


def _load_resource_proof(
    proof_file: Path,
    expected_sha256: str,
    sources: dict[str, dict[str, Any]],
    apps: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Read the exact proof that vouches for both APKs and source manifests.

    The signer digest in a runtime receipt is intentionally scoped to this
    proof.  The planner does not pretend that it independently inspected the
    APK signing certificate when the producer only supplied a proof artifact.
    """

    if not proof_file.is_file():
        fail(f"resource proof is unavailable: {proof_file}")
    try:
        observed_sha = hashlib.sha256(proof_file.read_bytes()).hexdigest()
    except OSError as exc:
        fail(f"cannot read resource proof {proof_file}: {exc}")
    if observed_sha.lower() != expected_sha256.lower():
        fail(
            f"resource proof SHA-256 mismatch: expected {expected_sha256!r}, "
            f"observed {observed_sha!r}"
        )
    try:
        proof = json.loads(proof_file.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"cannot parse resource proof {proof_file}: {exc}")
    if not isinstance(proof, dict):
        fail("resource proof must be a JSON object")
    if proof.get("schema") != RESOURCE_PROOF_SCHEMA:
        fail(
            "unexpected resource proof schema: "
            f"{proof.get('schema')!r}; expected {RESOURCE_PROOF_SCHEMA!r}"
        )
    if proof.get("status") != "PASSED":
        fail("resource proof is not marked PASSED")
    proof_apps = proof.get("apps")
    proof_sources = proof.get("source_contracts")
    if not isinstance(proof_apps, dict) or set(proof_apps) != {"home", "root"}:
        fail("resource proof must contain exactly home and root app records")
    if not isinstance(proof_sources, dict) or set(proof_sources) != {"home", "root"}:
        fail("resource proof must contain exactly home and root source contracts")
    for key in ("home", "root"):
        proof_app = proof_apps.get(key)
        proof_source = proof_sources.get(key)
        expected_app = apps[key]
        expected_source = sources[key]
        if not isinstance(proof_app, dict) or not isinstance(proof_source, dict):
            fail(f"resource proof {key} app/source records must be objects")
        for field in ("package", "version_name", "version_code"):
            if proof_app.get(field) != expected_app.get(field):
                fail(f"resource proof {key} app {field} disagrees with runtime binding")
            if proof_source.get(field) != expected_source.get(field):
                fail(f"resource proof {key} source {field} disagrees with manifest")
        for field in ("apk_sha256", "signer_cert_sha256"):
            if not _is_sha256(proof_app.get(field)):
                fail(f"resource proof {key} {field} is not a 256-bit digest")
        if proof_app["apk_sha256"].lower() != expected_app["apk_sha256"].lower():
            fail(f"resource proof {key} apk_sha256 disagrees with runtime binding")
        if proof_app["signer_cert_sha256"].lower() != expected_app["signer_cert_sha256"].lower():
            fail(f"resource proof {key} signer_cert_sha256 disagrees with runtime binding")
        if not _is_sha256(proof_source.get("manifest_sha256")):
            fail(f"resource proof {key} manifest_sha256 is not a 256-bit digest")
        if proof_source["manifest_sha256"].lower() != expected_source["manifest_sha256"].lower():
            fail(f"resource proof {key} manifest_sha256 disagrees with canonical source")
    return {
        "schema": RESOURCE_PROOF_SCHEMA,
        "status": "PASSED",
        "sha256": observed_sha.lower(),
        "file": proof_file,
    }


def load_runtime_app_binding(path: Path, root: Path) -> dict[str, Any]:
    """Bind a matrix to one explicit, already-running app/session receipt.

    The receipt is intentionally a separate profile from the immutable b629
    image membership.  Its producer must record the canonical distribution
    inventory identity, canonical source manifest hashes, exact APK/resource-
    proof hashes, and the session ``deviceID``/``epoch``.  A raw system image
    file hash, when supplied, is retained as a separately typed artifact.  The
    audit worker re-checks these values before it mutates the first case.  This
    function does not infer that an installed APK belongs to a system image.
    """

    binding_path = path.expanduser().resolve(strict=True)
    binding = _read_json(binding_path)
    if binding.get("schema") != RUNTIME_BINDING_SCHEMA:
        fail(
            "unexpected runtime app binding schema: "
            f"{binding.get('schema')!r}; expected {RUNTIME_BINDING_SCHEMA!r}"
        )
    if binding.get("binding_kind") != RUNTIME_BINDING_KIND:
        fail("runtime app binding must declare binding_kind=runtime_app_binding")
    if binding.get("status") != "PASSED":
        fail("runtime app binding is not marked PASSED")
    release_id = binding.get("release_id")
    if not isinstance(release_id, str) or not release_id.strip():
        fail("runtime app binding has no release_id")
    ambiguous_top_level = {
        "system_image_sha256",
        "systemImageSHA256",
        "image_sha256",
        "imageSHA256",
        "distribution_inventory_sha256",
    }
    present_aliases = sorted(key for key in ambiguous_top_level if key in binding)
    if present_aliases:
        fail(
            "runtime app binding uses ambiguous top-level distribution aliases: "
            + ", ".join(present_aliases)
        )
    identity = binding.get("distribution_identity")
    if not isinstance(identity, dict):
        fail("runtime app binding has no distribution_identity object")
    if identity.get("kind") != "canonical_distribution_identity":
        fail("runtime app binding distribution_identity has an unexpected kind")
    required_identity = (
        "release_id",
        "manifest_sha256",
        "engine_sha256",
        "adb_sha256",
        "distribution_inventory_sha256",
        "package_root",
    )
    for field in required_identity:
        value = identity.get(field)
        if field == "package_root":
            if not isinstance(value, str) or not value.strip():
                fail("runtime app binding distribution_identity has no package_root")
        elif not _is_sha256(value) and field != "release_id":
            fail(f"runtime app binding distribution_identity {field} is not a 256-bit digest")
        elif field == "release_id" and (not isinstance(value, str) or not value.strip()):
            fail("runtime app binding distribution_identity has no release_id")
    if identity["release_id"] != release_id:
        fail("runtime app binding release_id disagrees with distribution_identity")
    ambiguous_identity = {
        "image_sha256",
        "imageSHA256",
        "system_image_sha256",
        "systemImageSHA256",
    }
    identity_aliases = sorted(key for key in ambiguous_identity if key in identity)
    if identity_aliases:
        fail(
            "runtime app binding distribution_identity contains ambiguous image aliases: "
            + ", ".join(identity_aliases)
        )
    normalized_distribution_manifest = _verify_distribution_manifest(
        binding.get("distribution_manifest"),
        identity,
        root=root,
    )
    session = binding.get("session_binding")
    if not isinstance(session, dict):
        fail("runtime app binding has no session_binding object")
    for field in ("deviceID", "epoch"):
        value = session.get(field)
        if not isinstance(value, str) or not value.strip():
            fail(f"runtime app binding session_binding has no {field}")
    session_aliases = sorted(
        key
        for key in (
            "system_image_sha256",
            "systemImageSHA256",
            "image_sha256",
            "imageSHA256",
        )
        if key in session
    )
    if session_aliases:
        fail(
            "runtime app binding session_binding contains ambiguous image aliases: "
            + ", ".join(session_aliases)
        )
    session_inventory_sha = session.get("distribution_inventory_sha256")
    if not _is_sha256(session_inventory_sha):
        fail("runtime app binding session_binding has no 256-bit distribution_inventory_sha256")
    if str(session_inventory_sha).lower() != str(identity["distribution_inventory_sha256"]).lower():
        fail("runtime app binding session/distribution inventory SHA-256 values differ")
    raw_system_image = binding.get("raw_system_image")
    normalized_raw_system_image: dict[str, Any] | None = None
    if raw_system_image is not None:
        if not isinstance(raw_system_image, dict) or raw_system_image.get("kind") != "raw_system_image_file":
            fail("runtime app binding raw_system_image must be a typed raw_system_image_file object")
        if not isinstance(raw_system_image.get("path"), str) or not raw_system_image["path"].strip():
            fail("runtime app binding raw_system_image has no path")
        if not _is_sha256(raw_system_image.get("sha256")):
            fail("runtime app binding raw_system_image has no 256-bit sha256")
        normalized_raw_system_image = {
            "kind": "raw_system_image_file",
            "path": _safe_artifact_label(raw_system_image["path"], fallback="system.img"),
            "sha256": str(raw_system_image["sha256"]).lower(),
        }

    raw_sources = binding.get("source_contracts")
    if not isinstance(raw_sources, dict):
        fail("runtime app binding has no source_contracts object")
    sources = {
        "home": _verify_manifest_source(root, raw_sources.get("home", {}), "home"),
        "root": _verify_manifest_source(root, raw_sources.get("root", {}), "root"),
    }
    apps = _runtime_apps_by_package(binding.get("apps"))
    normalized_apps: dict[str, dict[str, Any]] = {}
    proof_cache: dict[Path, dict[str, Any]] = {}
    for key, package in (("home", EXPECTED_HOME["package"]), ("root", EXPECTED_ROOT["package"])):
        item = apps[package]
        source = sources[key]
        if item.get("package") != source["package"]:
            fail(f"runtime binding {key} package disagrees with its source manifest")
        if item.get("version_name") != source["version_name"] or item.get("version_code") != source["version_code"]:
            fail(f"runtime binding {key} version disagrees with its source manifest")
        source_manifest_sha = item.get("source_manifest_sha256")
        if not isinstance(source_manifest_sha, str) or source_manifest_sha.lower() != source["manifest_sha256"]:
            fail(f"runtime binding {key} source_manifest_sha256 disagrees with its manifest")
        for field in ("apk_sha256", "resource_proof_sha256", "signer_cert_sha256"):
            if not _is_sha256(item.get(field)):
                fail(f"runtime binding {key} {field} is not a 256-bit digest")
        proof_path = item.get("resource_proof_path")
        if not isinstance(proof_path, str) or not proof_path.strip():
            fail(f"runtime binding {key} has no resource_proof_path")
        proof_file = Path(proof_path).expanduser()
        if not proof_file.is_absolute():
            proof_file = root / proof_file
        proof_file = proof_file.resolve()
        aapt = item.get("aapt_dump_badging")
        if aapt is not None:
            if not isinstance(aapt, dict):
                fail(f"runtime binding {key} aapt_dump_badging must be an object")
            for field in ("package", "version_name", "version_code"):
                if aapt.get(field) != item.get(field):
                    fail(f"runtime binding {key} aapt_dump_badging {field} disagrees")
        proof_label = _safe_artifact_label(
            item["resource_proof_path"], fallback=f"{key}-resource-proof.json"
        )
        normalized_apps[key] = {
            "package": item["package"],
            "version_name": item["version_name"],
            "version_code": item["version_code"],
            "apk_sha256": str(item["apk_sha256"]).lower(),
            "resource_proof_path": proof_label,
            "resource_proof_file": proof_label,
            "resource_proof_sha256": str(item["resource_proof_sha256"]).lower(),
            "signer_cert_sha256": str(item["signer_cert_sha256"]).lower(),
            "source_manifest_sha256": source["manifest_sha256"],
            "signer_source": "verified_resource_proof",
        }
        if aapt is not None:
            normalized_apps[key]["aapt_dump_badging"] = {
                "package": aapt["package"],
                "version_name": aapt["version_name"],
                "version_code": aapt["version_code"],
            }
    for key, package in (("home", EXPECTED_HOME["package"]), ("root", EXPECTED_ROOT["package"])):
        item = apps[package]
        proof_path = Path(item["resource_proof_path"]).expanduser()
        if not proof_path.is_absolute():
            proof_path = root / proof_path
        proof_path = proof_path.resolve()
        expected_sha = str(item["resource_proof_sha256"]).lower()
        if proof_path not in proof_cache:
            proof_cache[proof_path] = _load_resource_proof(
                proof_path,
                expected_sha,
                sources,
                normalized_apps,
            )
        elif proof_cache[proof_path]["sha256"] != expected_sha:
            fail(f"runtime binding {key} reuses a resource proof with a conflicting hash")
    try:
        relative_binding = binding_path.relative_to(root.expanduser().resolve())
    except ValueError:
        relative_binding = Path(binding_path.name)
    return {
        "binding_kind": RUNTIME_BINDING_KIND,
        "binding_schema": RUNTIME_BINDING_SCHEMA,
        "release_id": release_id,
        "release_label": (
            f"{release_id} / Home{sources['home']['version_name'].replace('.', '')} / "
            f"Root{sources['root']['version_name'].replace('.', '')}"
        ),
        "runtime_binding_file": relative_binding.as_posix(),
        "runtime_binding_sha256": hashlib.sha256(binding_path.read_bytes()).hexdigest(),
        "distribution_identity": {
            "kind": "canonical_distribution_identity",
            "release_id": identity["release_id"],
            "manifest_sha256": str(identity["manifest_sha256"]).lower(),
            "engine_sha256": str(identity["engine_sha256"]).lower(),
            "adb_sha256": str(identity["adb_sha256"]).lower(),
            "distribution_inventory_sha256": str(identity["distribution_inventory_sha256"]).lower(),
            "package_root": _safe_artifact_label(identity["package_root"], fallback="package-root"),
        },
        "distribution_manifest": normalized_distribution_manifest,
        "session_binding": {
            "deviceID": session["deviceID"],
            "epoch": session["epoch"],
            "distribution_inventory_sha256": str(session_inventory_sha).lower(),
        },
        "source_contracts": sources,
        "home": normalized_apps["home"],
        "root": normalized_apps["root"],
        "producer_contract": RUNTIME_BINDING_PRODUCER_CONTRACT,
        **({"raw_system_image": normalized_raw_system_image} if normalized_raw_system_image else {}),
    }


def _expected_app(
    membership: dict[str, Any],
    key: str,
    expected: dict[str, Any],
    legacy: dict[str, Any] | None = None,
) -> dict[str, Any]:
    apps = membership.get("apps")
    if not isinstance(apps, list):
        fail("image membership has no apps list")
    matches = [
        item
        for item in apps
        if isinstance(item, dict)
        and item.get("expected_package") == expected["package"]
    ]
    if len(matches) != 1:
        fail(f"image membership must contain one {key} app entry")
    item = matches[0]
    expected_candidates = [expected] + ([legacy] if legacy is not None else [])
    actual_candidate = next(
        (
            candidate
            for candidate in expected_candidates
            if all(
                item.get(field) == candidate[field.replace("expected_", "")]
                for field in ("expected_version_name", "expected_version_code")
            )
        ),
        None,
    )
    if actual_candidate is None:
        fail(
            f"{key} membership version is "
            f"{item.get('expected_version_name')!r}/"
            f"{item.get('expected_version_code')!r}; expected current "
            f"{expected['version_name']!r}/{expected['version_code']!r}"
        )
    expected = actual_candidate
    observed = item.get("aapt_dump_badging")
    if not isinstance(observed, dict):
        fail(f"{key} membership has no aapt_dump_badging result")
    for field in ("package", "version_name", "version_code"):
        if observed.get(field) != expected[field]:
            fail(
                f"{key} badging {field} is {observed.get(field)!r}; "
                f"expected {expected[field]!r}"
            )
    digest = item.get("sha256")
    if not isinstance(digest, str) or len(digest) != 64:
        fail(f"{key} membership does not contain a 256-bit APK digest")
    return {
        "package": expected["package"],
        "version_name": expected["version_name"],
        "version_code": expected["version_code"],
        "apk_sha256": digest,
        "path_in_image": item.get("path_in_image"),
    }


def load_membership(path: Path, root: Path) -> dict[str, Any]:
    """Bind the plan to the tracked, read-only b629 image membership receipt.

    Absolute source paths are intentionally omitted from the returned plan so
    a QA artifact cannot disclose a workstation path or a private build root.
    """

    membership_path = path.expanduser().resolve(strict=True)
    membership = _read_json(membership_path)
    if membership.get("schema") != EXPECTED_MEMBERSHIP_SCHEMA:
        fail(
            "unexpected image membership schema: "
            f"{membership.get('schema')!r}; expected {EXPECTED_MEMBERSHIP_SCHEMA!r}"
        )
    for flag in ("all_sha256_match", "all_zip_valid", "all_actual_identity_matches"):
        if membership.get(flag) is not True:
            fail(f"image membership is not proven for {flag}")
    image_sha = membership.get("source_image_sha256_from_receipt")
    if not isinstance(image_sha, str) or len(image_sha) != 64:
        fail("image membership has no source image SHA-256")

    home = _expected_app(membership, "home", EXPECTED_HOME, LEGACY_HOME)
    root_app = _expected_app(membership, "root", EXPECTED_ROOT)
    try:
        relative_membership = membership_path.relative_to(root.expanduser().resolve())
    except ValueError:
        relative_membership = Path(membership_path.name)
    return {
        "binding_kind": IMAGE_MEMBERSHIP_KIND,
        "binding_schema": EXPECTED_MEMBERSHIP_SCHEMA,
        "release_label": (
            f"b629 / Home{home['version_name'].replace('.', '')} / "
            f"Root{root_app['version_name'].replace('.', '')}"
        ),
        "source_image_sha256": image_sha,
        "membership_file": relative_membership.as_posix(),
        "home": home,
        "root": root_app,
    }


def _case(
    case_id: str,
    *,
    width: int,
    height: int,
    dpi: int,
    font_scale: float,
    theme: str,
    status: str = "required",
    rtl: bool = False,
    surfaces: tuple[str, ...] = REQUIRED_SURFACES,
    guest_only_surfaces: tuple[str, ...] = (),
    reason: str | None = None,
) -> dict[str, Any]:
    logical_width = width * 160 / dpi
    logical_height = height * 160 / dpi
    orientation = "portrait" if height > width else "landscape"
    value: dict[str, Any] = {
        "id": case_id,
        "status": status,
        "display": {
            "width_px": width,
            "height_px": height,
            "density_dpi": dpi,
            "logical_width_dp": logical_width,
            "logical_height_dp": logical_height,
            "orientation": orientation,
        },
        "font_scale": font_scale,
        "theme": theme,
        "dynamic_color": "preserve_guest_state",
        "rtl": rtl,
        "target_state": {
            "wm_size": f"{width}x{height}",
            "wm_density": dpi,
            "font_scale": str(font_scale),
            "ui_night_mode": "yes" if theme == "dark" else "no",
            "debug_force_rtl": 1 if rtl else 0,
            "system_locales": "preserve-captured-value",
            "dynamic_color": "preserve-captured-value",
        },
        "surfaces": list(surfaces),
        "guest_only_surfaces": list(guest_only_surfaces),
        "restore_after_case": True,
    }
    if reason is not None:
        value["reason"] = reason
    return value


def _commands() -> dict[str, Any]:
    """Return safe command templates for a later live worker.

    These strings are documentation in the offline plan.  The audit worker
    invokes an argument list and never passes them through a shell.
    """

    adb = '"${MEOMEOPLAYER_ADB}"'
    host = '"${MEOMEOPLAYER_ADB_HOST}"'
    port = '"${MEOMEOPLAYER_ADB_SERVER_PORT}"'
    serial = '"${MEOMEOPLAYER_SERIAL}"'
    base = f"{adb} -H {host} -P {port} -s {serial}"
    shell = f"{base} shell"
    return {
        "placeholders": {
            "MEOMEOPLAYER_ADB": "ADB executable resolved from the bound session",
            "MEOMEOPLAYER_ADB_HOST": "host recorded by the bound session",
            "MEOMEOPLAYER_ADB_SERVER_PORT": "private adbServerPort; never the default 5037",
            "MEOMEOPLAYER_SERIAL": "serial from the same bound session",
            "CASE_DIR": "per-case output directory created by the live worker",
        },
        "session_binding": {
            "required_record_fields": [
                "adb_path",
                "adbServerPort",
                "session.adbSerial",
                "session.deviceID",
                "session.epoch",
                "session.processID",
                "session.startedAt",
            ],
            "private_port_guard": (
                "Reject a missing, default (5037), non-integer, or session-mismatched "
                "adbServerPort before any command is built."
            ),
            "never_guess_serial": True,
        },
        "session_guards": [
            f"{shell} cat /proc/sys/kernel/random/boot_id",
            f"{shell} getprop ro.build.fingerprint",
            f"{shell} cmd package resolve-activity --brief dev.meomeoplayer.home",
            f"{shell} dumpsys activity services dev.meomeoplayer.root/.RootConsentService",
        ],
        "host_snapshot": [
            "read the bound session.json without changing it",
            "record host OS/architecture and session identity fields",
            "record the plan and selected release-binding hashes",
        ],
        "package_snapshot": [
            f"{shell} dumpsys package dev.meomeoplayer.home",
            f"{shell} dumpsys package dev.meomeoplayer.root",
            f"{shell} pm path dev.meomeoplayer.home",
            f"{shell} pm path dev.meomeoplayer.root",
            "hash APK bytes through exec-out cat; record version/package identity",
        ],
        "state_capture": [
            f"{shell} wm size",
            f"{shell} wm density",
            f"{shell} settings get system font_scale",
            f"{shell} settings get secure ui_night_mode",
            f"{shell} cmd uimode night",
            f"{shell} settings get global debug.force_rtl",
            f"{shell} getprop debug.force_rtl",
            f"{shell} settings get system system_locales",
            f"{shell} cmd locale get --user 0",
            f"{shell} settings get secure theme_customization_overlay_packages",
            f"{shell} settings get secure theme_customization_color_source",
        ],
        "state_mutation": [
            f"{shell} wm size <WIDTH>x<HEIGHT>",
            f"{shell} wm density <DPI>",
            f"{shell} settings put system font_scale <FONT_SCALE>",
            f"{shell} cmd uimode night <yes|no>",
            "do not mutate locale, RTL, dynamic-color overlays, wallpaper, or permissions",
            "do not force-stop dev.meomeoplayer.root or RootConsentService",
        ],
        "restore_command_templates": [
            f"{shell} wm size <CAPTURED_OVERRIDE_SIZE> OR {shell} wm size reset",
            f"{shell} wm density <CAPTURED_OVERRIDE_DENSITY> OR {shell} wm density reset",
            f"{shell} settings put system font_scale <CAPTURED_FONT_SCALE> OR {shell} settings delete system font_scale",
            f"{shell} cmd uimode night <CAPTURED_NIGHT_MODE>; wait for the effective mode to settle",
            f"{shell} settings delete secure ui_night_mode when the captured value is null OR {shell} settings put secure ui_night_mode <CAPTURED_BACKING_VALUE>",
            "re-read settings get secure ui_night_mode and cmd uimode night twice after settling; require stable exact backing and effective values",
            "never mutate system_locales, RTL properties, or dynamic-color values",
        ],
        "screenshot": (
            f"{base} exec-out screencap -p > \"${{CASE_DIR}}/<SURFACE>.png\""
        ),
        "hierarchy": (
            f"{shell} uiautomator dump /data/local/tmp/meomeo-visual-<CASE>.xml; "
            f"{base} exec-out cat /data/local/tmp/meomeo-visual-<CASE>.xml"
        ),
        "launch": {
            "home": f"{shell} am start -W -a android.intent.action.MAIN -c android.intent.category.HOME",
            "drawer_empty": (
                "launch Home, tap the visible 'Search apps' affordance, focus its EditText, "
                "enter a unique no-match query, then capture"
            ),
            "drawer_filled": (
                "launch Home, tap the visible 'Search apps' affordance, focus its EditText, "
                "enter 'Settings', then capture"
            ),
            "root": f"{shell} am start -W -n <RESOLVED_ROOT_ACTIVITY>",
            "quick_settings": f"{shell} cmd statusbar expand-settings",
            "home_key": f"{shell} input keyevent KEYCODE_HOME",
            "collapse_quick_settings": f"{shell} cmd statusbar collapse",
        },
        "restore_rules": {
            "wm_size": (
                "restore the captured Override size or run wm size reset, then compare "
                "the complete raw wm size output"
            ),
            "wm_density": (
                "restore the captured Override density or run wm density reset, then "
                "compare the complete raw wm density output"
            ),
            "font_scale": (
                "restore the literal captured value; delete only when the captured value "
                "was null"
            ),
            "ui_night_mode": (
                "restore the recognized effective mode first, wait for it to settle, then restore the "
                "literal captured secure backing value; delete the key when it was null, never guess 0/1, "
                "and require two identical post-restore reads"
            ),
            "system_locales": "never mutate this key; compare exact captured output",
            "rtl": "never mutate; compare both global setting and system property",
            "dynamic_color": "never mutate; compare every captured overlay/color-source value",
            "root_service": "must remain observable; never stop or restart it as cleanup",
        },
        "post_restore_guards": [
            "wm size, wm density, font_scale and night mode match captured values",
            "the secure night-mode backing value and effective cmd output are stable across two reads",
            "system_locales, RTL and dynamic-color values are byte-for-byte equal",
            "boot_id and ro.build.fingerprint still match the bound session",
            "session.json epoch/processID/deviceID/startedAt still match",
            "RootConsentService remains present when it was present before the matrix",
        ],
    }


def _surfaces() -> dict[str, Any]:
    return {
        "home": {
            "launch": "launch.home",
            "capture": "screenshot and uiautomator hierarchy after Home is visible",
            "analysis": (
                "bounds clipping, sibling interactive overlap, 48dp touch targets and measured labels; "
                "when an outer ScrollView exists, use a full hierarchy and an interior 80%-to-25% "
                "content swipe with a density-scaled 32dp edge guard, capture the bottom dock, "
                "require labeled dock children at least 48dp and fully contained, and restore to top; "
                "edge-clamped evidence remains incomplete for manual review"
            ),
        },
        "drawer_empty": {
            "launch": "launch.home then use the Home Search apps affordance with a unique no-match query",
            "capture": "screenshot and uiautomator hierarchy with the app drawer open and no matches",
            "analysis": "drawer empty-state bounds, 48dp touch targets, search/empty labels and clipping",
        },
        "drawer_filled": {
            "launch": "launch.home then use the Home Search apps affordance with the Settings query",
            "capture": "screenshot and uiautomator hierarchy with filtered app results visible",
            "analysis": "drawer result bounds, 48dp touch targets, result labels and clipping",
        },
        "root": {
            "launch": "resolve dev.meomeoplayer.root with cmd package, then launch it",
            "capture": "screenshot and uiautomator hierarchy after Root is visible",
            "analysis": "bounds clipping, sibling interactive overlap, 48dp touch targets, measured labels and search affordance",
        },
        "quick_settings": {
            "launch": "cmd statusbar expand-settings",
            "capture": "screenshot and uiautomator hierarchy while the shade is expanded",
            "analysis": (
                "bounds clipping, interactive tile/control overlap, 48dp touch targets and measured labels; "
                "optionally inspect overflow only when full SystemUI hierarchy exposes "
                "expanded_qs_scroll_view or NonInterceptingScrollView as a visible scrollable node, "
                "capture before/after PNG and XML, and use a bounded interior swipe with a density-scaled "
                "32dp guard that excludes shade header/footer and system edges; blocked when the target is "
                "not safely exposed, and never infer that all tiles are reachable"
            ),
        },
    }


def _orientation_contract() -> dict[str, Any]:
    return {
        "status": "blocked_host_presentation",
        "transport_field_missing": "mm_surface_metadata_t.orientation",
        "source_contract": "Documentation/Android16-Expressive.md and Documentation/WorkQueue.md",
        "guest_only_policy": (
            "A live worker may capture ADB Home/Drawer/Root/Quick Settings for portrait as guest-only evidence, "
            "but the case remains partial and cannot pass host presentation."
        ),
        "do_not_fake_pass": True,
        "required_before_host_acceptance": [
            "carry orientation through the native surface ABI",
            "rotate/compose the Metal presentation and input coordinates",
            "capture an actual portrait host window with matching dimensions",
        ],
    }


def _dynamic_color_contract() -> dict[str, Any]:
    return {
        "mode": "preserve_guest_state",
        "no_gimmicks": True,
        "mutates_wallpaper": False,
        "mutates_overlay": False,
        "mutates_theme_source": False,
        "capture_keys": [
            "secure.theme_customization_overlay_packages",
            "secure.theme_customization_color_source",
            "secure.theme_customization_color_source_previous",
            "secure.theme_customization_color_source_preview",
        ],
        "acceptance": (
            "Light and dark surfaces must consume the guest's existing Monet roles; "
            "the matrix does not install a test palette or alter the supplied wallpaper."
        ),
    }


def build_plan(
    root: Path,
    membership_path: Path | None = None,
    runtime_binding_path: Path | None = None,
) -> dict[str, Any]:
    """Build a deterministic matrix for the selected offline binding profile.

    With no explicit runtime binding this preserves the immutable b629 image
    membership behavior.  ``runtime_binding_path`` selects the separate
    ``runtime_app_binding`` profile and requires the producer receipt to prove
    the exact session/app identities before a live audit can mutate anything.
    """

    root = root.expanduser().resolve(strict=True)
    if membership_path is not None and runtime_binding_path is not None:
        fail("choose either --membership or --runtime-binding, not both")
    release = (
        load_runtime_app_binding(runtime_binding_path, root)
        if runtime_binding_path is not None
        else load_membership(membership_path or (root / DEFAULT_MEMBERSHIP), root)
    )
    portrait_reason = (
        "The guest can expose portrait dimensions to ADB, but the current native "
        "surface/input ABI has no orientation field and the host presentation remains "
        "landscape. Capture this case only as guest-only evidence."
    )
    minimum_reason = (
        "640x360 at 320 DPI derives a 320x180dp workspace. The host's documented "
        f"{MIN_LOGICAL_EDGE_DP}dp logical-edge policy rejects it before launch; do not "
        "clamp it or count a screenshot as acceptance."
    )
    rtl_reason = (
        "AOSP Force RTL requires the global debug.force_rtl setting, the "
        "debug.force_rtl system property, and LocalePicker.updateLocales. The current "
        "checkout has no privileged matrix helper for the complete sequence, so RTL is "
        "snapshotted and kept blocked."
    )
    cases = [
        _case(
            "baseline-restored",
            width=1600,
            height=900,
            dpi=240,
            font_scale=1.0,
            theme="light",
        ),
        _case(
            "baseline-dark",
            width=1600,
            height=900,
            dpi=240,
            font_scale=1.0,
            theme="dark",
        ),
        _case(
            "low-density-120",
            width=1600,
            height=900,
            dpi=120,
            font_scale=1.0,
            theme="light",
        ),
        _case(
            "landscape-low-density-120-font2-light",
            width=1600,
            height=900,
            dpi=120,
            font_scale=2.0,
            theme="light",
        ),
        _case(
            "landscape-mid-480-font13-dark",
            width=1600,
            height=900,
            dpi=480,
            font_scale=1.3,
            theme="dark",
        ),
        _case(
            "high-density",
            width=1600,
            height=900,
            dpi=640,
            font_scale=1.0,
            theme="light",
        ),
        _case(
            "high-density-font2",
            width=1600,
            height=900,
            dpi=640,
            font_scale=2.0,
            theme="light",
        ),
        _case(
            "compact-dark-640-font2",
            width=1600,
            height=900,
            dpi=640,
            font_scale=2.0,
            theme="dark",
        ),
        _case(
            "high-density-paired-2560x1440",
            width=2560,
            height=1440,
            dpi=640,
            font_scale=1.0,
            theme="light",
        ),
        _case(
            "portrait-900x1600-320",
            width=900,
            height=1600,
            dpi=320,
            font_scale=1.0,
            theme="light",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "portrait-paired-1440x2560-640",
            width=1440,
            height=2560,
            dpi=640,
            font_scale=1.0,
            theme="light",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "portrait-900x1600-640-font1-light",
            width=900,
            height=1600,
            dpi=640,
            font_scale=1.0,
            theme="light",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "portrait-900x1600-640-font1-dark",
            width=900,
            height=1600,
            dpi=640,
            font_scale=1.0,
            theme="dark",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "portrait-900x1600-640-font2-light",
            width=900,
            height=1600,
            dpi=640,
            font_scale=2.0,
            theme="light",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "portrait-900x1600-640-font2-dark",
            width=900,
            height=1600,
            dpi=640,
            font_scale=2.0,
            theme="dark",
            status="blocked_orientation_transport",
            surfaces=(),
            guest_only_surfaces=BLOCKED_ORIENTATION_SURFACES,
            reason=portrait_reason,
        ),
        _case(
            "physical-min-logical-320x180-font2",
            width=640,
            height=360,
            dpi=320,
            font_scale=2.0,
            theme="light",
            status="blocked_host_layout_policy",
            surfaces=(),
            reason=minimum_reason,
        ),
        _case(
            "rtl-activation-blocked",
            width=1600,
            height=900,
            dpi=240,
            font_scale=1.0,
            theme="light",
            status="blocked_activation_contract",
            rtl=True,
            surfaces=(),
            reason=rtl_reason,
        ),
    ]
    host_binding_evidence = (
        [
            "host_config",
            "session.json identity and private endpoint",
            "plan and runtime app binding SHA-256",
            "canonical Home/Root manifest hashes, APK hashes, and resource-proof hashes",
            "runtime session deviceID, epoch, and distribution inventory SHA-256",
        ]
        if release.get("binding_kind") == RUNTIME_BINDING_KIND
        else [
            "host_config",
            "session.json identity and private endpoint",
            "plan and image membership SHA-256",
        ]
    )
    plan: dict[str, Any] = {
        "schema": PLAN_SCHEMA,
        "offline_only": True,
        "release": release,
        "matrix": {
            "purpose": "bounded visual accessibility and modern-surface QA",
            "coverage_boundary": (
                "This is an executable bounded matrix for the listed surfaces, not an "
                "exhaustive hardware, locale, app, or accessibility certification."
            ),
            "required_cases": [
                "baseline-restored",
                "baseline-dark",
                "low-density-120",
                "landscape-low-density-120-font2-light",
                "landscape-mid-480-font13-dark",
                "high-density",
                "high-density-font2",
                "compact-dark-640-font2",
                "high-density-paired-2560x1440",
            ],
            "blocked_cases_are_never_pass": True,
        },
        "support_policy": {
            "minimum_logical_edge_dp": MIN_LOGICAL_EDGE_DP,
            "minimum_interactive_target_dp": 48,
            "automatic_visual_pass": False,
            "manual_visual_review_required": True,
            "label_metrics": (
                "Record UIAutomator text/content-desc bounds and line counts; "
                "font ascent/descent and glyph clipping remain a manual review item."
            ),
            "physical_bounds_px": {
                "min_width": MIN_PHYSICAL_WIDTH_PX,
                "min_height": MIN_PHYSICAL_HEIGHT_PX,
                "max_width": MAX_PHYSICAL_WIDTH_PX,
                "max_height": MAX_PHYSICAL_HEIGHT_PX,
            },
            "allowed_density_endpoints": sorted(ALLOWED_DENSITIES),
            "allowed_font_scales": sorted(ALLOWED_FONT_SCALES),
            "physical_min_stress_case": "640x360@320 => 320x180dp; blocked by logical edge policy",
            "note": "The host reports unsupported logical workspace instead of silently clamping it.",
        },
        "state_contract": {
            "capture_host_config_before_first_case": True,
            "capture_guest_identity_before_first_case": True,
            "capture_package_and_apk_identity_before_first_case": True,
            "capture_before_first_case": True,
            "restore_after_every_case": True,
            "restore_in_finally": True,
            "abort_on_restore_guard_failure": True,
            "locale_policy": "capture and compare system_locales and cmd locale output; no case mutates locale",
            "rtl_policy": "capture setting and property; no case mutates RTL",
            "dynamic_color_policy": "capture Monet overlay/color-source values; no case mutates them",
            "root_service_policy": "capture service state; never force-stop or restart RootConsentService",
            "data_policy": "no data wipe, package uninstall, broad permission grant, or VM reconfiguration",
            "binding_preflight": {
                "required_before_case_1": True,
                "checks": [
                    "Home and Root package/version identity",
                    "Home and Root APK SHA-256",
                ]
                + (
                    [
                        "runtime session deviceID and epoch",
                        "runtime session distribution inventory SHA-256",
                        "distribution manifest inventory digest recomputed with the native binding algorithm",
                        "canonical manifest/APK/resource-proof hashes are pinned by the plan",
                    ]
                    if release.get("binding_kind") == RUNTIME_BINDING_KIND
                    else []
                ),
                "mismatch_action": "abort before any wm/settings case mutation and do not restore by writing state",
            },
            "commands": _commands(),
        },
        "orientation_contract": _orientation_contract(),
        "dynamic_color": _dynamic_color_contract(),
        "surfaces": _surfaces(),
        "evidence_contract": {
            "host": host_binding_evidence,
            "guest": [
                "boot_id",
                "ro.build.fingerprint",
                "Home and Root package version/name/code and APK SHA-256",
                "single base APK pm path and dumpsys package identity with successful exit codes",
                "wm size",
                "wm density",
                "font_scale",
                "system_locales",
                "RTL setting and property",
                "dynamic-color overlay/source values",
                "RootConsentService state",
            ],
            "surface": [
                "Home screenshot plus uiautomator hierarchy",
                "Home scroll reachability evidence when a compact outer ScrollView exists",
                "Home app drawer empty-state screenshot plus uiautomator hierarchy",
                "Home app drawer filtered-result screenshot plus uiautomator hierarchy",
                "Root screenshot plus uiautomator hierarchy",
                "Quick Settings screenshot plus uiautomator hierarchy",
                "Optional Quick Settings overflow before/after PNG and XML plus scoped content-change and scrollable-node evidence; blocked target is recorded without a guessed swipe",
                "PNG dimensions and SHA-256",
                "bounds clipping, sibling interactive-overlap and 48dp touch-target analysis",
                "measured text/content-desc bounds with a manual font-metrics review note",
            ],
        },
        "cases": cases,
        "acceptance_gates": [
            "Every required case captures Home, an empty app drawer, a filtered app drawer, Root and Quick Settings.",
            "Every required case has a parsed hierarchy with clipping/overlap analysis.",
            "Compact Home captures the bottom dock and returns to the top after a bounded interior "
            "scroll; dock children must meet the 48dp/full-containment gate and edge-clamped nodes "
            "remain incomplete; non-scrollable Home geometry is recorded as not applicable.",
            "Quick Settings overflow evidence is bounded to an exposed SystemUI scroll container and remains pending manual visual review; it never claims all-tile reachability.",
            "Every hierarchy records 48dp target checks and measured label bounds; visual acceptance remains a manual review gate.",
            "Every case has pre/post state JSON and restore guards pass exactly.",
            (
                "Every output records host config, runtime binding identity, package/APK/resource-proof "
                "hashes, boot_id and session epoch."
                if release.get("binding_kind") == RUNTIME_BINDING_KIND
                else "Every output records host config, image identity, package/APK versions, boot_id and session epoch."
            ),
            "Portrait cases remain partial guest-only evidence until orientation transport is repaired.",
            "The logical 320x180 stress case remains blocked by host policy and cannot be counted as a pass.",
            "Do not treat this matrix as GPU stability, physical 240 FPS, Play Integrity, or third-party app acceptance.",
        ],
    }
    validate_plan(plan)
    return plan


def _is_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def _equal_float(actual: Any, expected: float) -> bool:
    return _is_number(actual) and math.isclose(float(actual), expected, rel_tol=0, abs_tol=1e-6)


def _validate_runtime_release(release: dict[str, Any]) -> None:
    if release.get("binding_kind") != RUNTIME_BINDING_KIND:
        fail("runtime release does not declare runtime_app_binding")
    if release.get("binding_schema") != RUNTIME_BINDING_SCHEMA:
        fail("runtime release has an unexpected binding schema")
    if release.get("source_image_sha256") is not None or release.get("membership_file") is not None:
        fail("runtime_app_binding must not claim image membership")
    for ambiguous in ("system_image_sha256", "image_sha256"):
        if ambiguous in release:
            fail(f"runtime release contains ambiguous {ambiguous}; use distribution_identity")
    if not isinstance(release.get("release_id"), str) or not release["release_id"].strip():
        fail("runtime release has no release_id")
    if not _is_sha256(release.get("runtime_binding_sha256")):
        fail("runtime release has no runtime_binding_sha256")
    identity = release.get("distribution_identity")
    if not isinstance(identity, dict) or identity.get("kind") != "canonical_distribution_identity":
        fail("runtime release has no canonical distribution_identity")
    for field in (
        "manifest_sha256",
        "engine_sha256",
        "adb_sha256",
        "distribution_inventory_sha256",
    ):
        if not _is_sha256(identity.get(field)):
            fail(f"runtime release distribution_identity {field} is invalid")
    if identity.get("release_id") != release.get("release_id"):
        fail("runtime release distribution_identity release_id disagrees")
    if not isinstance(identity.get("package_root"), str) or not identity["package_root"].strip():
        fail("runtime release distribution_identity has no package_root")
    distribution_manifest = release.get("distribution_manifest")
    if not isinstance(distribution_manifest, dict) or distribution_manifest.get("kind") != "managed_distribution_manifest":
        fail("runtime release has no managed distribution_manifest")
    if not _is_sha256(distribution_manifest.get("sha256")) or not _is_sha256(distribution_manifest.get("distribution_inventory_sha256")):
        fail("runtime release distribution_manifest hashes are invalid")
    if distribution_manifest.get("distribution_inventory_sha256") != identity.get("distribution_inventory_sha256"):
        fail("runtime release distribution_manifest inventory hash disagrees")
    raw_system_image = release.get("raw_system_image")
    if raw_system_image is not None:
        if not isinstance(raw_system_image, dict) or raw_system_image.get("kind") != "raw_system_image_file":
            fail("runtime release raw_system_image has an invalid type")
        if not isinstance(raw_system_image.get("path"), str) or not raw_system_image["path"].strip() or not _is_sha256(raw_system_image.get("sha256")):
            fail("runtime release raw_system_image is incomplete")
    session = release.get("session_binding")
    if not isinstance(session, dict):
        fail("runtime release has no session_binding")
    for field in ("deviceID", "epoch"):
        if not isinstance(session.get(field), str) or not session[field].strip():
            fail(f"runtime release session_binding has no {field}")
    if session.get("distribution_inventory_sha256") != identity.get("distribution_inventory_sha256"):
        fail("runtime release session/distribution inventory SHA-256 values differ")
    source_contracts = release.get("source_contracts")
    if not isinstance(source_contracts, dict):
        fail("runtime release has no source_contracts")
    for key, expected_package in (("home", EXPECTED_HOME["package"]), ("root", EXPECTED_ROOT["package"])):
        source = source_contracts.get(key)
        app = release.get(key)
        if not isinstance(source, dict) or not isinstance(app, dict):
            fail(f"runtime release has no {key} source/app record")
        if source.get("package") != expected_package or app.get("package") != expected_package:
            fail(f"runtime release {key} package identity is invalid")
        if source.get("version_name") != app.get("version_name") or source.get("version_code") != app.get("version_code"):
            fail(f"runtime release {key} version disagrees with its source contract")
        if not _is_sha256(source.get("manifest_sha256")):
            fail(f"runtime release {key} manifest hash is invalid")
        if app.get("source_manifest_sha256") != source.get("manifest_sha256"):
            fail(f"runtime release {key} source manifest hash disagrees")
        for field in ("apk_sha256", "resource_proof_sha256", "signer_cert_sha256"):
            if not _is_sha256(app.get(field)):
                fail(f"runtime release {key} {field} is invalid")
        proof_label = app.get("resource_proof_path") or app.get("resource_proof_file")
        if not isinstance(proof_label, str) or not proof_label.strip():
            fail(f"runtime release {key} has no resource proof file label")
        if app.get("signer_source") != "verified_resource_proof":
            fail(f"runtime release {key} signer source is not resource-proof scoped")
    expected_label = (
        f"{release['release_id']} / Home{str(release['home']['version_name']).replace('.', '')} / "
        f"Root{str(release['root']['version_name']).replace('.', '')}"
    )
    if release.get("release_label") != expected_label:
        fail("runtime release label does not match its release/app identities")


def validate_plan(plan: dict[str, Any]) -> None:
    """Validate matrix completeness without touching a runtime."""

    if plan.get("schema") != PLAN_SCHEMA:
        fail("wrong visual matrix plan schema")
    if plan.get("offline_only") is not True:
        fail("planner output must be explicitly offline_only")
    release = plan.get("release")
    if not isinstance(release, dict):
        fail("plan has no release binding")
    home = release.get("home")
    root_app = release.get("root")
    if not isinstance(home, dict) or not isinstance(root_app, dict):
        fail("plan release binding has no Home and Root identities")
    binding_kind = release.get("binding_kind", IMAGE_MEMBERSHIP_KIND)
    if binding_kind == RUNTIME_BINDING_KIND:
        _validate_runtime_release(release)
    elif binding_kind != IMAGE_MEMBERSHIP_KIND:
        fail(f"unsupported release binding kind: {binding_kind!r}")
    else:
        accepted_home = {
            (LEGACY_HOME["package"], LEGACY_HOME["version_name"], LEGACY_HOME["version_code"]),
            (EXPECTED_HOME["package"], EXPECTED_HOME["version_name"], EXPECTED_HOME["version_code"]),
        }
        observed_home = (
            home.get("package"),
            home.get("version_name"),
            home.get("version_code"),
        )
        if observed_home not in accepted_home:
            fail(f"plan Home identity is not a tracked release: {observed_home!r}")
        observed_root = (
            root_app.get("package"),
            root_app.get("version_name"),
            root_app.get("version_code"),
        )
        expected_root_identity = (
            EXPECTED_ROOT["package"],
            EXPECTED_ROOT["version_name"],
            EXPECTED_ROOT["version_code"],
        )
        if observed_root != expected_root_identity:
            fail(f"plan Root identity is not the tracked release: {observed_root!r}")
        expected_label = (
            f"b629 / Home{str(home['version_name']).replace('.', '')} / "
            f"Root{str(root_app['version_name']).replace('.', '')}"
        )
        if release.get("release_label") != expected_label:
            fail(f"release label does not match its app identities: {release.get('release_label')!r}")
    cases = plan.get("cases")
    if not isinstance(cases, list) or not cases:
        fail("visual matrix has no cases")
    ids: set[str] = set()
    allowed_statuses = {
        "required",
        "blocked_orientation_transport",
        "blocked_host_layout_policy",
        "blocked_activation_contract",
    }
    for case in cases:
        if not isinstance(case, dict):
            fail("visual matrix case must be an object")
        case_id = case.get("id")
        if not isinstance(case_id, str) or not case_id or case_id in ids:
            fail(f"invalid or duplicate visual matrix case id: {case_id!r}")
        ids.add(case_id)
        display = case.get("display")
        if not isinstance(display, dict):
            fail(f"case {case_id} has no display")
        width = display.get("width_px")
        height = display.get("height_px")
        dpi = display.get("density_dpi")
        if not all(isinstance(value, int) and value > 0 for value in (width, height, dpi)):
            fail(f"case {case_id} has invalid display dimensions")
        logical_width = width * 160 / dpi
        logical_height = height * 160 / dpi
        if not _equal_float(display.get("logical_width_dp"), logical_width):
            fail(f"case {case_id} has stale logical width")
        if not _equal_float(display.get("logical_height_dp"), logical_height):
            fail(f"case {case_id} has stale logical height")
        expected_orientation = "portrait" if height > width else "landscape"
        if display.get("orientation") != expected_orientation:
            fail(f"case {case_id} has stale orientation")
        if dpi not in ALLOWED_DENSITIES:
            fail(f"case {case_id} uses an undocumented density endpoint: {dpi}")
        if case.get("font_scale") not in ALLOWED_FONT_SCALES:
            fail(f"case {case_id} uses an undocumented font scale")
        if case.get("theme") not in {"light", "dark"}:
            fail(f"case {case_id} has no light/dark theme")
        if case.get("dynamic_color") != "preserve_guest_state":
            fail(f"case {case_id} must preserve dynamic color")
        if not isinstance(case.get("rtl"), bool):
            fail(f"case {case_id} has no boolean RTL state")
        target_state = case.get("target_state")
        if not isinstance(target_state, dict):
            fail(f"case {case_id} has no explicit target state")
        expected_target = {
            "wm_size": f"{width}x{height}",
            "wm_density": dpi,
            "font_scale": str(case["font_scale"]),
            "ui_night_mode": "yes" if case["theme"] == "dark" else "no",
            "debug_force_rtl": 1 if case["rtl"] else 0,
            "system_locales": "preserve-captured-value",
            "dynamic_color": "preserve-captured-value",
        }
        if target_state != expected_target:
            fail(f"case {case_id} target state does not match its flags")
        if case.get("status") not in allowed_statuses:
            fail(f"case {case_id} has an unknown status")
        if not isinstance(case.get("surfaces"), list) or not isinstance(case.get("guest_only_surfaces"), list):
            fail(f"case {case_id} has invalid surface lists")
        for surface in (*case["surfaces"], *case["guest_only_surfaces"]):
            if surface not in REQUIRED_SURFACES:
                fail(f"case {case_id} has unsupported surface {surface!r}")
        if case.get("restore_after_case") is not True:
            fail(f"case {case_id} must restore state before the next case")
        status = case["status"]
        if status == "required":
            if case["display"]["orientation"] != "landscape":
                fail(f"required case {case_id} must be landscape until orientation is repaired")
            if width < MIN_PHYSICAL_WIDTH_PX or height < MIN_PHYSICAL_HEIGHT_PX:
                fail(f"required case {case_id} is below the host physical envelope")
            if logical_width < MIN_LOGICAL_EDGE_DP or logical_height < MIN_LOGICAL_EDGE_DP:
                fail(f"required case {case_id} violates the logical edge floor")
            if case["surfaces"] != list(REQUIRED_SURFACES):
                fail(
                    f"required case {case_id} must capture Home, both drawer states, "
                    "Root and Quick Settings"
                )
            if case["guest_only_surfaces"]:
                fail(f"required case {case_id} cannot have guest-only surfaces")
        elif status == "blocked_orientation_transport":
            if case["display"]["orientation"] != "portrait":
                fail(f"orientation-blocked case {case_id} is not portrait")
            if case["surfaces"]:
                fail(f"orientation-blocked case {case_id} cannot claim host surfaces")
            if case["guest_only_surfaces"] != list(BLOCKED_ORIENTATION_SURFACES):
                fail(f"orientation-blocked case {case_id} must declare guest-only surfaces")
            if not case.get("reason"):
                fail(f"orientation-blocked case {case_id} needs a reason")
        elif status == "blocked_host_layout_policy":
            if case["surfaces"] or case["guest_only_surfaces"]:
                fail(f"host-policy case {case_id} cannot claim rendered surfaces")
            if logical_width >= MIN_LOGICAL_EDGE_DP and logical_height >= MIN_LOGICAL_EDGE_DP:
                fail(f"host-policy case {case_id} does not violate the logical edge floor")
            if not case.get("reason"):
                fail(f"host-policy case {case_id} needs a reason")
        elif status == "blocked_activation_contract":
            if not case["rtl"] or case["surfaces"] or case["guest_only_surfaces"]:
                fail(f"RTL activation case {case_id} must be blocked without surfaces")
            if not case.get("reason"):
                fail(f"RTL activation case {case_id} needs a reason")

    required_ids = {
        "baseline-restored",
        "baseline-dark",
        "low-density-120",
        "landscape-low-density-120-font2-light",
        "landscape-mid-480-font13-dark",
        "high-density",
        "high-density-font2",
        "compact-dark-640-font2",
        "high-density-paired-2560x1440",
    }
    required = {case["id"] for case in cases if case.get("status") == "required"}
    if required != required_ids:
        fail(f"required matrix cases differ: expected {sorted(required_ids)}, got {sorted(required)}")
    if not any(
        case.get("status") == "blocked_orientation_transport"
        and case["display"]["width_px"] == 900
        and case["display"]["height_px"] == 1600
        and case["display"]["density_dpi"] == 320
        for case in cases
    ):
        fail("matrix must include the requested 900x1600@320 portrait case")
    portrait_640_cases = {
        case.get("id"): case
        for case in cases
        if isinstance(case, dict)
        and case.get("display", {}).get("width_px") == 900
        and case.get("display", {}).get("height_px") == 1600
        and case.get("display", {}).get("density_dpi") == 640
    }
    if set(portrait_640_cases) != set(PORTRAIT_900X1600_640_CASES):
        fail(
            "matrix must include exactly the four 900x1600@640 portrait font/theme cases: "
            + ", ".join(sorted(PORTRAIT_900X1600_640_CASES))
        )
    for case_id, (font_scale, theme) in PORTRAIT_900X1600_640_CASES.items():
        case = portrait_640_cases[case_id]
        if not _equal_float(case["display"].get("logical_width_dp"), 225.0):
            fail(f"portrait case {case_id} must derive 225dp logical width")
        if not _equal_float(case["display"].get("logical_height_dp"), 400.0):
            fail(f"portrait case {case_id} must derive 400dp logical height")
        if case.get("status") != "blocked_orientation_transport":
            fail(f"portrait case {case_id} cannot claim host presentation")
        if case.get("font_scale") != font_scale or case.get("theme") != theme:
            fail(f"portrait case {case_id} has stale font/theme coverage")
        if case.get("surfaces") or case.get("guest_only_surfaces") != list(BLOCKED_ORIENTATION_SURFACES):
            fail(f"portrait case {case_id} must remain guest-only")
        if case.get("restore_after_case") is not True:
            fail(f"portrait case {case_id} must restore state after capture")
    if not any(
        case.get("status") == "blocked_host_layout_policy"
        and _equal_float(case["display"]["logical_width_dp"], 320)
        and _equal_float(case["display"]["logical_height_dp"], 180)
        and case["font_scale"] == 2.0
        for case in cases
    ):
        fail("matrix must include the requested 320x180dp/font2 stress case")
    if not any(case["theme"] == "dark" for case in cases):
        fail("matrix has no dark-theme case")
    if not any(case["theme"] == "light" for case in cases):
        fail("matrix has no light-theme case")
    if not any(case["display"]["density_dpi"] == 120 for case in cases):
        fail("matrix has no 120 DPI low-density case")
    if not any(case["display"]["density_dpi"] == 640 for case in cases):
        fail("matrix has no 640 DPI high-density case")
    if not any(case["font_scale"] == 2.0 for case in cases):
        fail("matrix has no font-scale-2 stress case")
    if not isinstance(plan.get("state_contract"), dict):
        fail("matrix has no state contract")
    contract = plan["state_contract"]
    for required_flag in (
        "capture_host_config_before_first_case",
        "capture_guest_identity_before_first_case",
        "capture_package_and_apk_identity_before_first_case",
        "capture_before_first_case",
        "restore_after_every_case",
        "restore_in_finally",
        "abort_on_restore_guard_failure",
    ):
        if contract.get(required_flag) is not True:
            fail(f"matrix state contract lacks {required_flag}")
    commands = contract.get("commands")
    if not isinstance(commands, dict):
        fail("matrix state contract has no commands")
    for key in (
        "session_guards",
        "host_snapshot",
        "package_snapshot",
        "state_capture",
        "state_mutation",
        "restore_command_templates",
        "post_restore_guards",
    ):
        if not commands.get(key):
            fail(f"matrix state contract has no {key}")
    command_strings: list[str] = []
    for key in (
        "session_guards",
        "package_snapshot",
        "state_capture",
        "state_mutation",
        "restore_command_templates",
        "post_restore_guards",
    ):
        command_strings.extend(str(item) for item in commands[key])
    command_strings.append(commands["screenshot"])
    command_strings.append(commands["hierarchy"])
    command_strings.extend(str(item) for item in commands["launch"].values())
    for command in command_strings:
        if "${MEOMEOPLAYER_ADB}" not in command:
            continue
        if ' -P "${MEOMEOPLAYER_ADB_SERVER_PORT}" ' not in command:
            fail(f"command is not bound to the private ADB endpoint: {command}")
    command_text = " ".join(command_strings)
    if "adb connect" in command_text:
        fail("matrix must not use adb connect")
    if "am force-stop dev.meomeoplayer.root" in command_text:
        fail("matrix must not force-stop the Root package")
    if "pm grant" in command_text or "pm clear" in command_text or "wipe-data" in command_text:
        fail("matrix must not grant broad permissions or wipe guest data")
    if contract.get("locale_policy") != "capture and compare system_locales and cmd locale output; no case mutates locale":
        fail("matrix must preserve locale rather than silently changing it")
    if contract.get("dynamic_color_policy") != "capture Monet overlay/color-source values; no case mutates them":
        fail("matrix must preserve dynamic-color state")
    orientation = plan.get("orientation_contract")
    if not isinstance(orientation, dict) or orientation.get("status") != "blocked_host_presentation":
        fail("matrix must keep portrait host presentation blocked")
    if orientation.get("do_not_fake_pass") is not True:
        fail("orientation contract must forbid a fake pass")
    dynamic_color = plan.get("dynamic_color")
    if not isinstance(dynamic_color, dict) or dynamic_color.get("no_gimmicks") is not True:
        fail("matrix must declare the no-gimmicks dynamic-color policy")
    matrix = plan.get("matrix")
    if not isinstance(matrix, dict) or matrix.get("blocked_cases_are_never_pass") is not True:
        fail("matrix must mark blocked cases as non-passing")
    support = plan.get("support_policy")
    if not isinstance(support, dict):
        fail("matrix has no support policy")
    if support.get("minimum_interactive_target_dp") != 48:
        fail("matrix must measure 48dp interactive targets")
    if support.get("automatic_visual_pass") is not False:
        fail("matrix must not treat screenshots as an automatic visual pass")
    if support.get("manual_visual_review_required") is not True:
        fail("matrix must require manual visual review")
    surfaces = plan.get("surfaces")
    if not isinstance(surfaces, dict) or set(surfaces) != set(REQUIRED_SURFACES):
        fail("matrix surface catalog is incomplete")


def _default_root() -> Path:
    return Path(__file__).resolve().parents[1]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=_default_root(),
        help="recovery checkout containing Documentation/PrivateRecovery (offline only)",
    )
    binding_group = parser.add_mutually_exclusive_group()
    binding_group.add_argument("--membership", type=Path, help="tracked image membership JSON")
    binding_group.add_argument(
        "--runtime-binding",
        type=Path,
        help=(
            "verified runtime_app_binding receipt containing canonical manifest, "
            "APK/resource-proof, distribution-identity, and session hashes"
        ),
    )
    parser.add_argument("--output", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args(argv)
    try:
        plan = build_plan(args.root, args.membership, args.runtime_binding)
        encoded = json.dumps(plan, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        if args.output:
            destination = args.output.expanduser()
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_text(encoded, encoding="utf-8")
        else:
            sys.stdout.write(encoded)
    except MatrixPlanError as exc:
        print(f"plan-guest-visual-matrix: error: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
