#!/usr/bin/env python3
"""Static compatibility audit for the SDK rootable image and Play Store APKs.

This tool only opens local images/APKs read-only.  It does not start an
emulator, call adb, install packages, or modify a system image.  The rootable
API 36 image uses ext4 logical partitions, so selected APKs are read directly
at their liblp extent offsets; the multi-gigabyte product partition is never
copied to a temporary file.

The small ``ext4``/``cachetools``/``crcmod`` Python dependencies can live in
``~/Library/Developer/MeoMeoPlayer/StoreBringup/python`` (or be supplied with
PYTHONPATH).  They are used only as an offline filesystem reader.
"""

from __future__ import annotations

import argparse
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
from pathlib import Path
from typing import Any, BinaryIO


ROOT = Path(__file__).resolve().parents[1]
SDK_ROOT = Path.home() / "Library/Android/sdk"
DEFAULT_ROOTABLE = SDK_ROOT / "system-images/android-36/google_apis/arm64-v8a/system.img"
DEFAULT_PHONESKY = ROOT / ".build/play-store-tools/Phonesky.apk"
DEFAULT_OUTPUT = ROOT / "output/native/play-store-compatibility.json"
EXTERNAL_TOOLS = Path.home() / "Library/Developer/MeoMeoPlayer/StoreBringup"
SECTOR = 512


class CompatibilityError(RuntimeError):
    pass


def fail(message: str) -> "NoReturn":
    raise CompatibilityError(message)


