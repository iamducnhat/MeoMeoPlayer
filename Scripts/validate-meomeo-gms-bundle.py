#!/usr/bin/env python3
"""Validate and stage an operator-provided Google package bundle.

The repository does not contain Google APKs, keys, credentials or MuMu
assets. A Linux build may receive a local bundle with Phonesky, GMS Core and
GSF. This helper checks the fixed package roles, hashes, APK signatures and,
when the AOSP apksig jar is available, v3 signing-lineage compatibility for
the shared UID pair. It then emits the small Soong/product files needed to
install the already-signed APKs in the same product as MeoMeoRoot.
"""

from __future__ import annotations

import argparse
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import tempfile
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any


ROLES = {
    "play_store": {
        "package": "com.android.vending",
        "apk_name": "Phonesky.apk",
        "module": "MeoMeoPlayStore",
        "partition": "product",
    },
    "gms_core": {
        "package": "com.google.android.gms",
        "apk_name": "GmsCore.apk",
        "module": "MeoMeoGmsCore",
        "partition": "product",
    },
    "gsf": {
        "package": "com.google.android.gsf",
        "apk_name": "Gsf.apk",
        "module": "MeoMeoGsf",
        "partition": "system_ext",
    },
}
HEX64 = re.compile(r"^[0-9a-fA-F]{64}$")
# Android permission names are package-style identifiers.  The Google image
# uses both framework permissions (android.permission.*) and a small number of
# signed, package-owned permissions.  Keep the grammar strict while allowing
# those validated non-framework names through the same contract.
PERMISSION = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+$")
PACKAGE_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+$")

# These are the only source XML paths consumed from the external bundle.  The
# preparation script may retain additional provenance XMLs in the bundle, but
# the validator never copies an arbitrary bundle tree into an AOSP product.
# Every entry gets a MeoMeo-owned output name and a fixed partition target.
GMS_XML_SPECS: tuple[dict[str, str], ...] = (
    {
        "source": "image/product/etc/permissions/privapp-permissions-google-p.xml",
        "staged": "meomeoplayer-google/product/etc/permissions/privapp-permissions-meomeoplayer-gms-source.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/privapp-permissions-meomeoplayer-gms-source.xml",
    },
    {
        "source": "image/system_ext/etc/permissions/privapp-permissions-google-se.xml",
        "staged": "meomeoplayer-google/system_ext/etc/permissions/privapp-permissions-meomeoplayer-gsf-source.xml",
        "target": "$(TARGET_COPY_OUT_SYSTEM_EXT)/etc/permissions/privapp-permissions-meomeoplayer-gsf-source.xml",
    },
    {
        "source": "image/product/etc/permissions/split-permissions-google.xml",
        "staged": "meomeoplayer-google/product/etc/permissions/split-permissions-meomeoplayer-gms.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/permissions/split-permissions-meomeoplayer-gms.xml",
    },
    {
        "source": "image/product/etc/sysconfig/google-hiddenapi-package-whitelist.xml",
        "staged": "meomeoplayer-google/product/etc/sysconfig/meomeoplayer-google-hiddenapi.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/meomeoplayer-google-hiddenapi.xml",
    },
    {
        "source": "image/product/etc/sysconfig/google-staged-installer-whitelist.xml",
        "staged": "meomeoplayer-google/product/etc/sysconfig/meomeoplayer-playstore-staged-installer.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/meomeoplayer-playstore-staged-installer.xml",
    },
    {
        "source": "image/product/etc/sysconfig/google.xml",
        "staged": "meomeoplayer-google/product/etc/sysconfig/meomeoplayer-google.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/meomeoplayer-google.xml",
    },
    {
        "source": "image/product/etc/sysconfig/google_build.xml",
        "staged": "meomeoplayer-google/product/etc/sysconfig/meomeoplayer-google-build.xml",
        "target": "$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/meomeoplayer-google-build.xml",
    },
)

CORE_PACKAGES = {spec["package"] for spec in ROLES.values()}
SPLIT_PERMISSION_RULES = {
    "com.google.android.gms.permission.ACTIVITY_RECOGNITION": {
        "targetSdk": "29",
        "new_permissions": {"android.permission.ACTIVITY_RECOGNITION"},
    },
}
GOOGLE_BUILD_FEATURES = {
    "com.google.android.feature.GOOGLE_BUILD",
    "com.google.android.feature.GOOGLE_EXPERIENCE",
    "com.google.android.feature.EXCHANGE_6_2",
}


class BundleError(RuntimeError):
    pass


