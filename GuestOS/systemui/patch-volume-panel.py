#!/usr/bin/env python3
"""Apply the reviewed high-font-scale Volume Panel accessibility patch.

The pinned Android 16 SystemUI source uses the landscape two-column volume
layout for a 400dp-wide display.  At an enlarged font scale that layout gives
the media-output card a narrow column while its text remains one line.  The
patch keeps the normal (font scale 1.0) layout byte-for-byte equivalent, uses
the existing scrollable vertical layout for accessibility text scaling, and
ensures the output card's row consumes its measured width before the weighted
text column is laid out and allows the card to grow beyond its 80dp minimum when
enlarged text needs more vertical space.

This helper is deliberately content guarded and idempotent.  It accepts only
the pinned Android 16 r4 source bytes or the exact bytes produced here.  A
modified, mixed, symlinked, or partially applied source tree is rejected
before either file is written.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile


AOSP_TAG = "android-16.0.0_r4"
PATCH_SCHEMA = "meomeoplayer.volume-panel-accessibility-patch.v1"

ROOT_RELATIVE = (
    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    "volume/panel/ui/composable/VolumePanelRoot.kt"
)
MEDIA_OUTPUT_RELATIVE = (
    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
)

ROOT_BASE_SHA256 = "fd25f827bf14a753a1ed276d87afc43b367ea8d9c2fab2f8f10950f9f6591d9b"
ROOT_PATCHED_SHA256 = "b4bb789fd61d6dabcc7166e34b2d3e211aacff6e256665115e3a4d5b18e2d138"
MEDIA_OUTPUT_BASE_SHA256 = "ada1a9f3d09cecaf9334e39f70075fcba3cec184e9beccba058e03260e05cc8d"
MEDIA_OUTPUT_PATCHED_SHA256 = "d7d1717940b5e11265458187bc7aa904483f71bfc996fa745906f3f692a1bd51"


class PatchError(RuntimeError):
    """Raised when the selected AOSP tree is not an accepted patch state."""


def fail(message: str) -> None:
    raise PatchError(message)


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def require_regular(path: Path, label: str) -> bytes:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} is missing or is not a regular file: {path}")
    try:
        return path.read_bytes()
    except OSError as error:
        fail(f"could not read {label}: {error}")


def patched_root(source: bytes) -> bytes:
    text = source.decode("utf-8")
    import_line = "import androidx.compose.ui.Modifier\n"
    state_line = "    val components by viewModel.componentsLayout.collectAsStateWithLifecycle()\n"
    branch = "        if (isPortrait || isLargeScreen) {"
    if text.count(import_line) != 1:
        fail("VolumePanelRoot.kt does not have the expected Modifier import")
    if text.count(state_line) != 1:
        fail("VolumePanelRoot.kt does not have the expected components state line")
    if text.count(branch) != 1:
        fail("VolumePanelRoot.kt does not have the expected layout branch")
    text = text.replace(
        import_line,
        import_line + "import androidx.compose.ui.platform.LocalDensity\n",
        1,
    )
    text = text.replace(
        state_line,
        state_line + "    val fontScale = LocalDensity.current.fontScale\n",
        1,
    )
    text = text.replace(
        branch,
        "        // Accessibility text scaling needs the scrollable single-column layout even in landscape.\n"
        "        // The default font scale (1.0) keeps the existing two-column layout unchanged.\n"
        "        if (isPortrait || isLargeScreen || fontScale > 1f) {",
        1,
    )
    return text.encode("utf-8")


def patched_media_output(source: bytes) -> bytes:
    text = source.decode("utf-8")
    height_import = "import androidx.compose.foundation.layout.height\n"
    if text.count(height_import) != 1:
        fail("MediaOutputComponent.kt does not have the expected height import")
    text = text.replace(
        height_import,
        "import androidx.compose.foundation.layout.heightIn\n",
        1,
    )
    fill_height_import = "import androidx.compose.foundation.layout.fillMaxHeight\n"
    if text.count(fill_height_import) != 1:
        fail("MediaOutputComponent.kt does not have the expected icon height import")
    text = text.replace(
        fill_height_import,
        "import androidx.compose.foundation.layout.size\n",
        1,
    )
    aspect_ratio_import = "import androidx.compose.foundation.layout.aspectRatio\n"
    if text.count(aspect_ratio_import) != 1:
        fail("MediaOutputComponent.kt does not have the expected icon aspect-ratio import")
    text = text.replace(aspect_ratio_import, "", 1)
    height_expression = "                Modifier.fillMaxWidth().height(80.dp).semantics {"
    if text.count(height_expression) != 1:
        fail("MediaOutputComponent.kt does not have the expected output-card height")
    text = text.replace(
        height_expression,
        "                Modifier.fillMaxWidth().heightIn(min = 80.dp).semantics {",
        1,
    )
    icon_expression = "                Modifier.padding(16.dp).fillMaxHeight().aspectRatio(1f).motionTestValues {"
    if text.count(icon_expression) != 1:
        fail("MediaOutputComponent.kt does not have the expected icon size")
    text = text.replace(
        icon_expression,
        "                Modifier.padding(16.dp).size(48.dp).motionTestValues {",
        1,
    )
    original = "            Row(modifier = Modifier, verticalAlignment = Alignment.CenterVertically) {"
    replacement = (
        "            Row(\n"
        "                modifier = Modifier.fillMaxWidth(),\n"
        "                verticalAlignment = Alignment.CenterVertically,\n"
        "            ) {"
    )
    if text.count(original) != 1:
        fail("MediaOutputComponent.kt does not have the expected output-card row")
    return text.replace(original, replacement, 1).encode("utf-8")


def atomic_write(path: Path, data: bytes) -> None:
    with tempfile.NamedTemporaryFile(
        mode="wb", dir=path.parent, prefix=f".{path.name}.meomeo-", delete=False
    ) as stream:
        temporary = Path(stream.name)
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def ensure_absolute_root(value: Path) -> Path:
    root = value.expanduser()
    if not root.is_absolute() or root == Path("/"):
        fail("--aosp-root must be a non-root absolute path")
    if root.is_symlink() or not root.is_dir():
        fail(f"AOSP root is missing or is a symlink: {root}")
    return root


def validate_patched(path: Path, label: str, expected_sha: str) -> None:
    data = require_regular(path, label)
    actual = sha256_bytes(data)
    if actual != expected_sha:
        fail(f"{label} changed during patching: expected {expected_sha}, got {actual}")


def patch_tree(aosp_root: Path) -> dict[str, object]:
    root = ensure_absolute_root(aosp_root)
    root_path = root / ROOT_RELATIVE
    media_path = root / MEDIA_OUTPUT_RELATIVE

    root_before = require_regular(root_path, "VolumePanelRoot.kt")
    media_before = require_regular(media_path, "MediaOutputComponent.kt")
    root_before_sha = sha256_bytes(root_before)
    media_before_sha = sha256_bytes(media_before)
    root_state = (
        "base" if root_before_sha == ROOT_BASE_SHA256
        else "patched" if root_before_sha == ROOT_PATCHED_SHA256
        else "modified"
    )
    media_state = (
        "base" if media_before_sha == MEDIA_OUTPUT_BASE_SHA256
        else "patched" if media_before_sha == MEDIA_OUTPUT_PATCHED_SHA256
        else "modified"
    )
    if root_state == "modified" or media_state == "modified":
        fail(
            "Volume Panel source differs from both the pinned Android 16 r4 bytes "
            f"and the exact patch (root={root_before_sha}, media_output={media_before_sha})"
        )
    if root_state != media_state:
        fail(
            "Volume Panel patch is partially applied; refusing to complete a mixed state "
            f"(root={root_state}, media_output={media_state})"
        )

    root_after = patched_root(root_before) if root_state == "base" else root_before
    media_after = (
        patched_media_output(media_before) if media_state == "base" else media_before
    )
    if sha256_bytes(root_after) != ROOT_PATCHED_SHA256:
        fail("computed VolumePanelRoot.kt patch does not match its pinned hash")
    if sha256_bytes(media_after) != MEDIA_OUTPUT_PATCHED_SHA256:
        fail("computed MediaOutputComponent.kt patch does not match its pinned hash")

    # Re-read both inputs after the paired guard.  A concurrent source edit
    # must never be silently overwritten by one half of this logical patch.
    if sha256_file(root_path) != root_before_sha or sha256_file(media_path) != media_before_sha:
        fail("Volume Panel source changed during the paired content guard")

    if root_state == "base":
        atomic_write(root_path, root_after)
        atomic_write(media_path, media_after)

    validate_patched(root_path, "patched VolumePanelRoot.kt", ROOT_PATCHED_SHA256)
    validate_patched(
        media_path,
        "patched MediaOutputComponent.kt",
        MEDIA_OUTPUT_PATCHED_SHA256,
    )
    return {
        "schema": PATCH_SCHEMA,
        "status": "already_applied" if root_state == "patched" else "applied",
        "aosp_tag": AOSP_TAG,
        "design": {
            "normal_font_scale_layout_unchanged": True,
            "accessibility_font_scale_uses_vertical_scrollable_layout": True,
            "output_card_row_fills_measured_width": True,
            "output_card_uses_intrinsic_height_above_80dp": True,
            "output_card_icon_bounded_at_48dp": True,
            "font_clamping": False,
            "label_replacement": False,
        },
        "source": [
            {
                "path": ROOT_RELATIVE,
                "sha256_before": root_before_sha,
                "sha256_after": ROOT_PATCHED_SHA256,
                "state": root_state,
            },
            {
                "path": MEDIA_OUTPUT_RELATIVE,
                "sha256_before": media_before_sha,
                "sha256_after": MEDIA_OUTPUT_PATCHED_SHA256,
                "state": media_state,
            },
        ],
    }


def write_report(path: Path, payload: dict[str, object]) -> None:
    if path.is_symlink() or (path.exists() and not path.is_file()):
        fail(f"--report must be a regular file path: {path}")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    encoded = (json.dumps(payload, indent=2, sort_keys=True) + "\n").encode("utf-8")
    atomic_write(path, encoded)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args(argv)
    try:
        payload = patch_tree(args.aosp_root)
        if args.report is not None:
            write_report(args.report, payload)
        print(json.dumps(payload, indent=2, sort_keys=True))
        return 0
    except (OSError, PatchError, UnicodeDecodeError) as error:
        print(f"patch-volume-panel: error: {error}", file=os.sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