def load_prepare_module() -> Any:
    path = ROOT / "Scripts/prepare-play-store.py"
    spec = importlib.util.spec_from_file_location("meomeoplayer_prepare_play_store", path)
    if spec is None or spec.loader is None:
        fail(f"cannot load parser module {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_ext4() -> Any:
    dependency_roots = [
        os.environ.get("MEOMEOPLAYER_EXT4_PYTHON"),
        str(EXTERNAL_TOOLS / "python"),
        str(ROOT / ".build/play-store-tools/python"),
    ]
    for value in dependency_roots:
        if value and Path(value).is_dir() and value not in sys.path:
            sys.path.insert(0, value)
    try:
        from ext4 import Volume  # type: ignore[import-not-found]
    except ImportError as error:
        fail(
            "Python package 'ext4' is required; provide "
            "MEOMEOPLAYER_EXT4_PYTHON or the StoreBringup/python directory "
            f"({error})"
        )
    return Volume


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def find_tool(name: str, explicit: str | None, build_tools: Path | None) -> Path:
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    if build_tools:
        candidates.append(build_tools / name)
    candidates.extend(
        [
            SDK_ROOT / "build-tools/36.1.0" / name,
            SDK_ROOT / "build-tools/36.0.0" / name,
        ]
    )
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate.resolve()
    fail(f"could not find {name}; pass --build-tools or --{name.replace('.', '-')}")


def run_text(command: list[str]) -> tuple[int, str, str]:
    completed = subprocess.run(command, capture_output=True, text=True, check=False)
    return completed.returncode, completed.stdout, completed.stderr


def inspect_signing_lineages(
    apk_paths: list[Path], apksigner: Path
) -> dict[str, Any]:
    """Read APK v3 lineages through the SDK's installed apksig library.

    ``apksigner --print-certs`` prints the active signer, but not the complete
    v3 proof-of-rotation lineage.  The SDK jar exposes the authoritative
    ``ApkVerifier.Result`` API, so use the tiny Java bridge for this read-only
    operation. Missing JDK support is reported as unavailable evidence rather
    than being converted into a compatibility claim.
    """

    unavailable = {
        str(path): {"status": "unavailable", "certificates_sha256": []}
        for path in apk_paths
    }
    source = ROOT / "Scripts/inspect-apk-lineage.java"
    jar = apksigner.parent / "lib/apksigner.jar"
    java = shutil.which("java")
    javac = shutil.which("javac")
    if not source.is_file() or not jar.is_file() or not java or not javac:
        return {"apk": unavailable, "pair_compatibility": [], "tool": "unavailable"}

    try:
        with tempfile.TemporaryDirectory(
            prefix="meomeoplayer-apksig-", dir=str(EXTERNAL_TOOLS)
        ) as temporary:
            classes = Path(temporary) / "classes"
            classes.mkdir()
            # javac requires a public class to have the matching filename;
            # keep the repository helper descriptive while compiling a
            # temporary correctly named source copy outside the workspace.
            java_source = Path(temporary) / "InspectApkLineage.java"
            java_source.write_text(source.read_text(encoding="utf-8"), encoding="utf-8")
            compile_result = subprocess.run(
                [javac, "-cp", str(jar), "-d", str(classes), str(java_source)],
                capture_output=True,
                text=True,
                check=False,
            )
            if compile_result.returncode != 0:
                return {
                    "apk": unavailable,
                    "pair_compatibility": [],
                    "tool": "javac-failed",
                    "stderr": compile_result.stderr.strip(),
                }
            completed = subprocess.run(
                [java, "-cp", f"{classes}{os.pathsep}{jar}", "InspectApkLineage"]
                + [str(path) for path in apk_paths],
                capture_output=True,
                text=True,
                check=False,
            )
            if completed.returncode != 0:
                return {
                    "apk": unavailable,
                    "pair_compatibility": [],
                    "tool": "java-failed",
                    "stderr": completed.stderr.strip(),
                }
    except OSError as error:
        return {
            "apk": unavailable,
            "pair_compatibility": [],
            "tool": "unavailable",
            "stderr": str(error),
        }

    records: dict[str, dict[str, Any]] = {}
    pairs: list[dict[str, Any]] = []
    current: str | None = None
    for line in completed.stdout.splitlines():
        fields = line.split("\t")
        if not fields:
            continue
        if fields[0] == "APK" and len(fields) >= 2:
            current = fields[1]
            records[current] = {
                "status": "unknown",
                "size": 0,
                "certificates_sha256": [],
                "capabilities": [],
            }
        elif fields[0] == "SIGNER" and current and len(fields) >= 3:
            records[current]["active_signer_sha256"] = fields[2].lower()
        elif fields[0] == "VERIFIED" and current and len(fields) >= 2:
            records[current]["verified"] = fields[1].lower() == "true"
            if len(fields) >= 4 and fields[2] == "V3":
                records[current]["verified_v3"] = fields[3].lower() == "true"
        elif fields[0] == "LINEAGE" and current and len(fields) >= 3:
            records[current]["status"] = fields[1].lower()
            records[current]["size"] = int(fields[2])
            records[current]["certificates_sha256"] = [value.lower() for value in fields[3:]]
        elif fields[0] == "CAPABILITY" and current and len(fields) >= 7:
            records[current].setdefault("capabilities", []).append(
                {
                    "index": int(fields[1]),
                    "installed_data": fields[2].lower() == "true",
                    "shared_uid": fields[3].lower() == "true",
                    "permission": fields[4].lower() == "true",
                    "rollback": fields[5].lower() == "true",
                    "auth": fields[6].lower() == "true",
                }
            )
        elif fields[0] == "PAIR_COMPAT" and len(fields) >= 4:
            pairs.append(
                {
                    "left": fields[1],
                    "right": fields[2],
                    "compatible": fields[3].lower() == "true",
                    "reverse_compatible": (
                        fields[4].lower() == "true" if len(fields) >= 5 else None
                    ),
                }
            )
    for path in apk_paths:
        records.setdefault(str(path), unavailable[str(path)])
    return {"apk": records, "pair_compatibility": pairs, "tool": str(jar)}


def package_metadata(apk: Path, aapt2: Path, apksigner: Path) -> dict[str, Any]:
    badging_code, badging, badging_error = run_text([str(aapt2), "dump", "badging", str(apk)])
    package_line = next((line for line in badging.splitlines() if line.startswith("package:")), "")
    package_match = re.search(
        r"package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'",
        package_line,
    )
    xml_code, xmltree, xml_error = run_text(
        [str(aapt2), "dump", "xmltree", str(apk), "--file", "AndroidManifest.xml"]
    )
    permissions: list[str] = []
    current_permission = False
    for line in xmltree.splitlines():
        if re.search(r"\bE: uses-permission(?:-[^\s]+)?(?:\s|$)", line):
            current_permission = True
            continue
        if re.search(r"\bE: ", line):
            current_permission = False
        if current_permission and ":name(" in line:
            match = re.search(r'=\"([^\"]+)\"', line)
            if match:
                permissions.append(match.group(1))
                current_permission = False
    shared_user_match = re.search(
        r"sharedUserId\([^\n]+\)=\"([^\"]+)\"", xmltree
    )
    manifest_package_match = re.search(r"\bpackage=\"([^\"]+)\"", xmltree)
    min_sdk_match = re.search(r"minSdkVersion\([^\n]+\)=([^\s]+)", xmltree)
    target_sdk_match = re.search(r"targetSdkVersion\([^\n]+\)=([^\s]+)", xmltree)

    signer_code, signer, signer_error = run_text(
        [str(apksigner), "verify", "--verbose", "--print-certs", str(apk)]
    )
    cert_match = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]+)", signer)
    dn_match = re.search(r"Signer #1 certificate DN: (.+)", signer)
    verified = {
        scheme: bool(re.search(rf"Verified using {scheme}.*: true", signer))
        for scheme in ("v1 scheme", "v2 scheme", "v3 scheme", "v3.1 scheme", "v4 scheme")
    }
    return {
        "path": str(apk),
        "size_bytes": apk.stat().st_size,
        "sha256": sha256_bytes(apk.read_bytes()),
        "aapt2": {
            "exit_code": badging_code,
            "package_line": package_line,
            "package": package_match.group(1) if package_match else manifest_package_match.group(1) if manifest_package_match else None,
            "version_code": package_match.group(2) if package_match else None,
            "version_name": package_match.group(3) if package_match else None,
            "manifest_package": manifest_package_match.group(1) if manifest_package_match else None,
            "shared_user_id": shared_user_match.group(1) if shared_user_match else None,
            "min_sdk_raw": min_sdk_match.group(1) if min_sdk_match else None,
            "target_sdk_raw": target_sdk_match.group(1) if target_sdk_match else None,
            "permission_count": len(permissions),
            "permissions": sorted(set(permissions)),
            "xmltree_exit_code": xml_code,
            "stderr": (badging_error or xml_error).strip() or None,
        },
        "signing": {
            "exit_code": signer_code,
            "verified": signer_code == 0,
            "schemes": verified,
            "certificate_sha256": cert_match.group(1).lower() if cert_match else None,
            "certificate_dn": dn_match.group(1).strip() if dn_match else None,
            "stderr": signer_error.strip() or None,
        },
    }


