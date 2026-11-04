#!/usr/bin/env python3
"""Prepare a matched Google package input for the MeoMeoPlayer AOSP guest.

This is an offline preparation tool.  It reads the locally installed Google
Play ARM64 SDK image, extracts the Store, GMS Core and GSF APKs from that same
image, copies selected permission/sysconfig XML files, and writes a bundle
contract understood by ``validate-meomeo-gms-bundle.py``.

The output is operator-local input.  It is deliberately not copied into the
repository, macOS app, or a running guest.  This script does not start an
emulator, invoke adb, install a package, alter an APK, or make a certification
or Play Integrity claim.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, BinaryIO


ROOT = Path(__file__).resolve().parents[1]
SDK_ROOT = Path.home() / "Library/Android/sdk"
DEFAULT_SOURCE = SDK_ROOT / "system-images/android-36.1/google_apis_playstore/arm64-v8a/system.img"
BRINGUP_ROOT = Path.home() / "Library/Developer/MeoMeoPlayer/GoogleServicesBringup"
DEFAULT_INPUT = BRINGUP_ROOT / "playstore-extraction"
DEFAULT_BUNDLE = BRINGUP_ROOT / "google-services-bundle-api36.1-arm64"
DEFAULT_REPORT = ROOT / "output/native/google-services-bundle.json"
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
PERMISSION_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+$")


def bounded_output(value: str | bytes | None, limit: int = 16_000) -> str:
    """Keep both command headers and trailers while bounding the report size."""
    if value is None:
        return ""
    if isinstance(value, bytes):
        value = value.decode(errors="replace")
    if len(value) <= limit:
        return value
    half = limit // 2
    return value[:half] + "\n...<output truncated>...\n" + value[-half:]

ROLES: dict[str, dict[str, str]] = {
    "play_store": {
        "package": "com.android.vending",
        "apk_name": "Phonesky.apk",
        "cached_name": "Phonesky.full.apk",
        "partition": "product",
        "image_path": "/priv-app/Phonesky/Phonesky.apk",
    },
    "gms_core": {
        "package": "com.google.android.gms",
        "apk_name": "GmsCore.apk",
        "cached_name": "GmsCore.apk",
        "partition": "product",
        "image_path": "/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk",
    },
    "gsf": {
        "package": "com.google.android.gsf",
        "apk_name": "Gsf.apk",
        "cached_name": "Gsf.apk",
        "partition": "system_ext",
        "image_path": "/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk",
    },
}

# These files are the Google-specific allowlist and package-discovery inputs
# observed in the same API 36.1 Google Play image.  Keep the list explicit so
# a future image change is visible in the provenance report instead of silently
# copying an entire proprietary partition.
XML_INPUTS: tuple[tuple[str, str, str], ...] = (
    ("product", "/etc/permissions/privapp-permissions-google-p.xml", "image/product/etc/permissions/privapp-permissions-google-p.xml"),
    ("product", "/etc/permissions/privapp-permissions-sdk-google.xml", "image/product/etc/permissions/privapp-permissions-sdk-google.xml"),
    ("product", "/etc/permissions/split-permissions-google.xml", "image/product/etc/permissions/split-permissions-google.xml"),
    ("product", "/etc/sysconfig/google-hiddenapi-package-whitelist.xml", "image/product/etc/sysconfig/google-hiddenapi-package-whitelist.xml"),
    ("product", "/etc/sysconfig/google-staged-installer-whitelist.xml", "image/product/etc/sysconfig/google-staged-installer-whitelist.xml"),
    ("product", "/etc/sysconfig/google.xml", "image/product/etc/sysconfig/google.xml"),
    ("product", "/etc/sysconfig/google_build.xml", "image/product/etc/sysconfig/google_build.xml"),
    ("product", "/etc/sysconfig/preinstalled_packages_google_apis_common.xml", "image/product/etc/sysconfig/preinstalled_packages_google_apis_common.xml"),
    ("system_ext", "/etc/permissions/privapp-permissions-google-se.xml", "image/system_ext/etc/permissions/privapp-permissions-google-se.xml"),
)


class PreparationError(RuntimeError):
    pass


def fail(message: str) -> "NoReturn":
    raise PreparationError(message)


def sha256_file(path: Path, chunk_size: int = 16 * 1024 * 1024) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while True:
            block = stream.read(chunk_size)
            if not block:
                return digest.hexdigest()
            digest.update(block)


def load_module(path: Path, name: str) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        fail(f"cannot load helper module {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def find_tool(name: str, explicit: str | None) -> Path | None:
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    for version in ("36.1.0", "36.0.0"):
        candidates.append(SDK_ROOT / "build-tools" / version / name)
    found = shutil.which(name)
    if found:
        candidates.append(Path(found))
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate.resolve()
    return None


def run_command(command: list[str], timeout_seconds: int = 120) -> dict[str, Any]:
    started = time.monotonic()
    try:
        result = subprocess.run(
            command,
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout_seconds,
        )
    except subprocess.TimeoutExpired as error:
        return {
            "status": "timeout",
            "exit_code": None,
            "stdout": bounded_output(error.stdout),
            "stderr": bounded_output(error.stderr),
            "elapsed_seconds": round(time.monotonic() - started, 3),
        }
    except OSError as error:
        return {
            "status": "unavailable",
            "exit_code": None,
            "stdout": "",
            "stderr": str(error),
            "elapsed_seconds": round(time.monotonic() - started, 3),
        }
    return {
        "status": "passed" if result.returncode == 0 else "failed",
        "exit_code": result.returncode,
        "stdout": bounded_output(result.stdout),
        "stderr": bounded_output(result.stderr),
        "elapsed_seconds": round(time.monotonic() - started, 3),
    }


def materialize_partition(
    parser: Any, source: Path, metadata: dict[str, Any], super_offset: int, super_size: int,
    partition_name: str, destination: Path,
) -> dict[str, Any]:
    partition = next((item for item in metadata["partitions"] if item["name"] == partition_name), None)
    if partition is None:
        fail(f"source image has no {partition_name} logical partition")
    first = partition["first_extent_index"]
    extents = metadata["extents"][first : first + partition["num_extents"]]
    if not extents:
        fail(f"{partition_name} has no extents")
    size_bytes = sum(item["num_sectors"] for item in extents) * parser.SECTOR
    destination.parent.mkdir(parents=True, exist_ok=True)
    written = 0
    with source.open("rb") as source_stream, destination.open("w+b") as target:
        for extent in extents:
            length = extent["num_sectors"] * parser.SECTOR
            if extent["target_type"] == parser.LP_TARGET_LINEAR:
                relative = extent["target_data"] * parser.SECTOR
                if relative + length > super_size:
                    fail(f"{partition_name} extent exceeds super partition")
                source_stream.seek(super_offset + relative)
                remaining = length
                while remaining:
                    block = source_stream.read(min(16 * 1024 * 1024, remaining))
                    if not block:
                        fail(f"truncated {partition_name} extent")
                    target.seek(written)
                    target.write(block)
                    written += len(block)
                    remaining -= len(block)
            elif extent["target_type"] == parser.LP_TARGET_ZERO:
                written += length
            else:
                fail(f"unsupported {partition_name} extent target")
        target.truncate(size_bytes)
    return {
        "partition": partition_name,
        "path": str(destination),
        "size_bytes": size_bytes,
        "sha256": sha256_file(destination),
        "extent_count": len(extents),
    }


def extract_file(
    dump_erofs: Path,
    image: Path,
    image_path: str,
    destination: Path,
    *,
    expect_apk: bool = True,
) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = destination.with_name(destination.name + ".tmp")
    with temporary.open("wb") as output:
        result = subprocess.run(
            [str(dump_erofs), "--cat", f"--path={image_path}", str(image)],
            stdout=output,
            stderr=subprocess.PIPE,
            check=False,
            timeout=120,
        )
    if result.returncode != 0 or temporary.stat().st_size < 4:
        temporary.unlink(missing_ok=True)
        fail(f"EROFS extraction failed for {image_path}: {result.stderr.decode(errors='replace')[-1000:]}")
    if expect_apk:
        with temporary.open("rb") as probe:
            if probe.read(4) != b"PK\x03\x04":
                temporary.unlink(missing_ok=True)
                fail(f"extracted file is not an APK: {image_path}")
    os.replace(temporary, destination)


def package_metadata(aapt2: Path | None, apksigner: Path | None, role: str, apk: Path) -> dict[str, Any]:
    record: dict[str, Any] = {
        "role": role,
        "path": str(apk),
        "size_bytes": apk.stat().st_size,
        "sha256": sha256_file(apk),
        "package": ROLES[role]["package"],
        "aapt2": None,
        "apksigner": None,
    }
    if aapt2 is None or apksigner is None:
        record["status"] = "NOT_METADATA_VERIFIED"
        record["reason"] = "aapt2 or apksigner unavailable"
        return record

    badging = run_command([str(aapt2), "dump", "badging", str(apk)])
    signer = run_command([str(apksigner), "verify", "--verbose", "--print-certs", str(apk)])
    package_match = re.search(
        r"^package:\s+name='([^']+)'(?:\s+versionCode='([^']+)')?(?:\s+versionName='([^']+)')?",
        badging["stdout"],
        re.MULTILINE,
    )
    cert_match = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]+)", signer["stdout"])
    v3_match = re.search(r"Verified using v3 scheme.*: true", signer["stdout"])
    record["aapt2"] = {"status": badging["status"], "package_line": package_match.group(0) if package_match else None, "stdout": badging["stdout"], "stderr": badging["stderr"]}
    record["apksigner"] = {"status": signer["status"], "certificate_sha256": cert_match.group(1).lower() if cert_match else None, "v3_verified": bool(v3_match), "stdout": signer["stdout"], "stderr": signer["stderr"]}
    record["package"] = package_match.group(1) if package_match else None
    record["version_code"] = package_match.group(2) if package_match else None
    record["version_name"] = package_match.group(3) if package_match else None
    record["status"] = "passed" if (
        badging["status"] == "passed" and signer["status"] == "passed" and
        record["package"] == ROLES[role]["package"] and cert_match and v3_match
    ) else "NOT_METADATA_VERIFIED"
    return record


def manifest_dependency_audit(metadata: dict[str, Any]) -> dict[str, Any]:
    """Summarize install-time declarations visible in bounded aapt2 badging.

    This is intentionally a static audit.  ``aapt2`` output is bounded by
    ``run_command``; a truncated permission list is therefore reported as
    incomplete instead of being presented as a complete manifest dump.
    """
    roles: dict[str, Any] = {}
    findings: list[dict[str, str]] = []
    for role in ROLES:
        record = metadata[role]
        aapt = record.get("aapt2") or {}
        output = aapt.get("stdout") or ""
        package_match = re.search(r"^package:\s+name='([^']+)'", output, re.MULTILINE)
        target_match = re.search(r"^targetSdkVersion:'([^']+)'", output, re.MULTILINE)
        required_libraries = sorted(set(re.findall(r"^uses-library:'([^']+)'", output, re.MULTILINE)))
        optional_libraries = sorted(set(re.findall(r"^uses-library-not-required:'([^']+)'", output, re.MULTILINE)))
        required_features = sorted(set(re.findall(r"^\s+uses-feature: name='([^']+)'$", output, re.MULTILINE)))
        optional_features = sorted(set(re.findall(r"^\s+uses-feature-not-required: name='([^']+)'$", output, re.MULTILINE)))
        native = re.search(r"^native-code: (.+)$", output, re.MULTILINE)
        alternate_native = re.search(r"^alt-native-code: (.+)$", output, re.MULTILINE)
        permission_names = sorted(set(re.findall(r"^uses-permission: name='([^']+)'", output, re.MULTILINE)))
        roles[role] = {
            "package": package_match.group(1) if package_match else record.get("package"),
            "target_sdk": target_match.group(1) if target_match else None,
            "required_uses_libraries": required_libraries,
            "optional_uses_libraries": optional_libraries,
            "required_features": required_features,
            "optional_features": optional_features,
            "native_abis": native.group(1).replace("'", "").split() if native else [],
            "alternate_native_abis": alternate_native.group(1).replace("'", "").split() if alternate_native else [],
            "split_declarations": [line for line in output.splitlines() if line.startswith("split:")],
            "observed_uses_permission_count": len(permission_names),
            "badging_output_truncated": "<output truncated>" in output,
            "aapt2_status": aapt.get("status"),
        }
        if roles[role]["badging_output_truncated"]:
            findings.append({
                "severity": "info",
                "role": role,
                "finding": "aapt2 badging output was bounded; the observed uses-permission count is not a complete manifest count",
            })
        if required_libraries or roles[role]["split_declarations"]:
            findings.append({
                "severity": "blocker_candidate",
                "role": role,
                "finding": "the APK declares a required shared library or split dependency that must exist in the guest",
            })
    if not any(roles[role]["required_uses_libraries"] or roles[role]["split_declarations"] for role in ROLES):
        findings.append({
            "severity": "info",
            "role": "all",
            "finding": "no required uses-library or split APK dependency was observed in the bounded aapt2 badging output",
        })
    if roles["gms_core"]["alternate_native_abis"]:
        findings.append({
            "severity": "info",
            "role": "gms_core",
            "finding": "GMS Core advertises an armeabi-v7a fallback, but arm64-v8a native code is present; this audit does not require a 32-bit guest",
        })
    return {"source": "aapt2 dump badging", "roles": roles, "findings": findings}


def lineage_audit(apksigner: Path | None, apks: dict[str, Path]) -> dict[str, Any]:
    java = shutil.which("java")
    javac = shutil.which("javac")
    source = ROOT / "Scripts/inspect-apk-lineage.java"
    if apksigner is None or not java or not javac or not source.is_file():
        return {"status": "NOT_METADATA_VERIFIED", "reason": "apksig bridge tools unavailable"}
    jar = apksigner.parent / "lib" / "apksigner.jar"
    if not jar.is_file():
        return {"status": "NOT_METADATA_VERIFIED", "reason": f"missing {jar}"}
    with tempfile.TemporaryDirectory(prefix="meomeoplayer-google-lineage-", dir=str(BRINGUP_ROOT)) as temporary:
        work = Path(temporary)
        java_source = work / "InspectApkLineage.java"
        java_source.write_text(source.read_text(encoding="utf-8"), encoding="utf-8")
        classes = work / "classes"
        classes.mkdir()
        compiled = run_command([javac, "-cp", str(jar), "-d", str(classes), str(java_source)])
        if compiled["status"] != "passed":
            return {"status": "NOT_METADATA_VERIFIED", "stage": "javac", "detail": compiled}
        result = run_command([java, "-cp", f"{classes}{os.pathsep}{jar}", "InspectApkLineage"] + [str(apks[r]) for r in ("play_store", "gms_core", "gsf")])
        if result["status"] != "passed":
            return {"status": "NOT_METADATA_VERIFIED", "stage": "java", "detail": result}
        lines = result["stdout"].splitlines()
        verified = [line for line in lines if line.startswith("VERIFIED\t")]
        current: str | None = None
        records: dict[str, list[str]] = {}
        for line in lines:
            if line.startswith("APK\t"):
                current = line.split("\t", 1)[1]
                records[current] = []
            elif current is not None:
                records[current].append(line)
        pair_lines = [line for line in lines if line.startswith("PAIR_COMPAT\t")]
        verified_all = len(verified) == 3 and all("\ttrue\tV3\ttrue" in line for line in verified)
        lineage_pair = all(any("\tPRESENT\t" in line for line in records.get(str(apks[role]), [])) for role in ("gms_core", "gsf"))
        capability_pair = all(any(line.startswith("CAPABILITY\t") and line.split("\t")[3] == "true" for line in records.get(str(apks[role]), [])) for role in ("gms_core", "gsf"))
        compatible = any(line.endswith(("\ttrue\ttrue", "\ttrue\tfalse", "\tfalse\ttrue")) for line in pair_lines)
        return {
            "status": "passed" if verified_all and lineage_pair and capability_pair and compatible else "NOT_METADATA_VERIFIED",
            "verified_all_v3": verified_all,
            "gms_gsf_lineage_present": lineage_pair,
            "gms_gsf_shared_uid_capability": capability_pair,
            "gms_gsf_pair_compatibility": compatible,
            "pair_lines": pair_lines,
            "raw": lines,
        }


def canonical_tree_digest(source: Path) -> tuple[str, int]:
    validator = load_module(ROOT / "Scripts/validate-meomeo-gms-bundle.py", "meomeo_gms_validator")
    digest, count, kind = validator.external_input_digest(source)
    if kind != "directory":
        fail("canonical Google bundle must be a directory")
    return digest, count


def parse_privileged_permissions(xml_paths: list[Path]) -> dict[str, list[str]]:
    packages = {item["package"]: role for role, item in ROLES.items()}
    result = {role: [] for role in ROLES}
    for path in xml_paths:
        try:
            root = ET.fromstring(path.read_text(encoding="utf-8"))
        except (OSError, ET.ParseError):
            continue
        for node in root.iter():
            if node.tag.rsplit("}", 1)[-1] != "privapp-permissions":
                continue
            role = packages.get(node.attrib.get("package", ""))
            if role is None:
                continue
            for permission in node:
                name = permission.attrib.get("name", "")
                if PERMISSION_NAME.fullmatch(name):
                    result[role].append(name)
    return {role: sorted(set(values)) for role, values in result.items()}


def xml_integration_audit(xml_paths: list[Path], bundle: Path) -> dict[str, Any]:
    """Compare selected image XMLs with the validator's fixed staging allowlist."""
    role_packages = {role: item["package"] for role, item in ROLES.items()}
    validator_sources = {
        "image/product/etc/permissions/privapp-permissions-google-p.xml",
        "image/system_ext/etc/permissions/privapp-permissions-google-se.xml",
        "image/product/etc/permissions/split-permissions-google.xml",
        "image/product/etc/sysconfig/google-hiddenapi-package-whitelist.xml",
        "image/product/etc/sysconfig/google-staged-installer-whitelist.xml",
        "image/product/etc/sysconfig/google.xml",
        "image/product/etc/sysconfig/google_build.xml",
    }
    files: list[dict[str, Any]] = []
    projections: dict[str, dict[str, Any]] = {
        role: {"source_total": 0, "valid_permissions": 0, "framework_permissions": 0, "non_framework_permissions": [], "validator_contract_count": 0}
        for role in ROLES
    }
    for _, _, target in XML_INPUTS:
        relative = Path(target)
        path = bundle / relative
        if not path.is_file():
            files.append({"path": target, "status": "missing"})
            continue
        text = path.read_text(encoding="utf-8")
        try:
            root = ET.fromstring(text)
            tags: dict[str, int] = {}
            for node in root.iter():
                name = node.tag.rsplit("}", 1)[-1]
                tags[name] = tags.get(name, 0) + 1
        except ET.ParseError as error:
            files.append({"path": target, "status": "invalid_xml", "error": str(error)})
            continue
        references = [role for role, package in role_packages.items() if package in text]
        status = "staged_by_validator_fixed_filter" if target in validator_sources else "retained_provenance_only"
        files.append({
            "path": target,
            "status": status,
            "referenced_roles": references,
            "tags": tags,
            "validator_direct_copy": status == "staged_by_validator_fixed_filter",
        })
        for role, package in role_packages.items():
            for node in root.iter():
                if node.tag.rsplit("}", 1)[-1] != "privapp-permissions" or node.attrib.get("package") != package:
                    continue
                for permission in node:
                    name = permission.attrib.get("name", "")
                    projections[role]["source_total"] += 1
                    if PERMISSION_NAME.fullmatch(name):
                        projections[role]["valid_permissions"] += 1
                    if name.startswith("android.permission."):
                        projections[role]["framework_permissions"] += 1
                    elif name:
                        projections[role]["non_framework_permissions"].append(name)
    contract = parse_privileged_permissions([bundle / target for _, _, target in XML_INPUTS if (bundle / target).is_file()])
    for role in ROLES:
        projections[role]["non_framework_permissions"] = sorted(set(projections[role]["non_framework_permissions"]))
        projections[role]["validator_contract_count"] = len(contract[role])
        projections[role]["preserved_non_framework_permissions"] = projections[role]["non_framework_permissions"]
    findings: list[dict[str, Any]] = [
        {
            "severity": "info",
            "finding": "the validator stages the fixed core-role XML allowlist into the generated GMS folder and emits gms-copy-files.mk",
            "staged_sources": sorted(validator_sources),
        },
        {
            "severity": "info",
            "finding": "unrelated XML inputs remain provenance-only and are not copied into the guest",
            "files": [item["path"] for item in files if item.get("status") == "retained_provenance_only"],
        },
    ]
    preserved = {
        role: values["preserved_non_framework_permissions"]
        for role, values in projections.items()
        if values["preserved_non_framework_permissions"]
    }
    if preserved:
        findings.append({
            "severity": "info",
            "finding": "validated non-framework permissions are preserved in the privileged-permission contract",
            "preserved_non_framework_permissions": preserved,
        })
    return {
        "validator": "Scripts/validate-meomeo-gms-bundle.py",
        "validator_directly_consumed_bundle_xml": sorted(validator_sources),
        "files": files,
        "privapp_projection": projections,
        "findings": findings,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--input-dir", type=Path, default=DEFAULT_INPUT)
    parser.add_argument("--bundle-dir", type=Path, default=DEFAULT_BUNDLE)
    parser.add_argument("--report", type=Path, default=DEFAULT_REPORT)
    parser.add_argument("--dump-erofs", type=Path)
    parser.add_argument("--aapt2", type=Path)
    parser.add_argument("--apksigner", type=Path)
    args = parser.parse_args()

    try:
        source = args.source.expanduser().resolve()
        input_dir = args.input_dir.expanduser().resolve()
        bundle = args.bundle_dir.expanduser().resolve()
        report_path = args.report.expanduser().resolve()
        if not source.is_file() or source.is_symlink():
            fail(f"source image is missing or a symlink: {source}")
        if not input_dir.is_dir() or input_dir.is_symlink():
            fail(f"input directory is missing or a symlink: {input_dir}")
        BRINGUP_ROOT.mkdir(parents=True, exist_ok=True)
        source_hash = sha256_file(source)
        prep = load_module(ROOT / "Scripts/prepare-play-store.py", "meomeoplayer_prepare_play_store")
        extraction: dict[str, Any] = {"mode": "reused_materialized_input", "source_image": str(source)}

        apks: dict[str, Path] = {}
        for role, spec in ROLES.items():
            cached = input_dir / spec["cached_name"]
            if not cached.is_file() or cached.is_symlink() or cached.stat().st_size < 4:
                apks = {}
                break
            apks[role] = cached

        xml_paths: list[Path] = []
        if not apks or any(not (input_dir / "xml" / Path(target).name).is_file() for _, _, target in XML_INPUTS):
            if not args.dump_erofs:
                fail("materialized APK/XML cache is incomplete; pass --dump-erofs for offline extraction")
            dump_erofs = args.dump_erofs.expanduser().resolve()
            if not dump_erofs.is_file() or not os.access(dump_erofs, os.X_OK):
                fail(f"dump.erofs is unavailable: {dump_erofs}")
            with source.open("rb") as source_stream:
                gpt = prep.parse_gpt(source_stream, source.stat().st_size)
                super_partition = next((item for item in gpt["partitions"] if item["name"] == "super"), None)
                if super_partition is None:
                    fail("source image has no GPT super partition")
                super_offset = super_partition["first_lba"] * prep.SECTOR
                super_size = (super_partition["last_lba"] - super_partition["first_lba"] + 1) * prep.SECTOR
                geometry = prep.parse_geometry(source_stream, super_offset, super_size)
                metadata = prep.parse_metadata(source_stream, super_offset + 3 * prep.LP_GEOMETRY_SIZE, geometry["metadata_max_size"])
            image_paths: dict[str, Path] = {}
            for partition_name in {item["partition"] for item in ROLES.values()} | {item[0] for item in XML_INPUTS}:
                image_path = input_dir / f"{partition_name}.img"
                extraction[partition_name] = materialize_partition(prep, source, metadata, super_offset, super_size, partition_name, image_path)
                image_paths[partition_name] = image_path
            for role, spec in ROLES.items():
                destination = input_dir / spec["apk_name"]
                extract_file(dump_erofs, image_paths[spec["partition"]], spec["image_path"], destination)
                apks[role] = destination
            for partition, image_path, target in XML_INPUTS:
                destination = input_dir / "xml" / Path(target).name
                extract_file(dump_erofs, image_paths[partition], image_path, destination, expect_apk=False)
                xml_paths.append(destination)
            extraction["mode"] = "extracted_from_same_playstore_image"
        else:
            for _, _, target in XML_INPUTS:
                candidate = input_dir / "xml" / Path(target).name
                if candidate.is_file() and not candidate.is_symlink():
                    xml_paths.append(candidate)

        metadata_tools = {"aapt2": find_tool("aapt2", str(args.aapt2) if args.aapt2 else None), "apksigner": find_tool("apksigner", str(args.apksigner) if args.apksigner else None)}
        metadata: dict[str, Any] = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            futures = {pool.submit(package_metadata, metadata_tools["aapt2"], metadata_tools["apksigner"], role, path): role for role, path in apks.items()}
            for future in concurrent.futures.as_completed(futures):
                role = futures[future]
                metadata[role] = future.result()
        metadata = {role: metadata[role] for role in ROLES}
        lineage = lineage_audit(metadata_tools["apksigner"], apks)
        manifest_audit = manifest_dependency_audit(metadata)

        bundle.mkdir(parents=True, exist_ok=True)
        for role, spec in ROLES.items():
            target = bundle / spec["apk_name"]
            shutil.copyfile(apks[role], target)
        for source_xml, _, target_rel in XML_INPUTS:
            candidate = input_dir / "xml" / Path(target_rel).name
            if candidate.is_file() and not candidate.is_symlink():
                target = bundle / target_rel
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(candidate, target)
        staged_xml = [bundle / target for _, _, target in XML_INPUTS if (bundle / target).is_file()]
        permissions = parse_privileged_permissions(staged_xml)
        xml_audit = xml_integration_audit(staged_xml, bundle)
        package_contract = {
            "schema": 1,
            "distribution": "operator-provided",
            "source_kind": "directory",
            "source_image": str(source),
            "source_image_sha256": source_hash,
            "signing_lineage_verified": lineage.get("status") == "passed" and all(item.get("status") == "passed" for item in metadata.values()),
            "packages": {},
            "privileged_permissions": permissions,
        }
        for role, spec in ROLES.items():
            item = metadata[role]
            package_contract["packages"][role] = {
                "package": spec["package"],
                "apk": spec["apk_name"],
                "sha256": item["sha256"],
                "signer_cert_sha256": (item.get("apksigner") or {}).get("certificate_sha256") or "0" * 64,
                "partition": "product" if role != "gsf" else "system_ext",
            }
        (bundle / "bundle.json").write_text(json.dumps(package_contract, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (bundle / "source-provenance.json").write_text(json.dumps({"schema": "meomeoplayer.google-services-source.v1", "source_image": str(source), "source_image_sha256": source_hash, "source_image_size_bytes": source.stat().st_size, "extraction": extraction, "xml_inputs": [target for _, _, target in XML_INPUTS if (bundle / target).is_file()], "scope": "static local extraction only; no VM, adb, install, certification or Play Integrity claim"}, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        tree_hash, entry_count = canonical_tree_digest(bundle)
        report = {
            "schema": "meomeoplayer.google-services-bundle.v1",
            "created_at_unix": int(time.time()),
            "status": "READY_FOR_LINUX_VALIDATOR" if package_contract["signing_lineage_verified"] else "NOT_METADATA_VERIFIED",
            "source_kind": "directory",
            "source_name": bundle.name,
            "source_sha256": tree_hash,
            "entry_count": entry_count,
            "bundle_directory": str(bundle),
            "source_image": {"path": str(source), "size_bytes": source.stat().st_size, "sha256": source_hash},
            "packages": metadata,
            "manifest_dependency_audit": manifest_audit,
            "xml_integration_audit": xml_audit,
            "signing_lineage_audit": lineage,
            "privileged_permissions": permissions,
            "contract": package_contract,
            "scope": {"read_only": True, "emulator_started": False, "adb_used": False, "package_installed": False, "system_image_modified": False, "play_integrity_tested": False},
        }
        report_path.parent.mkdir(parents=True, exist_ok=True)
        temporary = report_path.with_name(report_path.name + ".tmp")
        temporary.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(temporary, report_path)
        print(json.dumps({"status": report["status"], "bundle": str(bundle), "source_sha256": tree_hash, "report": str(report_path)}, indent=2))
        return 0 if report["status"] == "READY_FOR_LINUX_VALIDATOR" else 3
    except (OSError, PreparationError, subprocess.SubprocessError, concurrent.futures.CancelledError) as error:
        print(f"prepare-google-services-bundle: error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