def fail(message: str) -> "NoReturn":
    raise BundleError(message)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def ensure_relative_target(source: Path, root: Path) -> str:
    """Return a safe internal symlink target for the canonical input hash."""
    target = os.readlink(source)
    if os.path.isabs(target):
        fail(f"Google bundle has an absolute symlink target: {source}")
    resolved_target = (source.parent / target).resolve(strict=False)
    try:
        resolved_target.relative_to(root.resolve(strict=False))
    except ValueError:
        fail(f"Google bundle symlink escapes its source root: {source} -> {target}")
    if not os.path.lexists(resolved_target):
        fail(f"Google bundle symlink target does not exist: {source} -> {target}")
    return target


def external_input_digest(source: Path) -> tuple[str, int, str]:
    """Match package-meomeo-system.py's canonical Google input digest.

    A directory is represented by a sorted JSON inventory of regular files and
    internal relative symlinks. The digest binds the Linux guest provenance to
    the exact operator input later supplied to the managed-system packager;
    the APKs themselves are still copied only into the AOSP staging tree.
    """
    source = source.resolve()
    if source.is_symlink() or not source.exists():
        fail(f"Google bundle must be an existing non-symlink file or directory: {source}")
    if source.is_file():
        return sha256(source), 1, "file"
    if not source.is_dir():
        fail(f"Google bundle is not a regular file or directory: {source}")

    records: list[dict[str, Any]] = []

    def visit(path: Path) -> None:
        if path.is_symlink():
            target = ensure_relative_target(path, source)
            target_data = target.encode("utf-8")
            records.append({
                "path": path.relative_to(source).as_posix(),
                "kind": "symlink",
                "size": len(target_data),
                "sha256": sha256_bytes(target_data),
                "target": target,
            })
            return
        if path.is_dir():
            for child in sorted(path.iterdir(), key=lambda item: item.name):
                visit(child)
            return
        if path.is_file():
            records.append({
                "path": path.relative_to(source).as_posix(),
                "kind": "regular",
                "size": path.stat().st_size,
                "sha256": sha256(path),
            })
            return
        fail(f"Google bundle contains an unsupported special file: {path}")

    visit(source)
    payload = json.dumps(
        sorted(records, key=lambda item: item["path"]),
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return sha256_bytes(payload), len(records), "directory"


def safe_relative_path(raw: Any, field: str) -> Path:
    if not isinstance(raw, str) or not raw or os.path.isabs(raw):
        fail(f"{field} must be a relative path")
    path = Path(raw)
    if any(part in ("", ".", "..") for part in path.parts) or len(path.parts) > 2:
        fail(f"{field} contains an unsafe path")
    return path


def load_contract(bundle: Path) -> dict[str, Any]:
    contract_path = bundle / "bundle.json"
    if not contract_path.is_file() or contract_path.is_symlink():
        fail(f"bundle.json is missing or is a symlink in {bundle}")
    try:
        value = json.loads(contract_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read bundle.json: {error}")
    if not isinstance(value, dict) or value.get("schema") != 1:
        fail("bundle.json must have schema=1")
    if value.get("distribution") != "operator-provided":
        fail("distribution must be operator-provided; repository redistribution is disabled")
    if value.get("signing_lineage_verified") is not True:
        fail("signing_lineage_verified must be true after operator apksig review")
    packages = value.get("packages")
    if not isinstance(packages, dict) or set(packages) != set(ROLES):
        fail("packages must contain exactly play_store, gms_core and gsf roles")
    permissions = value.get("privileged_permissions", {})
    if not isinstance(permissions, dict):
        fail("privileged_permissions must be an object")
    for role, spec in ROLES.items():
        item = packages[role]
        if not isinstance(item, dict):
            fail(f"package role {role} must be an object")
        if item.get("package") != spec["package"]:
            fail(f"{role} must declare package {spec['package']}")
        relative = safe_relative_path(item.get("apk"), f"{role}.apk")
        if not relative.name.lower().endswith(".apk"):
            fail(f"{role}.apk must name an APK")
        digest = item.get("sha256")
        if not isinstance(digest, str) or not HEX64.fullmatch(digest):
            fail(f"{role}.sha256 must be a 64-character hexadecimal digest")
        signer = item.get("signer_cert_sha256")
        if not isinstance(signer, str) or not HEX64.fullmatch(signer):
            fail(f"{role}.signer_cert_sha256 must be declared")
        if role in permissions and not isinstance(permissions[role], list):
            fail(f"privileged_permissions.{role} must be a list")
        for permission in permissions.get(role, []):
            if not isinstance(permission, str) or not PERMISSION.fullmatch(permission):
                fail(f"invalid privileged permission name in {role}: {permission!r}")
    return value


def package_name(aapt2: Path, apk: Path) -> str:
    result = subprocess.run(
        [str(aapt2), "dump", "badging", str(apk)],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        fail(f"aapt2 could not inspect {apk.name}: {result.stderr.strip()}")
    match = re.search(r"^package: name='([^']+)'", result.stdout, re.MULTILINE)
    if not match:
        fail(f"aapt2 returned no package name for {apk.name}")
    return match.group(1)


def verify_apksigner(apksigner: Path, apk: Path, expected_signer: str) -> dict[str, Any]:
    result = subprocess.run(
        [str(apksigner), "verify", "--verbose", "--print-certs", str(apk)],
        check=False,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        fail(f"apksigner rejected {apk.name}: {result.stdout[-800:]} {result.stderr[-800:]}")
    match = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]+)", result.stdout)
    if not match or match.group(1).lower() != expected_signer.lower():
        fail(f"{apk.name} signer digest does not match bundle.json")
    if not re.search(r"Verified using v3 scheme.*: true", result.stdout):
        fail(f"{apk.name} is not verified with APK Signature Scheme v3")
    return {"verified": True, "signer_cert_sha256": match.group(1).lower()}


def resolve_apksigner_jar(
    apksigner: Path,
    explicit: Path | None = None,
) -> tuple[Path, str]:
    """Resolve the apksig JAR using the pinned AOSP launcher layout.

    Android's ``tools/apksig/etc/apksigner`` launcher checks these locations
    in order: a JAR next to the launcher, the SDK ``lib/`` directory, and the
    AOSP host ``../framework/`` directory.  The last location is the one
    produced by a clean AOSP host build (for example
    ``out/host/linux-x86/bin/apksigner`` plus
    ``out/host/linux-x86/framework/apksigner.jar``).  Keep this resolver
    deliberately finite so an unrelated JAR elsewhere on the host cannot be
    silently used for signing-lineage verification.

    ``--apksigner-jar`` is an explicit escape hatch for a staged AOSP output
    tree whose host layout is wrapped by the caller.  The APK signatures are
    still verified by the supplied apksigner launcher, and the Java lineage
    verifier must compile and run against the supplied JAR before the bundle
    can be accepted.
    """
    launcher = apksigner.expanduser().resolve(strict=False)
    if not launcher.is_file():
        fail(f"apksigner launcher is missing or is not a regular file: {apksigner}")

    if explicit is not None:
        jar = explicit.expanduser().resolve(strict=False)
        if not jar.is_file():
            fail(f"explicit apksigner.jar is missing or is not a regular file: {explicit}")
        return jar, "explicit"

    # This is intentionally the same order as AOSP's etc/apksigner launcher
    # at android-16.0.0_r4: co-located, SDK lib/, then AOSP framework/.
    candidates = (
        ("co-located", launcher.parent / "apksigner.jar"),
        ("sdk-lib", launcher.parent / "lib" / "apksigner.jar"),
        ("aosp-framework", launcher.parent.parent / "framework" / "apksigner.jar"),
    )
    for layout, candidate in candidates:
        if candidate.is_file():
            return candidate.resolve(strict=False), layout
    expected = ", ".join(str(candidate) for _, candidate in candidates)
    fail(
        "apksigner.jar is required for signing-lineage verification; checked "
        f"the pinned launcher layouts ({expected}). Pass --apksigner-jar for "
        "the matching AOSP host JAR."
    )


def verify_lineages(
    java: Path,
    javac: Path,
    apksigner: Path,
    source: Path,
    apks: list[Path],
    *,
    apksigner_jar: Path | None = None,
) -> dict[str, Any]:
    jar, jar_resolution = resolve_apksigner_jar(apksigner, apksigner_jar)
    with tempfile.TemporaryDirectory(prefix="meomeo-gms-lineage-") as temporary:
        root = Path(temporary)
        source_copy = root / "InspectApkLineage.java"
        source_copy.write_text(source.read_text(encoding="utf-8"), encoding="utf-8")
        classes = root / "classes"
        classes.mkdir()
        compiled = subprocess.run(
            [str(javac), "-cp", str(jar), "-d", str(classes), str(source_copy)],
            check=False,
            capture_output=True,
            text=True,
        )
        if compiled.returncode != 0:
            fail(f"cannot compile signing-lineage verifier: {compiled.stderr[-1200:]}")
        result = subprocess.run(
            [str(java), "-cp", f"{classes}{os.pathsep}{jar}", "InspectApkLineage"]
            + [str(path) for path in apks],
            check=False,
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            fail(f"signing-lineage verifier failed: {result.stderr[-1200:]}")
        lines = result.stdout.splitlines()
        verified_lines = [line for line in lines if line.startswith("VERIFIED\t")]
        if (len(verified_lines) != len(apks)
                or any("\ttrue\tV3\ttrue" not in line for line in verified_lines)):
            fail("every Google package must have a verified v3 signature")
        # Phonesky commonly has no proof-of-rotation lineage. GMS Core and
        # GSF are the pair that must carry a v3 lineage with the shared-UID
        # capability; requiring a lineage on the Store APK would reject
        # otherwise valid operator bundles.
        current_apk = None
        lineage_by_apk: dict[str, str] = {}
        shared_uid_by_apk: dict[str, bool] = {}
        for line in lines:
            if line.startswith("APK\t"):
                current_apk = line.split("\t", 1)[1]
            elif line.startswith("LINEAGE\t") and current_apk is not None:
                lineage_by_apk[current_apk] = line
            elif line.startswith("CAPABILITY\t") and current_apk is not None:
                fields = line.split("\t")
                if len(fields) > 3 and fields[3] == "true":
                    shared_uid_by_apk[current_apk] = True
        if len(lineage_by_apk) != len(apks):
            fail("the signing-lineage verifier did not report every Google package")
        for apk in apks[1:]:
            if "\tPRESENT\t" not in lineage_by_apk.get(str(apk), ""):
                fail(f"{apk.name} must provide a v3 signing lineage")
            if not shared_uid_by_apk.get(str(apk), False):
                fail(f"{apk.name} signing lineage lacks shared-UID capability")
        pairs = [line for line in lines if line.startswith("PAIR_COMPAT\t")]
        if not any(line.endswith("\ttrue\ttrue") or line.endswith("\ttrue\tfalse")
                   or line.endswith("\tfalse\ttrue") for line in pairs):
            fail("GMS Core and GSF signing lineages are not compatible")
        return {
            "verified": True,
            "tool": str(jar),
            "launcher": str(apksigner.expanduser().resolve(strict=False)),
            "jar_resolution": jar_resolution,
            "pair_compatibility": pairs,
        }


def xml_tag(node: ET.Element, field: str) -> str:
    if not isinstance(node.tag, str) or node.tag != node.tag.rsplit("}", 1)[-1]:
        fail(f"unsupported XML namespace or node in {field}")
    return node.tag


def read_fixed_xml(bundle: Path, relative: str) -> ET.Element:
    """Read one fixed bundle XML with the XML attack surface closed."""
    path = Path(relative)
    if path.is_absolute() or any(part in ("", ".", "..") for part in path.parts):
        fail(f"fixed Google XML path is unsafe: {relative}")
    source = bundle / path
    if source.is_symlink() or not source.is_file() or bundle.resolve() not in source.resolve().parents:
        fail(f"required Google XML is missing or escapes the bundle: {relative}")
    try:
        raw = source.read_bytes()
    except OSError as error:
        fail(f"cannot read Google XML {relative}: {error}")
    upper = raw.upper()
    for marker in (b"<!DOCTYPE", b"<!ENTITY", b"<!["):
        if marker in upper:
            fail(f"DTD/entity markup is not allowed in Google XML: {relative}")
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        fail(f"invalid Google XML {relative}: {error}")
    return root


def assert_xml_attributes(
    node: ET.Element,
    allowed: set[str],
    required: set[str],
    field: str,
) -> dict[str, str]:
    if any(not isinstance(key, str) or "}" in key or ":" in key for key in node.attrib):
        fail(f"namespaced XML attributes are not allowed in {field}")
    attributes = {key.rsplit("}", 1)[-1]: value for key, value in node.attrib.items()}
    if set(attributes) - allowed:
        fail(f"unsupported XML attributes in {field}: {sorted(set(attributes) - allowed)}")
    if required - set(attributes):
        fail(f"missing XML attributes in {field}: {sorted(required - set(attributes))}")
    if any(not isinstance(value, str) or not value.strip() for value in attributes.values()):
        fail(f"empty XML attribute in {field}")
    return attributes


def assert_no_text(node: ET.Element, field: str) -> None:
    if node.text and node.text.strip():
        fail(f"unsupported text content in {field}")


def clone_xml_element(node: ET.Element) -> ET.Element:
    result = ET.Element(xml_tag(node, "filtered XML"), dict(node.attrib))
    for child in list(node):
        result.append(clone_xml_element(child))
    return result


def make_xml_root(source: ET.Element, expected: str, field: str) -> ET.Element:
    if xml_tag(source, field) != expected:
        fail(f"unexpected XML root in {field}: {source.tag!r}")
    assert_xml_attributes(source, set(), set(), field)
    assert_no_text(source, field)
    return ET.Element(expected)


def write_xml(path: Path, root: ET.Element) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        fail(f"refusing to overwrite symlinked generated XML: {path}")
    try:
        ET.indent(root, space="  ")
    except AttributeError:
        # Python 3.8 compatibility for the Linux build host.
        pass
    payload = ET.tostring(root, encoding="unicode")
    path.write_text('<?xml version="1.0" encoding="utf-8"?>\n' + payload + "\n", encoding="utf-8")


def filter_privapp_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "permissions", field)
    for index, package_node in enumerate(list(source)):
        package_field = f"{field}/privapp-permissions[{index}]"
        if xml_tag(package_node, package_field) != "privapp-permissions":
            fail(f"unsupported XML entry in {package_field}")
        attributes = assert_xml_attributes(package_node, {"package"}, {"package"}, package_field)
        package = attributes["package"]
        if not PACKAGE_NAME.fullmatch(package):
            fail(f"invalid package name in {package_field}: {package!r}")
        filtered = ET.Element("privapp-permissions", {"package": package}) if package in CORE_PACKAGES else None
        for permission_index, permission_node in enumerate(list(package_node)):
            permission_field = f"{package_field}/entry[{permission_index}]"
            permission_tag = xml_tag(permission_node, permission_field)
            if permission_tag not in {"permission", "deny-permission"}:
                fail(f"unsupported XML entry in {permission_field}: {permission_tag}")
            permission_attributes = assert_xml_attributes(permission_node, {"name"}, {"name"}, permission_field)
            permission_name = permission_attributes["name"]
            if not PERMISSION.fullmatch(permission_name):
                fail(f"invalid permission name in {permission_field}: {permission_name!r}")
            assert_no_text(permission_node, permission_field)
            if filtered is not None:
                filtered.append(ET.Element(permission_tag, {"name": permission_name}))
        assert_no_text(package_node, package_field)
        if filtered is not None:
            output.append(filtered)
    return output


def filter_split_permissions_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "permissions", field)
    for index, split_node in enumerate(list(source)):
        split_field = f"{field}/split-permission[{index}]"
        if xml_tag(split_node, split_field) != "split-permission":
            fail(f"unsupported XML entry in {split_field}")
        attributes = assert_xml_attributes(split_node, {"name", "targetSdk"}, {"name", "targetSdk"}, split_field)
        rule = SPLIT_PERMISSION_RULES.get(attributes["name"])
        if rule is None or attributes["targetSdk"] != rule["targetSdk"]:
            fail(f"unsupported split-permission rule in {split_field}: {attributes}")
        filtered = ET.Element("split-permission", {"name": attributes["name"], "targetSdk": attributes["targetSdk"]})
        seen: set[str] = set()
        for permission_index, permission_node in enumerate(list(split_node)):
            permission_field = f"{split_field}/new-permission[{permission_index}]"
            if xml_tag(permission_node, permission_field) != "new-permission":
                fail(f"unsupported XML entry in {permission_field}")
            permission_attributes = assert_xml_attributes(permission_node, {"name"}, {"name"}, permission_field)
            permission_name = permission_attributes["name"]
            if not PERMISSION.fullmatch(permission_name) or permission_name not in rule["new_permissions"]:
                fail(f"unsupported new-permission in {permission_field}: {permission_name!r}")
            assert_no_text(permission_node, permission_field)
            filtered.append(ET.Element("new-permission", {"name": permission_name}))
            seen.add(permission_name)
        if seen != rule["new_permissions"]:
            fail(f"split-permission rule is incomplete in {split_field}")
        assert_no_text(split_node, split_field)
        output.append(filtered)
    return output


def filter_hiddenapi_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "config", field)
    for index, node in enumerate(list(source)):
        entry_field = f"{field}/hidden-api-whitelisted-app[{index}]"
        if xml_tag(node, entry_field) != "hidden-api-whitelisted-app":
            fail(f"unsupported XML entry in {entry_field}")
        attributes = assert_xml_attributes(node, {"package"}, {"package"}, entry_field)
        if not PACKAGE_NAME.fullmatch(attributes["package"]):
            fail(f"invalid package name in {entry_field}")
        assert_no_text(node, entry_field)
        if attributes["package"] == ROLES["gsf"]["package"]:
            output.append(ET.Element("hidden-api-whitelisted-app", {"package": attributes["package"]}))
    return output


