#!/usr/bin/env python3
"""Generate a source-bound inventory and presentation policy for system apps.

The package list is a saved, read-only ``pm list packages -f`` capture.  This
tool deliberately does not infer activities from an APK path.  It records
what was installed, joins it with the product's existing lightweight policy,
and describes the separate Home rule that hides selected launcher entries by
default.  The Home switch can reveal an installed launcher entry; it cannot
make a removed, provider-only, or absent package appear.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
from typing import Any


SCHEMA = "meomeo.system-app-inventory.v1"
REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_POLICY = (
    REPO_ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/lightweight-policy.json"
)
HOME_SOURCE = (
    REPO_ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java"
)
PRODUCT_BP = REPO_ROOT / "GuestOS/device/meomeo/meomeo_arm64/Android.bp"

SOURCE_IMPLEMENTED_SURFACES: dict[str, dict[str, str]] = {
    "com.android.deskclock": {
        "surface": "DeskClock",
        "coverage": "resource_overlay",
    },
    "com.android.documentsui": {
        "surface": "Files",
        "coverage": "resource_overlay",
    },
    "dev.meomeoplayer.home": {
        "surface": "Home",
        "coverage": "product_owned_native_app",
    },
    "dev.meomeoplayer.browser": {
        "surface": "Browser",
        "coverage": "product_owned_native_app",
    },
    "dev.meomeoplayer.root": {
        "surface": "RootManager",
        "coverage": "product_owned_native_app",
    },
}

UNTOUCHED_USER_SURFACES: dict[str, str] = {
    "com.android.settings": "Settings",
    "com.android.dialer": "Dialer",
    "com.android.messaging": "Messaging",
    "com.android.quicksearchbox": "Quick Search Box",
    "com.android.photopicker": "Photo picker",
    "com.android.dreams.phototable": "PhotoTable dream",
    "com.android.wallpaper": "Wallpaper and theme picker",
    "com.android.wallpaper.livepicker": "Live wallpaper picker",
    "com.android.wallpapercropper": "Wallpaper cropper",
    "com.android.soundpicker": "Sound picker",
    "com.android.htmlviewer": "HTML viewer",
    "com.android.traceur": "System tracing",
}

PROTECTED_PROVIDER_PACKAGES = frozenset(
    {
        "com.android.providers.calendar",
        "com.android.providers.contacts",
        "com.android.providers.contactkeys",
        "com.android.providers.downloads",
        "com.android.providers.downloads.ui",
        "com.android.providers.media",
        "com.android.providers.media.module",
        "com.android.externalstorage",
        "com.android.providers.settings",
        "com.android.providers.telephony",
        "com.android.providers.blockednumber",
        "com.android.providers.userdictionary",
        "com.android.providers.partnerbookmarks",
    }
)

GOOGLE_RUNTIME_PACKAGES = frozenset(
    {"com.android.vending", "com.google.android.gms", "com.google.android.gsf"}
)

PINNED_PRODUCT_TOOLS = frozenset(
    {
        "com.android.documentsui",
        "com.android.settings",
        "dev.meomeoplayer.root",
        "com.android.vending",
    }
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_packages(path: Path) -> list[dict[str, str]]:
    """Parse ``pm list packages -f`` output and reject ambiguous rows."""

    rows: list[dict[str, str]] = []
    seen: set[str] = set()
    for line_number, raw_line in enumerate(
        path.read_text(encoding="utf-8", errors="replace").splitlines(), 1
    ):
        line = raw_line.strip()
        if not line:
            continue
        if not line.startswith("package:") or "=" not in line:
            raise ValueError(f"invalid package row at line {line_number}")
        apk_path, package = line[len("package:") :].rsplit("=", 1)
        if not apk_path.startswith("/") or not package:
            raise ValueError(f"invalid package row at line {line_number}")
        if package in seen:
            raise ValueError(f"duplicate package {package!r} at line {line_number}")
        seen.add(package)
        rows.append({"package": package, "apk_path": apk_path})
    if not rows:
        raise ValueError("package inventory is empty")
    return rows


def partition_for(apk_path: str) -> str:
    parts = apk_path.split("/")
    return parts[1] if len(parts) > 1 and parts[1] else "unknown"


def is_overlay(apk_path: str) -> bool:
    return "/overlay/" in apk_path


def parse_home_hidden_packages(path: Path = HOME_SOURCE) -> frozenset[str]:
    """Read the Home source's single default-hidden package policy."""

    source = path.read_text(encoding="utf-8")
    constants = dict(
        re.findall(
            r"(?:private\s+)?static\s+final\s+String\s+(\w+)\s*=\s*\"([^\"]+)\";",
            source,
        )
    )
    packages = set()
    for expression in re.findall(r"DEFAULT_HIDDEN_PACKAGES\.add\(([^)]+)\);", source):
        expression = expression.strip()
        literal = re.fullmatch(r'"([^"]+)"', expression)
        if literal:
            packages.add(literal.group(1))
        elif expression in constants:
            packages.add(constants[expression])
        else:
            raise ValueError(
                f"unsupported DEFAULT_HIDDEN_PACKAGES expression {expression!r}"
            )
    packages = frozenset(packages)
    if not packages:
        raise ValueError(f"no DEFAULT_HIDDEN_PACKAGES entries found in {path}")
    return packages


