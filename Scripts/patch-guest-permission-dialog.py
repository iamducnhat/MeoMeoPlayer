#!/usr/bin/env python3
"""Apply the bounded Android 16 expressive permission-button resource fix.

Android 16's expressive permission dialog uses a fixed 40dp grant-button
height.  At a large display density and font scale that height clips the
foreground action label (for example ``WHILE USING THE APP``).  This helper
changes only the shared resource style used by those native permission
buttons.  It does not replace the dialog, its IDs, SecureButton behavior, or
the native scroll container.

The helper is deliberately fail-closed.  It accepts the exact pinned
PermissionController resource from Android 16 r4 or the exact bytes produced
by this helper.  A source edit, symlink, wrong Permission module revision,
partial application, or concurrent edit is rejected before writing.  The
resource is edited as text after XML validation so AOSP formatting and all
unrelated styles remain byte-for-byte unchanged.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET


AOSP_TAG = "android-16.0.0_r4"
UPSTREAM_REF = "refs/tags/android-16.0.0_r4"
UPSTREAM_BASE_URL = (
    "https://android.googlesource.com/platform/packages/modules/Permission/+"
)
MODULE_RELATIVE = Path("packages/modules/Permission")
MODULE_REVISION = "e86c3ce11c473fe33c644296363a9d72069f40a3"
STYLES_RELATIVE = (
    MODULE_RELATIVE / "PermissionController/res/values-v36/styles.xml"
)
STYLES_BASE_SHA256 = "67017998a6f87b2053998b445c04302d2d8b3b667bfdcbdc14c6282a5f67b84a"
STYLES_PATCHED_SHA256 = "89ca0d8a7d20d795a8b7cab515f46542a89e87f6c2c8b409aa0b0eb05a01050c"
STYLES_SOURCE_URL = (
    f"{UPSTREAM_BASE_URL}/{UPSTREAM_REF}/PermissionController/res/values-v36/styles.xml"
)
PATCH_MARKER = "meomeoplayer-guest-permission-dialog-patch.v1"
PATCH_RECEIPT_FILENAME = "meomeoplayer-permission-dialog-patch.json"
STYLE_NAME = "PermissionGrantButtonExpressive"
STYLE_PARENT = "@android:style/Widget.DeviceDefault.Button.Borderless.Colored"


class PatchError(RuntimeError):
    """Raised for an unsafe, unpinned, or partially applied source tree."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def require_regular(path: Path, label: str) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{label} is missing or is not a regular file: {path}")
    try:
        return path.read_bytes()
    except OSError as error:
        raise PatchError(f"cannot read {label}: {error}") from error


def require_aosp_root(aosp_root: Path) -> None:
    if not aosp_root.is_absolute() or aosp_root == Path("/"):
        raise PatchError("--aosp-root must be a non-root absolute path")
    if aosp_root.is_symlink() or not aosp_root.is_dir():
        raise PatchError(f"AOSP root is missing or is a symlink: {aosp_root}")


def module_revision(aosp_root: Path) -> str:
    module_root = aosp_root / MODULE_RELATIVE
    if module_root.is_symlink() or not module_root.is_dir():
        raise PatchError(f"Permission module is missing or is a symlink: {module_root}")
    try:
        result = subprocess.run(
            ["git", "-C", str(module_root), "rev-parse", "HEAD"],
            check=False,
            capture_output=True,
            text=True,
        )
    except OSError as error:
        raise PatchError(f"could not inspect Permission module revision: {error}") from error
    if result.returncode != 0:
        detail = result.stderr.strip() or "git rev-parse failed"
        raise PatchError(f"could not inspect Permission module revision: {detail}")
    revision = result.stdout.strip()
    if revision != MODULE_REVISION:
        raise PatchError(
            "Permission module revision is not the pinned Android 16 r4 revision: "
            f"{revision or '<empty>'} != {MODULE_REVISION}"
        )
    return revision