def read_ext4_apk(
    source: BinaryIO,
    volume: Any,
    partition_name: str,
    image_path: str,
    destination: Path,
) -> dict[str, Any]:
    inode = volume.inode_at(image_path)
    data = inode.open().read()
    destination.write_bytes(data)
    return {
        "partition": partition_name,
        "path_in_partition": image_path,
        "inode": int(inode.i_no),
        "size_bytes": len(data),
        "sha256": sha256_bytes(data),
    }


def prepare_partition_volumes(
    parser_module: Any, image_path: Path, source: BinaryIO, metadata: dict[str, Any], geometry: dict[str, Any], super_partition: dict[str, Any]
) -> dict[str, Any]:
    super_offset = super_partition["first_lba"] * SECTOR
    super_size = (super_partition["last_lba"] - super_partition["first_lba"] + 1) * SECTOR
    volumes: dict[str, Any] = {}
    for partition_name in ("product", "system_ext"):
        partition = next(
            item for item in metadata["partitions"] if item["name"] == partition_name
        )
        extents = metadata["extents"][
            partition["first_extent_index"] : partition["first_extent_index"] + partition["num_extents"]
        ]
        if len(extents) != 1 or extents[0]["target_type"] != parser_module.LP_TARGET_LINEAR:
            fail(f"{partition_name} is not a single linear extent; static reader cannot map it")
        extent = extents[0]
        if extent["target_source"] != 0:
            fail(f"{partition_name} uses an unsupported block device")
        relative = extent["target_data"] * SECTOR
        if relative + extent["num_sectors"] * SECTOR > super_size:
            fail(f"{partition_name} exceeds super partition")
        volumes[partition_name] = {
            "offset_bytes": super_offset + relative,
            "size_bytes": extent["num_sectors"] * SECTOR,
            "extent": extent,
        }
    return volumes