def package_role(package: str, apk_path: str) -> str:
    if package in SOURCE_IMPLEMENTED_SURFACES:
        return "source_implemented_surface_runtime_unverified"
    if package in UNTOUCHED_USER_SURFACES:
        return "installed_untouched_user_surface"
    if package in PROTECTED_PROVIDER_PACKAGES or ".providers." in package:
        return "protected_provider_or_storage"
    if package in GOOGLE_RUNTIME_PACKAGES:
        return "google_runtime"
    if package == "dev.meomeoplayer.lightweight.overrides":
        return "unexpected_policy_module_artifact"
    if is_overlay(apk_path):
        return "overlay_or_device_configuration"
    if apk_path.startswith("/apex/"):
        return "apex_runtime_component"
    if package in {"android", "android.ext.shared", "android.ext.services"}:
        return "framework_runtime"
    return "protected_runtime_component"


def home_visibility_policy(package: str, hidden_packages: frozenset[str]) -> str:
    if package in PINNED_PRODUCT_TOOLS:
        return "pinned_product_tool"
    if package in hidden_packages:
        return "hidden_by_default_if_launcher_resolved"
    if package == "dev.meomeoplayer.home":
        return "home_owner"
    return "not_determined_from_package_list"


def source_binding(path: Path, label: str) -> dict[str, Any]:
    return {
        "path": label,
        "sha256": sha256(path),
        "bytes": path.stat().st_size,
    }


def load_policy(path: Path) -> dict[str, Any]:
    policy = json.loads(path.read_text(encoding="utf-8"))
    if policy.get("schema") != "meomeoplayer.guest.lightweight-policy.v1":
        raise ValueError("unexpected lightweight policy schema")
    if not isinstance(policy.get("safe_disable_user"), list):
        raise ValueError("lightweight policy has no safe_disable_user list")
    if not isinstance(policy.get("core_keep"), list):
        raise ValueError("lightweight policy has no core_keep list")
    return policy