def style_block(raw: bytes) -> tuple[int, int, str]:
    """Return the byte span and text of the one shared grant-button style."""
    text = raw.decode("utf-8")
    marker = f'<style name="{STYLE_NAME}"'
    starts = [index for index in range(len(text)) if text.startswith(marker, index)]
    if len(starts) != 1:
        raise PatchError(f"styles.xml must contain exactly one {STYLE_NAME} style")
    start = starts[0]
    end_marker = "    </style>\n"
    end = text.find(end_marker, start)
    if end < 0:
        raise PatchError(f"{STYLE_NAME} style has no stable closing element")
    end += len(end_marker)
    block = text[start:end]
    if block.count('<style name="') != 1:
        raise PatchError(f"{STYLE_NAME} style contains a nested or malformed style")
    return start, end, block


def validate_source_xml(raw: bytes, label: str) -> str:
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as error:
        raise PatchError(f"{label} is not valid XML: {error}") from error
    if root.tag != "resources":
        raise PatchError(f"{label} has unexpected root element: {root.tag!r}")
    styles = [node for node in root.findall("style") if node.get("name") == STYLE_NAME]
    if len(styles) != 1:
        raise PatchError(f"{label} must contain exactly one {STYLE_NAME} style")
    style = styles[0]
    if style.get("parent") != STYLE_PARENT:
        raise PatchError(
            f"{STYLE_NAME} parent changed unexpectedly: {style.get('parent')!r}"
        )
    names = [node.get("name") for node in style.findall("item")]
    if any(name is None for name in names) or len(names) != len(set(names)):
        raise PatchError(f"{STYLE_NAME} contains duplicate or nameless item entries")
    return style.get("parent", "")


def expected_patched(raw: bytes) -> bytes:
    """Build exact patched bytes from the validated upstream style block."""
    validate_source_xml(raw, "pinned PermissionController styles.xml")
    start, end, block = style_block(raw)
    replacements = (
        (
            '        <item name="android:layout_height">'
            "@dimen/settingslib_expressive_space_medium3</item>",
            '        <item name="android:layout_height">wrap_content</item>\n'
            '        <item name="android:minHeight">'
            "@dimen/settingslib_expressive_space_medium4</item>",
        ),
        (
            '        <item name="android:layout_marginBottom">'
            "@dimen/settingslib_expressive_space_extrasmall6</item>\n",
            '        <item name="android:layout_marginBottom">'
            "@dimen/settingslib_expressive_space_extrasmall6</item>\n"
            '        <item name="android:paddingTop">8dp</item>\n'
            '        <item name="android:paddingBottom">8dp</item>\n',
        ),
        (
            '        <item name="android:paddingRight">8dp</item>\n',
            '        <item name="android:paddingRight">8dp</item>\n'
            '        <item name="android:gravity">center</item>\n',
        ),
        (
            '        <item name="android:background">'
            "@drawable/settingslib_expressive_button_background_filled</item>\n",
            '        <item name="android:background">'
            "@drawable/settingslib_expressive_button_background_filled</item>\n"
            '        <item name="android:textAppearance">'
            "@style/TextAppearance.SettingsLib.LabelLarge</item>\n",
        ),
        (
            '        <item name="android:textColor">'
            "@color/settingslib_materialColorOnPrimary</item>\n",
            '        <item name="android:textColor">'
            "@color/settingslib_materialColorOnPrimary</item>\n"
            '        <item name="android:textAllCaps">false</item>\n',
        ),
    )
    patched_block = block
    for old, new in replacements:
        if patched_block.count(old) != 1:
            raise PatchError(
                "PermissionGrantButtonExpressive no longer matches the pinned "
                f"Android 16 r4 resource token: {old!r}"
            )
        patched_block = patched_block.replace(old, new, 1)
    patched = raw[:start] + patched_block.encode("utf-8") + raw[end:]
    validate_patched_xml(patched)
    if sha256_bytes(patched) != STYLES_PATCHED_SHA256:
        raise PatchError(
            "constructed PermissionController resource does not match the pinned "
            f"patched hash: {sha256_bytes(patched)}"
        )
    return patched