def filter_staged_installer_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "config", field)
    for index, node in enumerate(list(source)):
        entry_field = f"{field}/whitelisted-staged-installer[{index}]"
        if xml_tag(node, entry_field) != "whitelisted-staged-installer":
            fail(f"unsupported XML entry in {entry_field}")
        attributes = assert_xml_attributes(node, {"package", "isModulesInstaller"}, {"package"}, entry_field)
        if not PACKAGE_NAME.fullmatch(attributes["package"]) or attributes.get("isModulesInstaller", "false") not in {"true", "false"}:
            fail(f"invalid staged-installer declaration in {entry_field}")
        assert_no_text(node, entry_field)
        if attributes["package"] == ROLES["play_store"]["package"] and attributes.get("isModulesInstaller") == "true":
            output.append(ET.Element("whitelisted-staged-installer", dict(attributes)))
    return output


GOOGLE_RUNTIME_ATTRIBUTES: dict[str, tuple[set[str], set[str]]] = {
    "allow-in-power-save": ({"package"}, {"package"}),
    "allow-in-data-usage-save": ({"package"}, {"package"}),
    "allow-unthrottled-location": ({"package"}, {"package"}),
    "allow-ignore-location-settings": ({"package", "attributionTag"}, {"package"}),
    "allow-in-power-save-except-idle": ({"package"}, {"package"}),
    "allow-implicit-broadcast": ({"action"}, {"action"}),
    "bg-restriction-exemption": ({"package"}, {"package"}),
    "app-link": ({"package"}, {"package"}),
    "backup-transport-whitelisted-service": ({"service"}, {"service"}),
    "allow-association": ({"target", "allowed"}, {"target", "allowed"}),
    "app-data-isolation-whitelisted-app": ({"package"}, {"package"}),
    "rollback-whitelisted-app": ({"package"}, {"package"}),
    "update-ownership": ({"package", "installer"}, {"package", "installer"}),
    "automatic-rollback-denylisted-app": ({"package"}, {"package"}),
}