def build_artifact(
    inventory_path: Path,
    policy_path: Path = DEFAULT_POLICY,
    *,
    inventory_label: str | None = None,
) -> dict[str, Any]:
    rows = parse_packages(inventory_path)
    policy = load_policy(policy_path)
    hidden_packages = parse_home_hidden_packages()
    installed = {row["package"] for row in rows}
    inventory_label = inventory_label or str(inventory_path)

    observed = []
    for row in sorted(rows, key=lambda value: value["package"]):
        package = row["package"]
        observed.append(
            {
                "package": package,
                "apk_path": row["apk_path"],
                "partition": partition_for(row["apk_path"]),
                "role": package_role(package, row["apk_path"]),
                "home_visibility_policy": home_visibility_policy(package, hidden_packages),
            }
        )

    safe_disable = []
    for entry in policy["safe_disable_user"]:
        names = entry.get("package_names")
        if not isinstance(names, list) or len(names) != 1:
            raise ValueError("safe_disable_user entries must have one package name")
        package = names[0]
        safe_disable.append(
            {
                "package": package,
                "build_module": entry.get("build_modules", [None])[0],
                "installed_in_snapshot": package in installed,
                "decision": (
                    "build_override_candidate_only"
                    if package in installed
                    else "not_observed_in_snapshot"
                ),
                "protected_dependencies": entry.get("protected_dependencies", []),
            }
        )

    core_keep = []
    for entry in policy["core_keep"]:
        packages = entry.get("package_names", [])
        for package in packages:
            core_keep.append(
                {
                    "package": package,
                    "installed_in_snapshot": package in installed,
                    "kind": entry.get("kind"),
                }
            )

    observed_source_implemented = sorted(
        package for package in installed if package in SOURCE_IMPLEMENTED_SURFACES
    )
    expected_source_implemented_not_observed = sorted(
        package for package in SOURCE_IMPLEMENTED_SURFACES if package not in installed
    )
    untouched_surfaces = sorted(
        package for package in installed if package in UNTOUCHED_USER_SURFACES
    )

    unexpected_policy_artifact = None
    if "dev.meomeoplayer.lightweight.overrides" in installed:
        unexpected_policy_artifact = {
            "package": "dev.meomeoplayer.lightweight.overrides",
            "apk_path": next(
                row["apk_path"]
                for row in rows
                if row["package"] == "dev.meomeoplayer.lightweight.overrides"
            ),
            "source_declares_installable": False,
            "source_contract": "GuestOS/device/meomeo/meomeo_arm64/Android.bp",
            "interpretation": (
                "The snapshot contains an APK for a module currently declared "
                "installable:false; this is a stale or source/image mismatch, "
                "not evidence that the module may be removed at runtime."
            ),
        }

    return {
        "schema": SCHEMA,
        "status": "readonly_snapshot_source_bound_runtime_unverified",
        "snapshot": {
            "inventory": source_binding(inventory_path, inventory_label),
            "package_count": len(observed),
            "unique_package_count": len({item["package"] for item in observed}),
        },
        "source_bindings": {
            "lightweight_policy": source_binding(
                policy_path, "GuestOS/device/meomeo/meomeo_arm64/lightweight-policy.json"
            ),
            "home_policy_source": source_binding(
                HOME_SOURCE,
                "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/MainActivity.java",
            ),
            "product_module_source": source_binding(
                PRODUCT_BP, "GuestOS/device/meomeo/meomeo_arm64/Android.bp"
            ),
        },
        "home_contract": {
            "default_hidden_packages": sorted(hidden_packages),
            "pinned_product_tools": sorted(PINNED_PRODUCT_TOOLS),
            "show_system_apps_scope": (
                "Reveal installed launcher-resolved entries hidden by the default "
                "grid policy; do not synthesize absent packages or provider rows."
            ),
            "search_scope": "Home's search/filter may include all installed launcher entries.",
        },
        "modernization": {
            "source_implemented_packages": observed_source_implemented,
            "source_expected_product_surfaces_not_observed": expected_source_implemented_not_observed,
            "runtime_verified_packages": [],
            "runtime_verification": {
                "status": "not_verified",
                "evidence": [],
            },
            "untouched_installed_user_surfaces": untouched_surfaces,
            "notes": [
                "DeskClock and DocumentsUI source overlays are recorded as implemented in the checkout; this saved package snapshot does not prove their runtime appearance.",
                "Home and RootManager are product-owned native app surfaces; this saved package snapshot does not prove the current source revision is installed.",
                "Browser source/product registration exists, but dev.meomeoplayer.browser is absent from this saved package snapshot.",
                "Calendar and Contacts UI packages are absent; their providers are installed and remain protected.",
                "No Gallery UI package is observed; PhotoPicker and the PhotoTable dream are separate packages.",
                "Runtime labels remain pending a fresh package list and screenshot/behavior evidence from the matching image.",
            ],
        },
        "lightweight_policy": {
            "safe_disable_user": safe_disable,
            "core_keep": core_keep,
            "rule": (
                "Build-time override candidates are separate from Home visibility. "
                "Do not remove providers or claim that Show system apps can restore "
                "a package absent from the image."
            ),
        },
        "unexpected_snapshot_findings": {
            "non_installable_override_artifact": unexpected_policy_artifact,
        },
        "observed_packages": observed,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--policy", type=Path, default=DEFAULT_POLICY)
    parser.add_argument(
        "--inventory-label",
        default=None,
        help="stable evidence label to store instead of the local input path",
    )
    args = parser.parse_args()
    artifact = build_artifact(
        args.input,
        args.policy,
        inventory_label=args.inventory_label,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(artifact, ensure_ascii=False, indent=2, sort_keys=False) + "\n",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