def validate_patched_xml(raw: bytes) -> None:
    validate_source_xml(raw, "patched PermissionController styles.xml")
    _, _, block = style_block(raw)
    expected = {
        "android:layout_height": "wrap_content",
        "android:minHeight": "@dimen/settingslib_expressive_space_medium4",
        "android:paddingTop": "8dp",
        "android:paddingBottom": "8dp",
        "android:gravity": "center",
        "android:textAppearance": "@style/TextAppearance.SettingsLib.LabelLarge",
        "android:textAllCaps": "false",
    }
    for name, value in expected.items():
        token = f'<item name="{name}">{value}</item>'
        if block.count(token) != 1:
            raise PatchError(f"patched {STYLE_NAME} is missing exact {token}")


def atomic_write(path: Path, data: bytes) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise PatchError(f"refusing to write a non-regular resource path: {path}")
    with tempfile.NamedTemporaryFile(
        mode="wb", dir=path.parent, prefix=f".{path.name}.meomeo-", delete=False
    ) as stream:
        temporary = Path(stream.name)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, path)


def patch_tree(aosp_root: Path) -> dict[str, object]:
    require_aosp_root(aosp_root)
    revision = module_revision(aosp_root)
    path = aosp_root / STYLES_RELATIVE
    current = require_regular(path, "PermissionController expressive styles")
    current_sha = sha256_bytes(current)
    if current_sha == STYLES_BASE_SHA256:
        state = "base"
        patched = expected_patched(current)
    elif current_sha == STYLES_PATCHED_SHA256:
        state = "patched"
        validate_patched_xml(current)
        patched = current
    else:
        raise PatchError(
            "PermissionController styles.xml differs from both the pinned Android 16 r4 "
            f"bytes and the exact MeoMeo patch; refusing modified content (sha256={current_sha})"
        )

    # Re-read immediately before the only write, so a concurrent source edit
    # cannot be silently overwritten after the content guard.
    current_now = require_regular(path, "PermissionController expressive styles")
    if sha256_bytes(current_now) != current_sha:
        raise PatchError("PermissionController styles.xml changed during the content guard")
    if state == "base":
        atomic_write(path, patched)
    final = require_regular(path, "patched PermissionController expressive styles")
    final_sha = sha256_bytes(final)
    if final_sha != STYLES_PATCHED_SHA256:
        raise PatchError(f"patched PermissionController styles hash mismatch: {final_sha}")
    validate_patched_xml(final)
    return {
        "schema": PATCH_MARKER,
        "status": "applied" if state == "base" else "already_applied",
        "aosp_tag": AOSP_TAG,
        "upstream_ref": UPSTREAM_REF,
        "module": str(MODULE_RELATIVE),
        "module_revision": revision,
        "source": {
            "path": str(STYLES_RELATIVE),
            "url": STYLES_SOURCE_URL,
            "original_sha256": STYLES_BASE_SHA256,
            "patched_sha256": STYLES_PATCHED_SHA256,
            "observed_before_sha256": current_sha,
            "state": "applied" if state == "base" else "already_applied",
        },
        "change": {
            "style": STYLE_NAME,
            "layout_height": "wrap_content",
            "min_height": "@dimen/settingslib_expressive_space_medium4",
            "vertical_padding": "8dp",
            "gravity": "center",
            "text_appearance": "@style/TextAppearance.SettingsLib.LabelLarge",
            "text_all_caps": False,
            "behavior_preserved": ["native_scroll_view", "permission_button_ids", "secure_button"],
        },
    }


def write_report(path: Path, payload: dict[str, object]) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise PatchError(f"--report must be a regular file path: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    encoded = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
    with tempfile.NamedTemporaryFile(
        mode="wb", dir=path.parent, prefix=f".{path.name}.meomeo-", delete=False
    ) as stream:
        temporary = Path(stream.name)
        stream.write(encoded)
        stream.flush()
        os.fsync(stream.fileno())
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", type=Path)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        payload = patch_tree(args.aosp_root)
        if args.report is not None:
            write_report(args.report, payload)
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    except (OSError, PatchError, ET.ParseError) as error:
        print(f"patch-guest-permission-dialog: error: {error}", file=os.sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