# These are the five implicit broadcasts observed in the pinned Google Play
# image's product/etc/sysconfig/google.xml.  They have no package/target
# attribute, so they need an explicit, fixed allowlist instead of the normal
# core-package inclusion rule below.
GOOGLE_IMPLICIT_BROADCAST_ACTIONS = {
    "com.google.android.checkin.CHECKIN_COMPLETE",
    "com.google.gservices.intent.action.GSERVICES_CHANGED",
    "com.google.gservices.intent.action.GSERVICES_OVERRIDE",
    "com.google.android.c2dm.intent.RECEIVE",
    "com.google.android.onetimeinitializer.ONE_TIME_INITIALIZED",
}


def filter_google_runtime_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "config", field)
    for index, node in enumerate(list(source)):
        entry_field = f"{field}/entry[{index}]"
        tag = xml_tag(node, entry_field)
        if tag not in GOOGLE_RUNTIME_ATTRIBUTES:
            fail(f"unsupported XML entry in {entry_field}: {tag}")
        allowed, required = GOOGLE_RUNTIME_ATTRIBUTES[tag]
        attributes = assert_xml_attributes(node, allowed, required, entry_field)
        for key in ("package", "target", "allowed"):
            if key in attributes and not PACKAGE_NAME.fullmatch(attributes[key]):
                fail(f"invalid package value in {entry_field}: {attributes[key]!r}")
        if "service" in attributes:
            service_package = attributes["service"].split("/", 1)[0]
            if not PACKAGE_NAME.fullmatch(service_package):
                fail(f"invalid service package in {entry_field}: {attributes['service']!r}")
        assert_no_text(node, entry_field)
        include = (
            attributes.get("package") in CORE_PACKAGES
            or attributes.get("target") in CORE_PACKAGES
            or attributes.get("allowed") in CORE_PACKAGES
            or attributes.get("service", "").split("/", 1)[0] == ROLES["gms_core"]["package"]
            or (
                tag == "allow-implicit-broadcast"
                and attributes.get("action") in GOOGLE_IMPLICIT_BROADCAST_ACTIONS
            )
        )
        if include:
            output.append(ET.Element(tag, dict(attributes)))
    return output