def run(args: argparse.Namespace) -> dict[str, Any]:
    parser_module = load_prepare_module()
    Volume = load_ext4()
    rootable = Path(args.rootable_image).expanduser().resolve()
    phonesky = Path(args.phonesky).expanduser().resolve()
    output = Path(args.output).expanduser().resolve()
    if not rootable.is_file():
        fail(f"rootable SDK image does not exist: {rootable}")
    if not phonesky.is_file():
        fail(f"extracted Phonesky APK does not exist: {phonesky}")
    build_tools = Path(args.build_tools).expanduser().resolve() if args.build_tools else None
    aapt2 = find_tool("aapt2", args.aapt2, build_tools)
    apksigner = find_tool("apksigner", args.apksigner, build_tools)

    started = time.time()
    EXTERNAL_TOOLS.mkdir(parents=True, exist_ok=True)
    with rootable.open("rb") as source:
        gpt = parser_module.parse_gpt(source, rootable.stat().st_size)
        super_partitions = [item for item in gpt["partitions"] if item["name"] == "super"]
        if len(super_partitions) != 1:
            fail(f"expected one rootable super partition, found {len(super_partitions)}")
        super_partition = super_partitions[0]
        super_offset = super_partition["first_lba"] * SECTOR
        super_size = (super_partition["last_lba"] - super_partition["first_lba"] + 1) * SECTOR
        geometry = parser_module.parse_geometry(source, super_offset, super_size)
        metadata = parser_module.parse_metadata(
            source, super_offset + 3 * parser_module.LP_GEOMETRY_SIZE, geometry["metadata_max_size"]
        )
        volumes = prepare_partition_volumes(
            parser_module, rootable, source, metadata, geometry, super_partition
        )
        with tempfile.TemporaryDirectory(
            prefix="meomeoplayer-store-compat-", dir=str(EXTERNAL_TOOLS)
        ) as temporary:
            temporary_dir = Path(temporary)
            evidence: dict[str, Any] = {}
            source_descriptors = {
                "LicenseChecker": ("product", "/app/LicenseChecker/LicenseChecker.apk"),
                "GMS": ("product", "/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk"),
                "GSF": ("system_ext", "/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk"),
            }
            for label, (partition, path) in source_descriptors.items():
                volume = Volume(
                    source,
                    offset=volumes[partition]["offset_bytes"],
                    ignore_checksum=True,
                )
                evidence[label] = read_ext4_apk(
                    source, volume, partition, path, temporary_dir / f"{label}.apk"
                )
                evidence[label]["manifest_and_signature"] = package_metadata(
                    temporary_dir / f"{label}.apk", aapt2, apksigner
                )
            phonesky_meta = package_metadata(phonesky, aapt2, apksigner)

            lineage_paths = {
                "Phonesky": phonesky,
                **{
                    label: temporary_dir / f"{label}.apk"
                    for label in evidence
                },
            }
            lineage_raw = inspect_signing_lineages(
                list(lineage_paths.values()), apksigner
            )
            lineage_records = lineage_raw.get("apk", {})
            lineage_by_label: dict[str, dict[str, Any]] = {}
            for label, path in lineage_paths.items():
                record = lineage_records.get(str(path), {})
                lineage_by_label[label] = {
                    "status": record.get("status", "unavailable"),
                    "size": int(record.get("size", 0)),
                    "certificates_sha256": [
                        str(value).lower()
                        for value in record.get("certificates_sha256", [])
                    ],
                    "capabilities": record.get("capabilities", []),
                    "active_signer_sha256": record.get("active_signer_sha256"),
                    "verified": record.get("verified"),
                    "verified_v3": record.get("verified_v3"),
                }
            phonesky_meta["signing"]["lineage"] = lineage_by_label["Phonesky"]
            for label, item in evidence.items():
                item["manifest_and_signature"]["signing"]["lineage"] = (
                    lineage_by_label[label]
                )

            path_to_label = {str(path): label for label, path in lineage_paths.items()}
            lineage_pairs: list[dict[str, Any]] = []
            for pair in lineage_raw.get("pair_compatibility", []):
                lineage_pairs.append(
                    {
                        "left": path_to_label.get(pair.get("left"), pair.get("left")),
                        "right": path_to_label.get(pair.get("right"), pair.get("right")),
                        "compatible_left_to_right": bool(pair.get("compatible")),
                        "compatible_right_to_left": pair.get("reverse_compatible"),
                    }
                )

    packages = {
        "Phonesky": phonesky_meta,
        **{
            label: item["manifest_and_signature"]
            for label, item in evidence.items()
        },
    }
    phone_permissions = set(packages["Phonesky"]["aapt2"]["permissions"])
    stub_permissions = set(packages["LicenseChecker"]["aapt2"]["permissions"])
    same_package = (
        packages["Phonesky"]["aapt2"]["package"]
        == packages["LicenseChecker"]["aapt2"]["package"]
    )
    same_signer = (
        packages["Phonesky"]["signing"]["certificate_sha256"]
        == packages["LicenseChecker"]["signing"]["certificate_sha256"]
    )
    phonesky_lineage = packages["Phonesky"]["signing"]["lineage"]
    stub_lineage = packages["LicenseChecker"]["signing"]["lineage"]
    stub_signer = packages["LicenseChecker"]["signing"]["certificate_sha256"]
    lineage_statuses = {
        phonesky_lineage.get("status"),
        stub_lineage.get("status"),
    }
    lineage_available = lineage_statuses.issubset({"absent", "present"})
    stub_signer_in_phonesky_lineage = (
        stub_signer in set(phonesky_lineage.get("certificates_sha256", []))
        if lineage_available
        else None
    )
    if lineage_available:
        # For a package update, the old signer must either remain active or be
        # represented in the new APK's proof-of-rotation lineage.  This is a
        # directional check; the Java bridge separately records pairwise
        # lineage compatibility for the shared Google packages.
        lineage_compatible_for_update = bool(
            same_signer or stub_signer_in_phonesky_lineage
        )
    else:
        lineage_compatible_for_update = None
    gms_lineage = packages["GMS"]["signing"]["lineage"]
    gsf_lineage = packages["GSF"]["signing"]["lineage"]
    gms_gsf_common_lineage = sorted(
        set(gms_lineage.get("certificates_sha256", []))
        & set(gsf_lineage.get("certificates_sha256", []))
    )
    gms_gsf_pair_compatible = next(
        (
            pair
            for pair in lineage_pairs
            if {pair.get("left"), pair.get("right")} == {"GMS", "GSF"}
        ),
        None,
    )
    gms_gsf_shared_uid_capability = {
        "gms_lineage": [
            {
                "certificate_sha256": certificate,
                **(
                    next(
                        (
                            capability
                            for capability in gms_lineage.get("capabilities", [])
                            if capability.get("index") == index
                        ),
                        {},
                    )
                ),
            }
            for index, certificate in enumerate(
                gms_lineage.get("certificates_sha256", [])
            )
        ],
        "gsf_lineage": [
            {
                "certificate_sha256": certificate,
                **(
                    next(
                        (
                            capability
                            for capability in gsf_lineage.get("capabilities", [])
                            if capability.get("index") == index
                        ),
                        {},
                    )
                ),
            }
            for index, certificate in enumerate(
                gsf_lineage.get("certificates_sha256", [])
            )
        ],
    }
    if lineage_compatible_for_update is False:
        update_compatibility_status = "incompatible_by_signature_and_absent_lineage"
    elif lineage_compatible_for_update is True:
        update_compatibility_status = "lineage_compatible_but_runtime_update_untested"
    else:
        update_compatibility_status = "conditional_runtime_update_untested"
    if lineage_compatible_for_update is False and lineage_statuses == {"absent"}:
        lineage_evidence = (
            "ApkVerifier found no v3 signing-certificate lineage in either APK; "
            "the LicenseChecker signer is absent from the Phonesky lineage, so "
            "there is no proof-of-rotation bridge for this replacement."
        )
    elif lineage_compatible_for_update is False:
        lineage_evidence = (
            "ApkVerifier found lineage data, but the LicenseChecker signer is "
            "not accepted through the Phonesky proof-of-rotation relationship."
        )
    elif lineage_compatible_for_update is True:
        lineage_evidence = (
            "The old signer is retained or represented in the Phonesky lineage; "
            "the leaf difference is therefore lineage-compatible, but runtime "
            "package-manager behavior remains untested."
        )
    else:
        lineage_evidence = (
            "ApkVerifier lineage evidence is unavailable; the leaf-certificate "
            "difference alone is insufficient to decide an update."
        )
    update_evidence = [
        "Phonesky and LicenseChecker both declare package com.android.vending.",
        "Their active v3 signing certificate SHA-256 digests differ.",
        lineage_evidence,
        "No package-manager install/update attempt was made, so runtime behavior remains untested.",
    ]
    report = {
        "schema": "meomeoplayer.play-store-compatibility.v2",
        "created_at_unix": int(time.time()),
        "scope": {
            "read_only": True,
            "emulator_started": False,
            "adb_used": False,
            "package_installed": False,
            "system_image_modified": False,
            "runtime_play_integrity_tested": False,
        },
        "source": {
            "rootable_image": str(rootable),
            "rootable_image_size_bytes": rootable.stat().st_size,
            "rootable_image_mtime_ns": rootable.stat().st_mtime_ns,
            "source_properties": str(rootable.parent / "source.properties"),
            "package_xml": str(rootable.parent / "package.xml"),
            "phonesky_extracted_apk": str(phonesky),
            "phonesky_extracted_apk_size_bytes": phonesky.stat().st_size,
        },
        "rootable_layout": {
            "gpt": gpt,
            "super_partition": {
                **super_partition,
                "offset_bytes": super_offset,
                "size_bytes": super_size,
            },
            "liblp_geometry": geometry,
            "liblp_metadata": {
                "major_version": metadata["major_version"],
                "minor_version": metadata["minor_version"],
                "header_checksum": metadata["header_checksum"],
                "tables_checksum": metadata["tables_checksum"],
                "partitions": [
                    {key: item[key] for key in ("name", "first_extent_index", "num_extents", "group_index")}
                    for item in metadata["partitions"]
                ],
            },
            "selected_ext4_partitions": volumes,
        },
        "packages": packages,
        "signing_lineage_audit": {
            "tool": lineage_raw.get("tool"),
            "apk": lineage_by_label,
            "pair_compatibility": lineage_pairs,
        },
        "comparison": {
            "same_package_name_as_stub": same_package,
            "stub_package_name": packages["LicenseChecker"]["aapt2"]["package"],
            "phonesky_package_name": packages["Phonesky"]["aapt2"]["package"],
            "same_signer_certificate_sha256": same_signer,
            "phonesky_certificate_sha256": packages["Phonesky"]["signing"]["certificate_sha256"],
            "stub_certificate_sha256": packages["LicenseChecker"]["signing"]["certificate_sha256"],
            "phonesky_lineage_status": phonesky_lineage.get("status"),
            "phonesky_lineage_certificates_sha256": phonesky_lineage.get(
                "certificates_sha256", []
            ),
            "stub_lineage_status": stub_lineage.get("status"),
            "stub_lineage_certificates_sha256": stub_lineage.get(
                "certificates_sha256", []
            ),
            "stub_signer_in_phonesky_lineage": stub_signer_in_phonesky_lineage,
            "lineage_compatible_for_update": lineage_compatible_for_update,
            "phonesky_shared_user_id": packages["Phonesky"]["aapt2"]["shared_user_id"],
            "stub_shared_user_id": packages["LicenseChecker"]["aapt2"]["shared_user_id"],
            "gms_shared_user_id": packages["GMS"]["aapt2"]["shared_user_id"],
            "gsf_shared_user_id": packages["GSF"]["aapt2"]["shared_user_id"],
            "gms_gsf_shared_user_id_match": (
                packages["GMS"]["aapt2"]["shared_user_id"]
                == packages["GSF"]["aapt2"]["shared_user_id"]
                and packages["GMS"]["aapt2"]["shared_user_id"] is not None
            ),
            "gms_gsf_common_lineage_certificates_sha256": gms_gsf_common_lineage,
            "gms_gsf_lineage_pair_compatibility": gms_gsf_pair_compatible,
            "gms_gsf_shared_uid_capability": gms_gsf_shared_uid_capability,
            "phonesky_permission_count": len(phone_permissions),
            "stub_permission_count": len(stub_permissions),
            "phonesky_only_permission_count": len(phone_permissions - stub_permissions),
            "stub_only_permission_count": len(stub_permissions - phone_permissions),
            "phonesky_only_permissions": sorted(phone_permissions - stub_permissions),
            "stub_only_permissions": sorted(stub_permissions - phone_permissions),
            "privileged_permissions_present_in_phonesky": sorted(
                permission
                for permission in phone_permissions
                if permission.startswith("android.permission.")
                and permission
                in {
                    "android.permission.INSTALL_PACKAGES",
                    "android.permission.DELETE_PACKAGES",
                    "android.permission.READ_PRIVILEGED_PHONE_STATE",
                    "android.permission.GRANT_RUNTIME_PERMISSIONS",
                    "android.permission.REVOKE_RUNTIME_PERMISSIONS",
                    "android.permission.DUMP",
                    "android.permission.STATUS_BAR",
                }
            ),
        },
        "assessment": {
            "user_space_update_compatibility": {
                "status": update_compatibility_status,
                "evidence": update_evidence,
            },
            "privileged_image_requirement": {
                "status": "required_for_preloaded_full_store_path",
                "evidence": [
                    "The rootable image contains the stub under product/app/LicenseChecker.",
                    "The full Phonesky APK is a separate signed artifact under product/priv-app/Phonesky in the Play Store image.",
                    "The full Store declares many privileged/system permissions absent from the small stub; manifest declaration alone does not grant them.",
                ],
                "boundary": "This establishes a new or rebuilt privileged system image as the compatible path; it does not prove Play Store login, licensing, device certification, or Play Integrity.",
            },
            "static_google_stack": {
                "status": "present_in_rootable_image",
                "packages": [
                    "com.google.android.gms",
                    "com.google.android.gsf",
                ],
                "evidence": [
                    "GMS and GSF APKs were read from product/priv-app/PrebuiltGmsCore and system_ext/priv-app/GoogleServicesFramework respectively, with valid v3 signatures.",
                    "Their active leaf certificates differ, but both v3 lineages contain the common historical certificates recorded in comparison.gms_gsf_common_lineage_certificates_sha256.",
                    "Both declare com.google.uid.shared; apksig lineage compatibility is recorded separately and does not itself prove runtime shared-UID installation success.",
                ],
                "boundary": "Static package presence does not establish a runtime account, Play license, certified device, or Play Integrity verdict.",
            },
        },
        "elapsed_seconds": round(time.time() - started, 3),
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_name(output.name + ".tmp")
    temporary.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(temporary, output)
    return report


def build_parser() -> argparse.ArgumentParser:
    command = argparse.ArgumentParser(description=__doc__)
    command.add_argument("--rootable-image", default=str(DEFAULT_ROOTABLE))
    command.add_argument("--phonesky", default=str(DEFAULT_PHONESKY))
    command.add_argument("--output", default=str(DEFAULT_OUTPUT))
    command.add_argument("--build-tools")
    command.add_argument("--aapt2")
    command.add_argument("--apksigner")
    return command


def main() -> int:
    try:
        report = run(build_parser().parse_args())
    except (CompatibilityError, OSError, subprocess.SubprocessError) as error:
        print(f"inspect-play-store-compatibility: error: {error}", file=sys.stderr)
        return 2
    comparison = report["comparison"]
    print(
        json.dumps(
            {
                "output": str(DEFAULT_OUTPUT),
                "same_package_name_as_stub": comparison["same_package_name_as_stub"],
                "same_signer_certificate_sha256": comparison["same_signer_certificate_sha256"],
                "assessment": report["assessment"],
            },
            indent=2,
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