def filter_google_build_xml(source: ET.Element, field: str) -> ET.Element:
    output = make_xml_root(source, "config", field)
    seen: set[str] = set()
    for index, node in enumerate(list(source)):
        entry_field = f"{field}/feature[{index}]"
        if xml_tag(node, entry_field) != "feature":
            fail(f"unsupported XML entry in {entry_field}")
        attributes = assert_xml_attributes(node, {"name"}, {"name"}, entry_field)
        if attributes["name"] not in GOOGLE_BUILD_FEATURES:
            fail(f"unsupported Google build feature in {entry_field}: {attributes['name']!r}")
        assert_no_text(node, entry_field)
        output.append(ET.Element("feature", {"name": attributes["name"]}))
        seen.add(attributes["name"])
    if seen != GOOGLE_BUILD_FEATURES:
        fail(f"Google build feature set is incomplete: {sorted(seen)}")
    return output


def stage_google_xml(bundle: Path, output: Path) -> dict[str, Any]:
    """Filter the fixed Google XML allowlist and emit a namespaced make include."""
    staged: list[dict[str, str]] = []
    for spec in GMS_XML_SPECS:
        source = read_fixed_xml(bundle, spec["source"])
        filename = Path(spec["source"]).name
        field = f"bundle/{spec['source']}"
        if filename in {"privapp-permissions-google-p.xml", "privapp-permissions-google-se.xml"}:
            filtered = filter_privapp_xml(source, field)
        elif filename == "split-permissions-google.xml":
            filtered = filter_split_permissions_xml(source, field)
        elif filename == "google-hiddenapi-package-whitelist.xml":
            filtered = filter_hiddenapi_xml(source, field)
        elif filename == "google-staged-installer-whitelist.xml":
            filtered = filter_staged_installer_xml(source, field)
        elif filename == "google.xml":
            filtered = filter_google_runtime_xml(source, field)
        elif filename == "google_build.xml":
            filtered = filter_google_build_xml(source, field)
        else:
            fail(f"unlisted Google XML source: {filename}")
        relative_staged = Path(spec["staged"])
        if relative_staged.is_absolute() or any(part in ("", ".", "..") for part in relative_staged.parts):
            fail(f"generated Google XML path is unsafe: {spec['staged']}")
        destination = output / relative_staged
        write_xml(destination, filtered)
        staged.append({"source": spec["source"], "staged": spec["staged"], "target": spec["target"]})

    make_lines = [
        "# Generated by validate-meomeo-gms-bundle.py; include from the MeoMeo product only.",
        "# All source paths and partition targets are fixed and filtered to the core Google roles.",
        "MEOMEOPLAYER_GMS_COPY_FILES := \\",
    ]
    for index, item in enumerate(staged):
        suffix = (" " + chr(92)) if index + 1 < len(staged) else ""
        make_lines.append(f"    $(MEOMEO_DEVICE_PATH)/gms/{item['staged']}:{item['target']}{suffix}")
    make_lines.extend(["", "PRODUCT_COPY_FILES += $(MEOMEOPLAYER_GMS_COPY_FILES)", ""])
    make_path = output / "gms-copy-files.mk"
    make_path.write_text("\n".join(make_lines), encoding="utf-8")
    return {"make_include": "gms-copy-files.mk", "files": staged}


def write_staged(
    bundle: Path,
    contract: dict[str, Any],
    output: Path,
    *,
    signing_lineage_verified: bool,
) -> dict[str, Any]:
    if output.exists():
        if output.is_symlink() or not output.is_dir():
            fail(f"staging path is not a directory: {output}")
        for child in output.iterdir():
            if child.is_dir() and not child.is_symlink():
                shutil.rmtree(child)
            else:
                child.unlink()
    else:
        output.mkdir(parents=True)
    for role, spec in ROLES.items():
        item = contract["packages"][role]
        source = (bundle / safe_relative_path(item["apk"], f"{role}.apk")).resolve()
        if not source.is_file() or source.is_symlink() or bundle.resolve() not in source.parents:
            fail(f"{role} APK escapes the bundle or is missing: {source}")
        if sha256(source) != item["sha256"].lower():
            fail(f"{role} APK SHA-256 does not match bundle.json")
        try:
            with zipfile.ZipFile(source) as archive:
                if "AndroidManifest.xml" not in archive.namelist():
                    fail(f"{role} is not an Android APK (missing AndroidManifest.xml)")
        except zipfile.BadZipFile as error:
            fail(f"{role} is not a valid APK zip: {error}")
        shutil.copyfile(source, output / spec["apk_name"])

    (output / "Android.bp").write_text(
        """// Generated by validate-meomeo-gms-bundle.py from an external signed bundle.
android_app_import {
    name: "MeoMeoPlayStore",
    apk: "Phonesky.apk",
    privileged: true,
    product_specific: true,
    presigned: true,
    preprocessed: true,
    enforce_uses_libs: false,
    dex_preopt: { enabled: false },
}
android_app_import {
    name: "MeoMeoGmsCore",
    apk: "GmsCore.apk",
    privileged: true,
    product_specific: true,
    presigned: true,
    preprocessed: true,
    enforce_uses_libs: false,
    dex_preopt: { enabled: false },
}
android_app_import {
    name: "MeoMeoGsf",
    apk: "Gsf.apk",
    privileged: true,
    system_ext_specific: true,
    presigned: true,
    preprocessed: true,
    enforce_uses_libs: false,
    dex_preopt: { enabled: false },
}
""",
        encoding="utf-8",
    )
    product_permissions = {"play_store": contract.get("privileged_permissions", {}).get("play_store", []),
                           "gms_core": contract.get("privileged_permissions", {}).get("gms_core", [])}
    system_permissions = {"gsf": contract.get("privileged_permissions", {}).get("gsf", [])}

    def permissions_xml(values: dict[str, list[str]]) -> str:
        lines = ["<?xml version=\"1.0\" encoding=\"utf-8\"?>", "<permissions>"]
        for role, permissions in values.items():
            lines.append(f"  <privapp-permissions package=\"{ROLES[role]['package']}\">")
            for permission in sorted(set(permissions)):
                lines.append(f"    <permission name=\"{html.escape(permission, quote=True)}\" />")
            lines.append("  </privapp-permissions>")
        lines.append("</permissions>\n")
        return "\n".join(lines)

    (output / "product-privapp-permissions.xml").write_text(
        permissions_xml(product_permissions), encoding="utf-8"
    )
    (output / "system-ext-privapp-permissions.xml").write_text(
        permissions_xml(system_permissions), encoding="utf-8"
    )
    google_config = stage_google_xml(bundle, output)
    return {
        "schema": 1,
        "distribution": "operator-provided",
        "packages": {
            role: {
                "package": ROLES[role]["package"],
                "apk": ROLES[role]["apk_name"],
                "sha256": contract["packages"][role]["sha256"].lower(),
                "partition": ROLES[role]["partition"],
            }
            for role in ROLES
        },
        "signing_lineage_verified": signing_lineage_verified,
        "google_config": google_config,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--aapt2", type=Path)
    parser.add_argument("--apksigner", type=Path)
    parser.add_argument(
        "--apksigner-jar",
        type=Path,
        help="matching apksig JAR; required when the AOSP launcher is in out/host/*/bin",
    )
    parser.add_argument("--java", type=Path)
    parser.add_argument("--javac", type=Path)
    parser.add_argument("--lineage-source", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument(
        "--prepare-only",
        action="store_true",
        help="stage files before AOSP apksig tools are available; report stays unverified",
    )
    args = parser.parse_args()
    try:
        bundle = args.bundle.expanduser().resolve()
        output = args.output.expanduser().resolve()
        if not bundle.is_dir() or bundle.is_symlink():
            fail(f"bundle directory is missing or is a symlink: {bundle}")
        contract = load_contract(bundle)
        for role, spec in ROLES.items():
            apk = (bundle / safe_relative_path(contract["packages"][role]["apk"], f"{role}.apk")).resolve()
            if not apk.is_file() or apk.is_symlink() or bundle not in apk.parents:
                fail(f"missing or escaping APK for role {role}: {apk}")
            if args.aapt2:
                if package_name(args.aapt2, apk) != spec["package"]:
                    fail(f"{role} APK package does not match {spec['package']}")
            if args.apksigner:
                verify_apksigner(args.apksigner, apk, contract["packages"][role]["signer_cert_sha256"])
        lineage_report: dict[str, Any] = {"verified": False, "reason": "apksig tools not supplied"}
        lineage_arguments = (args.java, args.javac, args.apksigner, args.apksigner_jar, args.lineage_source)
        if args.prepare_only and any(lineage_arguments):
            fail("--prepare-only cannot be combined with signing verification tools")
        if not args.prepare_only and not all((args.java, args.javac, args.apksigner, args.lineage_source)):
            fail("java, javac, apksigner and lineage-source are required unless --prepare-only is used")
        if any(lineage_arguments):
            if not all((args.java, args.javac, args.apksigner, args.lineage_source)):
                fail("java, javac, apksigner and lineage-source must be supplied together")
            lineage_report = verify_lineages(
                args.java,
                args.javac,
                args.apksigner,
                args.lineage_source,
                [(bundle / safe_relative_path(contract["packages"][role]["apk"], role)).resolve() for role in ROLES],
                apksigner_jar=args.apksigner_jar,
            )
        report = write_staged(
            bundle,
            contract,
            output,
            signing_lineage_verified=bool(lineage_report.get("verified")),
        )
        source_digest, entry_count, source_kind = external_input_digest(bundle)
        report.update({
            "source_name": bundle.name,
            "source_kind": source_kind,
            "source_sha256": source_digest,
            "entry_count": entry_count,
        })
        report["lineage"] = lineage_report
        if args.report:
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(report, sort_keys=True))
        return 0
    except BundleError as error:
        print(f"validate-meomeo-gms-bundle: error: {error}", file=os.sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
