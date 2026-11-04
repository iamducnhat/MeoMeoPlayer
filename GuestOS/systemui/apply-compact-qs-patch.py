#!/usr/bin/env python3
"""Apply the pinned Android 16 r4 compact Quick Settings Compose patch.

The 400x225dp high-density landscape guest needs the AOSP bounded vertical
scroll owner to remain intact while the horizontal tile pager keeps a complete
minimum row.  At enlarged native font scale, r4's fixed 72dp expressive tile
containers can clip their labels, so the patch keeps 72dp as a minimum and
lets the measured tile content determine a larger height.  This helper stages
that small source patch in the pinned ``frameworks/base`` checkout, verifies
the exact r4 project revision and reviewed source hashes, and writes a receipt
that the guest build can export.

It is deliberately idempotent: an exact r4 source file set is patched once;
the exact reviewed after-state is accepted on a resumed build.  A checkout
left at the exact predecessor patch can be migrated only when its old receipt
and old patch bytes also match; the helper archives that receipt, reverses the
predecessor with a checked ``git apply``, and applies the current patch.  Any
other working-tree state is rejected before mutation.  This helper proves
source application only; it does not claim that an image was built, booted,
GPU-rendered, or accessibility-tested.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


AOSP_TAG = "android-16.0.0_r4"
SYSTEMUI_PROJECT = Path("frameworks/base")
SYSTEMUI_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
PATCH_RELATIVE = Path("GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch")
PATCH_SHA256 = "0deab4275ccc2c333c0a1562c944ee629371af4f31138ff508a6aaadc90ad5c7"
LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-legacy.patch"
)
ALPHA2_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-alpha2.patch"
)
# V9 shipped the reviewed three-file compact-QS patch before the resource
# hook for ``res/values/dimens.xml`` was added to the current contract. A
# resumed V10 checkout can therefore contain that exact three-file postimage
# plus the new fourth file's pristine r4 bytes. Keep the historical patch
# beside the current patch so migration can reverse those exact bytes without
# depending on the checkout's Git history.
HISTORICAL_COMPOSED_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v3.patch"
)
HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
)
HISTORICAL_COMPOSED_PATCH_SHA256 = (
    "fce4538d61bfb9686f7392dc99a2a310bec7b0e46a7d73a2d4393d286c82ab06"
)
HISTORICAL_COMPOSED_HELPER_SHA256 = (
    "875e06a3fbb5b5dbd969735791533f05ba75735ad0af1c0c90d83c675c4a9fb6"
)
# The first migration receipt was produced before the predecessor patch was
# renamed.  Keep accepting that exact historical path only when its reviewed
# predecessor bytes, source revision, and source post-images all match below.
# This is a compatibility binding for an existing receipt, not a wildcard
# path allowance.
HISTORICAL_LEGACY_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
)
LEGACY_PATCH_SHA256 = "eedb10af4e8df369a8aeaea7eda8cb2fb75007d1754f83911ac8d6c14556e43a"
ALPHA2_PATCH_SHA256 = "a5938a64057fec6eeb6ae0a83e17b368968888471c7201799dadfa11db34cfd5"
LEGACY_REPORT_SUFFIX = ".legacy-v1.json"
ALPHA2_REPORT_SUFFIX = ".legacy-v2.json"
HISTORICAL_COMPOSED_REPORT_SUFFIX = ".legacy-v3.json"
# V18 used the then-current four-file compact-QS patch.  The current patch
# keeps the same four source files but changes the pager measurement contract;
# retain the exact old patch bytes and receipt shape so a V18 incremental tree
# can be migrated without accepting a mixed or guessed state.
V18_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v18.patch"
)
V18_RECEIPT_PATCH_RELATIVE = PATCH_RELATIVE
V18_PATCH_SHA256 = (
    "c4adce95ad5e12c51b21f1d6006a3b83ba566060d456bb6be072b0ce853dba16"
)
V18_HELPER_SHA256 = (
    "97f9061f126a9cad67e3879375a52f0d6dd7ec91125a9a735f2219d7fe1a62bb"
)
V18_REPORT_SUFFIX = ".legacy-v18.json"
# V19 is the exact four-file state that was shipped by the V19 source
# capture.  It is distinct from V18 only in the pager postimage: V19 retained
# the pager-local unbounded measurement while V18 is the earlier predecessor
# that the old V19 patch replaced.  Keep its bytes and source tuple separate
# from the current contract; deriving either from SOURCE_FILES would silently
# turn a V19 receipt into a mixed state after a current patch changes.
V19_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v19.patch"
)
V19_RECEIPT_PATCH_RELATIVE = PATCH_RELATIVE
V19_PATCH_SHA256 = (
    "535ddb0728214c1254b0d0be929e1c0d646db4b69fbcca3cb4034e91ce56f1f8"
)
V19_HELPER_SHA256 = (
    "3a0fb594488978188a279bded701519b370b40e5b0efeef6e46a672b0bafdc98"
)
V19_REPORT_SUFFIX = ".legacy-v19.json"
# V21 is the exact four-file state captured by the V21 source freeze.  It is
# the immediate predecessor of the current explicit-infinite pager contract:
# the QS fragment, Tile, and dimens postimages match the current patch while
# the pager remains at the V21 natural-wrap postimage.  Keep this tuple
# separate from V18/V19 so a receipt cannot be relabelled across pager states.
V21_PATCH_RELATIVE = Path(
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v21.patch"
)
V21_RECEIPT_PATCH_RELATIVE = PATCH_RELATIVE
V21_PATCH_SHA256 = "2d197d303da3996c648da252cc2d5b479094874a36278c92f1eb4296c204e2c7"
V21_HELPER_SHA256 = "20e53761c6fc474d46e00105bfa055c69166fd6285c1af9a37a36171a4430b81"
V21_RECEIPT_SHA256 = "7a16ad08ddf39b90391043d9ef270209c9431d874f5dbd6d79dfbd1ff69dd7e5"
V21_REPORT_SUFFIX = ".legacy-v21.json"
REPORT_SCHEMA = "meomeoplayer.android16-systemui-compact-qs-patch.v1"

SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "ba192ee35a4cda47c1c51f8c92ae1167d551df3fbfb6f215ff7fc001fe6a4b3c",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): {
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    Path("packages/SystemUI/res/values/dimens.xml"): {
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
}

# Exact source contract emitted by the V9 helper. It intentionally excludes
# the current resource hook because that file did not exist in the V9 patch;
# the migration state below adds its pristine current-contract preimage as a
# fourth guard so an arbitrary three-file combination cannot pass.
HISTORICAL_COMPOSED_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "6b164a450a030cd10da10e05f49be44c6df0d5d3c011ad1213cb7f578d3de5bc",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "732199b730adf8b531af8bde3a130fc8e524ebe4d51270c8af06615d53490393",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): {
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
}

# The remote incremental builder may still contain the exact source state
# produced by the first compact-QS patch.  That patch was product-owned, but
# its measurement topology was later replaced.  Keep this transition
# contract separate from the current source contract so a stale or unrelated
# working tree can never be "fixed" by a broad reset.
LEGACY_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "6b164a450a030cd10da10e05f49be44c6df0d5d3c011ad1213cb7f578d3de5bc",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "732199b730adf8b531af8bde3a130fc8e524ebe4d51270c8af06615d53490393",
    },
}

# Alpha2 shipped the predecessor source patch that is still present in some
# incremental build trees.  Its patch touched exactly these two files; Tile
# remained the pinned r4 source and is part of the complete state guard below.
# Alpha2 shipped the predecessor source state that the current patch replaced.
# Keep those after-images literal: the current source contract is allowed to
# evolve, but predecessor receipt validation must continue to describe the
# exact bytes that were actually shipped by Alpha2.
ALPHA2_PREDECESSOR_AFTER_SHA256 = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): "ccd7480d6f507de9fa88da8f8b84e53f64da5f1873bd41e3ec7e5561579fcae4",
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): "ee8470351db9fddaac26a8cbef21ba5b086989b0a8f853b7f9740e44114ece8d",
}
ALPHA2_SOURCE_FILES = {
    relative: {
        **values,
        "after_sha256": ALPHA2_PREDECESSOR_AFTER_SHA256.get(
            relative, values["after_sha256"]
        ),
    }
    for relative, values in SOURCE_FILES.items()
    if relative.name not in {"Tile.kt", "dimens.xml"}
}
ALPHA2_LAYOUT_CONTRACT = {
    "fixed_footer": True,
    "font_scale_clamped": False,
    "interaction_target_floor_dp": 48,
    "nested_vertical_scroll": False,
    "pager_clips_to_viewport": True,
    "pager_content_measurement": "intrinsic_in_outer_vertical_scroll",
    "pager_minimum_tile_height_dp": 72,
    "renderer_changed": False,
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
}

# Both predecessor states are complete three-file tuples.  In particular,
# accepting only the two changed files would silently permit a mixed Tile
# state, which would make the subsequent corner composition non-reproducible.
LEGACY_V1_SOURCE_HASHES = {
    relative: values["before_sha256"] for relative, values in SOURCE_FILES.items()
}
LEGACY_V1_SOURCE_HASHES.update(
    {
        relative: values["after_sha256"]
        for relative, values in LEGACY_SOURCE_FILES.items()
    }
)
ALPHA2_SOURCE_HASHES = {
    relative: values["before_sha256"] for relative, values in SOURCE_FILES.items()
}
ALPHA2_SOURCE_HASHES.update(
    {
        relative: values["after_sha256"]
        for relative, values in ALPHA2_SOURCE_FILES.items()
    }
)


def legacy_v1_source_hashes() -> dict[Path, str]:
    """Build the complete first-generation predecessor tuple for current sources."""

    state = {
        relative: values["before_sha256"]
        for relative, values in SOURCE_FILES.items()
    }
    state.update(
        {
            relative: values["after_sha256"]
            for relative, values in LEGACY_SOURCE_FILES.items()
            if relative in SOURCE_FILES
        }
    )
    return state


def alpha2_source_hashes() -> dict[Path, str]:
    """Build the complete Alpha2 tuple, including the pristine Tile guard."""

    state = {
        relative: values["before_sha256"]
        for relative, values in SOURCE_FILES.items()
    }
    state.update(
        {
            relative: values["after_sha256"]
            for relative, values in ALPHA2_SOURCE_FILES.items()
            if relative in SOURCE_FILES
        }
    )
    return state


def historical_composed_source_hashes() -> dict[Path, str]:
    """Return the complete V9 postimage plus the current fourth-file preimage."""

    state = {
        relative: values["after_sha256"]
        for relative, values in HISTORICAL_COMPOSED_SOURCE_FILES.items()
    }
    dimensions_relative = Path("packages/SystemUI/res/values/dimens.xml")
    if dimensions_relative in SOURCE_FILES:
        state[dimensions_relative] = SOURCE_FILES[dimensions_relative]["before_sha256"]
    return state


def v18_source_hashes() -> dict[Path, str]:
    """Return the complete four-file V18 compact-QS postimage tuple."""

    return {
        relative: values["after_sha256"]
        for relative, values in V18_SOURCE_FILES.items()
    }


def v19_source_hashes() -> dict[Path, str]:
    """Return the complete four-file V19 compact-QS postimage tuple."""

    return {
        relative: values["after_sha256"]
        for relative, values in V19_SOURCE_FILES.items()
    }


def v21_source_hashes() -> dict[Path, str]:
    """Return the complete four-file V21 compact-QS postimage tuple."""

    return {
        relative: values["after_sha256"]
        for relative, values in V21_SOURCE_FILES.items()
    }


HISTORICAL_COMPOSED_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "unbounded_vertical_wrap_content",
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
}

LEGACY_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "unbounded_vertical_wrap_content",
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "font_scale_clamped": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
}

CURRENT_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "natural_cross_axis_height_in_outer_vertical_scroll",
    "pager_intrinsic_height_measurement": "horizontal_pager_explicit_infinite_cross_axis_with_natural_delegate",
    "pager_page_height_policy": "delegate_intrinsic_rows_with_72dp_minimum",
    "pager_required_height_overrides_viewport": True,
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
    "compact_top_spacing_dp": 4,
    "compact_section_spacing_dp": 4,
    "compact_brightness_thumb_height_dp": 48,
    "compact_spacing_selection": "meomeo_qs_compact_top_spacing_and_section_spacing_resources",
}

# V18's receipt was emitted before the pager-local unbounded measurement was
# added.  Keep this literal rather than deriving it from CURRENT_LAYOUT_CONTRACT
# so a future current-contract change cannot silently broaden old receipt
# acceptance.
V18_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "unbounded_vertical_wrap_content",
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
    "compact_top_spacing_dp": 4,
    "compact_section_spacing_dp": 4,
    "compact_brightness_thumb_height_dp": 48,
    "compact_spacing_selection": "meomeo_qs_compact_top_spacing_and_section_spacing_resources",
}

# V19's receipt predates the current font-scale-aware page budget.  Keep this
# exact layout contract literal so a future current-contract edit cannot make
# an old V19 receipt appear current.
V19_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "unbounded_vertical_wrap_content",
    "pager_intrinsic_height_measurement": "pager_local_wrap_content_unbounded_before_minimum",
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
    "compact_top_spacing_dp": 4,
    "compact_section_spacing_dp": 4,
    "compact_brightness_thumb_height_dp": 48,
    "compact_spacing_selection": "meomeo_qs_compact_top_spacing_and_section_spacing_resources",
}

# V21 is the actual four-file predecessor receipt shipped by the V21 source
# capture.  Keep this literal independent of the current contract so changing
# the pager measurement cannot broaden predecessor acceptance.
V21_LAYOUT_CONTRACT = {
    "vertical_scroll_owner": "QSFragmentCompose.QuickSettingsElement",
    "fixed_footer": True,
    "pager_minimum_tile_height_dp": 72,
    "pager_content_measurement": "natural_cross_axis_height_in_outer_vertical_scroll",
    "pager_intrinsic_height_measurement": "horizontal_pager_unbounded_cross_axis_with_natural_delegate",
    "pager_page_height_policy": "delegate_intrinsic_rows_with_72dp_minimum",
    "pager_required_height_overrides_viewport": False,
    "pager_clips_to_viewport": True,
    "nested_vertical_scroll": False,
    "tile_height_policy": "heightIn_minimum_72dp_intrinsic_content",
    "tile_height_components": ["TileContainer", "LargeStaticTile"],
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "interaction_target_floor_dp": 48,
    "compact_top_spacing_dp": 4,
    "compact_section_spacing_dp": 4,
    "compact_brightness_thumb_height_dp": 48,
    "compact_spacing_selection": "meomeo_qs_compact_top_spacing_and_section_spacing_resources",
}

# V18's Tile.kt was the compact-QS postimage before the later continuous-
# corners composition was applied.  Keep every V18 postimage literal.  In
# particular, do not derive this map from SOURCE_FILES: the current pager
# postimage is intentionally different from both V18 and V19.
V18_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "732199b730adf8b531af8bde3a130fc8e524ebe4d51270c8af06615d53490393",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): {
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    Path("packages/SystemUI/res/values/dimens.xml"): {
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
}

# V19 is the exact postimage from the V19 source capture and product receipt.
# It is deliberately a second literal four-file map rather than a V18/current
# delta so a receipt can never accept a mixed pager revision.
V19_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "1fbe1255eb193679fa61c75bce992224545d92e5fbe3b0ff0943f73c87dccb3c",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): {
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    Path("packages/SystemUI/res/values/dimens.xml"): {
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
}

# Exact V21 postimages.  This is intentionally not derived from V19 or the
# current map: the pager postimage is the migration discriminator.
V21_SOURCE_FILES = {
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/composefragment/"
        "QSFragmentCompose.kt"
    ): {
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
        "PaginatedGridLayout.kt"
    ): {
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "4b4fbe920cd3cf232802fd20763120c6a9e21f3ce38050d67686d8e0f18d4bfb",
    },
    Path(
        "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/"
        "Tile.kt"
    ): {
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    Path("packages/SystemUI/res/values/dimens.xml"): {
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
}

COMPOSITION_CONTRACT = {
    "required_order": [
        "volume-panel-accessibility",
        "compact-qs",
        "compact-notification-width",
        "continuous-corners",
    ],
    "continuous_corners_tile_contract": {
        "patch_sha256": "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2",
        "path": str(
            SYSTEMUI_PROJECT
            / Path(
                "packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/"
                "infinitegrid/Tile.kt"
            )
        ),
        "preimage_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
        "postimage_sha256": "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d",
    },
    "unknown_or_mixed_state": "reject",
    "forward_reverse_fuzz": 0,
}

# The V9 receipt used the continuous-corners predecessor patch before that
# artifact was renamed and pinned as the current patch. Keep its exact
# composition contract for receipt migration; new receipts must use
# COMPOSITION_CONTRACT above and therefore bind the current patch bytes.
HISTORICAL_COMPOSITION_CONTRACT = {
    **COMPOSITION_CONTRACT,
    "continuous_corners_tile_contract": {
        **COMPOSITION_CONTRACT["continuous_corners_tile_contract"],
        "patch_sha256": "5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f",
    },
}

SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-qs-patch",
    "helper": "systemui-compact-qs-patch-script",
    "checkout_report": "systemui-compact-qs-patch-report",
    "exported_report": "systemui-compact-qs-patch-report-export",
}


class PatchError(RuntimeError):
    """Raised when the pinned SystemUI source contract cannot be applied."""


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def run_git(project: Path, *arguments: str) -> str:
    try:
        result = subprocess.run(
            ["git", "-C", str(project), *arguments],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
    except (OSError, subprocess.CalledProcessError) as error:
        output = getattr(error, "stdout", "") or ""
        raise PatchError(
            f"git {' '.join(arguments)} failed for {project}: "
            f"{output.strip() or error}"
        ) from error
    return result.stdout.strip()


def require_regular(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_file():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def require_directory(path: Path, description: str) -> None:
    if path.is_symlink() or not path.is_dir():
        raise PatchError(f"{description} is missing or symlinked: {path}")


def patch_command(root: Path, patch_path: Path, *, dry_run: bool) -> None:
    command = [
        "patch",
        "--batch",
        "--forward",
        "--fuzz=0",
        "--no-backup-if-mismatch",
        "-p1",
        "-d",
        str(root),
    ]
    if dry_run:
        command.append("--dry-run")
    try:
        result = subprocess.run(
            command,
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
    except OSError as error:
        raise PatchError(f"could not execute patch: {error}") from error
    if result.returncode != 0:
        output = result.stdout.decode("utf-8", "replace").strip()
        phase = "dry-run" if dry_run else "application"
        raise PatchError(f"SystemUI compact QS patch {phase} failed: {output[-4000:]}")


def legacy_report_path(report_path: Path) -> Path:
    """Return the sidecar used to retain the exact pre-migration receipt."""

    return report_path.with_name(f"{report_path.stem}{LEGACY_REPORT_SUFFIX}")


def read_json_object(path: Path, description: str) -> tuple[dict[str, object], bytes]:
    require_regular(path, description)
    raw = path.read_bytes()
    try:
        value = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PatchError(f"{description} is not valid UTF-8 JSON: {path}") from error
    if not isinstance(value, dict):
        raise PatchError(f"{description} must contain a JSON object: {path}")
    return value, raw


def source_file_records(source_contract: dict[Path, dict[str, str]]) -> list[dict[str, str]]:
    return [
        {
            "path": str(SYSTEMUI_PROJECT / relative),
            "blob_sha1": values["blob_sha1"],
            "before_sha256": values["before_sha256"],
            "after_sha256": values["after_sha256"],
        }
        for relative, values in source_contract.items()
    ]


def validate_historical_composed_receipt(
    report_path: Path,
) -> tuple[dict[str, object], bytes]:
    """Validate the exact V9 three-file receipt before migration."""

    value, raw = read_json_object(
        report_path, "historical composed SystemUI compact QS receipt"
    )
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError(
            "historical composed SystemUI compact QS receipt schema mismatch: "
            f"observed {value.get('schema')!r}, expected {REPORT_SCHEMA!r}"
        )
    if value.get("status") != "already_applied":
        raise PatchError(
            "historical composed SystemUI compact QS receipt must be the "
            f"recorded already_applied state, got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"historical composed SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    if (
        not isinstance(patch, dict)
        or patch.get("path") != str(HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE)
        or patch.get("sha256") != HISTORICAL_COMPOSED_PATCH_SHA256
    ):
        raise PatchError(
            "historical composed SystemUI compact QS receipt patch record does "
            f"not match the pinned V9 patch: observed {patch!r}, expected "
            f"path {HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE} with sha256 "
            f"{HISTORICAL_COMPOSED_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(HISTORICAL_COMPOSED_SOURCE_FILES):
        raise PatchError(
            "historical composed SystemUI compact QS receipt source_files do "
            "not match the pinned V9 three-file source contract"
        )
    if value.get("layout_contract") != HISTORICAL_COMPOSED_LAYOUT_CONTRACT:
        raise PatchError(
            "historical composed SystemUI compact QS receipt layout_contract "
            "does not match the pinned V9 contract"
        )
    if value.get("composition") != HISTORICAL_COMPOSITION_CONTRACT:
        raise PatchError(
            "historical composed SystemUI compact QS receipt composition does "
            "not match the reviewed composition contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "historical composed SystemUI compact QS receipt source inventory "
            "roles do not match the reviewed producer contract"
        )
    return value, raw


def validate_v18_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the exact four-file V18 receipt before migration."""

    value, raw = read_json_object(
        report_path, "V18 SystemUI compact QS receipt"
    )
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError(
            "V18 SystemUI compact QS receipt schema mismatch: "
            f"observed {value.get('schema')!r}, expected {REPORT_SCHEMA!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        raise PatchError(
            "V18 SystemUI compact QS receipt must report an applied state, "
            f"got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"V18 SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    if (
        not isinstance(patch, dict)
        or patch.get("path") != str(V18_RECEIPT_PATCH_RELATIVE)
        or patch.get("sha256") != V18_PATCH_SHA256
    ):
        raise PatchError(
            "V18 SystemUI compact QS receipt patch record does not match the "
            f"pinned predecessor: observed {patch!r}, expected path "
            f"{V18_RECEIPT_PATCH_RELATIVE} with sha256 {V18_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(V18_SOURCE_FILES):
        raise PatchError(
            "V18 SystemUI compact QS receipt source_files do not match the "
            "pinned four-file predecessor source contract"
        )
    if value.get("layout_contract") != V18_LAYOUT_CONTRACT:
        raise PatchError(
            "V18 SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("composition") != COMPOSITION_CONTRACT:
        raise PatchError(
            "V18 SystemUI compact QS receipt composition does not match the "
            "reviewed composition contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "V18 SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    return value, raw


def validate_v19_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the exact four-file V19 receipt before migration.

    The V19 product receipt used the same report path as the current patch,
    but its pager postimage and patch bytes are older than the current source
    contract.  Validate those fields independently of SOURCE_FILES so a
    current receipt cannot be relabelled as V19 by changing only its patch
    path.  V19 producers can emit a fresh ``applied`` or resumed
    ``already_applied`` receipt without a migration history; when a producer
    does include the optional V18 history, validate that complete record
    rather than inventing one for a fresh V19 checkout.
    """

    value, raw = read_json_object(
        report_path, "V19 SystemUI compact QS receipt"
    )
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError(
            "V19 SystemUI compact QS receipt schema mismatch: "
            f"observed {value.get('schema')!r}, expected {REPORT_SCHEMA!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        raise PatchError(
            "V19 SystemUI compact QS receipt must report an applied state, "
            f"got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"V19 SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    if (
        not isinstance(patch, dict)
        or patch.get("path") != str(V19_RECEIPT_PATCH_RELATIVE)
        or patch.get("sha256") != V19_PATCH_SHA256
    ):
        raise PatchError(
            "V19 SystemUI compact QS receipt patch record does not match the "
            f"pinned predecessor: observed {patch!r}, expected path "
            f"{V19_RECEIPT_PATCH_RELATIVE} with sha256 {V19_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(V19_SOURCE_FILES):
        raise PatchError(
            "V19 SystemUI compact QS receipt source_files do not match the "
            "pinned four-file predecessor source contract"
        )
    if value.get("layout_contract") != V19_LAYOUT_CONTRACT:
        raise PatchError(
            "V19 SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("composition") != COMPOSITION_CONTRACT:
        raise PatchError(
            "V19 SystemUI compact QS receipt composition does not match the "
            "reviewed composition contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "V19 SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    if "migration" in value:
        migration = value.get("migration")
        legacy_patch = migration.get("legacy_patch") if isinstance(migration, dict) else None
        legacy_receipt = (
            migration.get("legacy_receipt") if isinstance(migration, dict) else None
        )
        receipt_archive = (
            legacy_receipt.get("archive_path")
            if isinstance(legacy_receipt, dict)
            else None
        )
        receipt_sha256 = (
            legacy_receipt.get("sha256")
            if isinstance(legacy_receipt, dict)
            else None
        )
        valid_receipt_archive = (
            isinstance(receipt_archive, str)
            and Path(receipt_archive).name == receipt_archive
            and receipt_archive.endswith(V18_REPORT_SUFFIX)
        )
        valid_receipt_sha256 = (
            isinstance(receipt_sha256, str)
            and len(receipt_sha256) == 64
            and all(character in "0123456789abcdef" for character in receipt_sha256)
        )
        if (
            not isinstance(migration, dict)
            or set(migration) != {"from", "legacy_patch", "legacy_receipt", "reverse"}
            or migration.get("from") != "legacy-v18"
            or migration.get("reverse") != "git-apply-reverse-check-p3"
            or not isinstance(legacy_patch, dict)
            or set(legacy_patch) != {"path", "sha256", "archive_path"}
            or legacy_patch.get("path") != str(V18_RECEIPT_PATCH_RELATIVE)
            or legacy_patch.get("archive_path") != str(V18_PATCH_RELATIVE)
            or legacy_patch.get("sha256") != V18_PATCH_SHA256
            or not isinstance(legacy_receipt, dict)
            or set(legacy_receipt) != {"archive_path", "sha256"}
            or not valid_receipt_archive
            or not valid_receipt_sha256
        ):
            raise PatchError(
                "V19 SystemUI compact QS receipt migration, when present, "
                "must bind the complete recorded V18 predecessor"
            )
    return value, raw


def validate_v21_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the retained V21 receipt before reversing its exact patch."""

    value, raw = read_json_object(report_path, "V21 SystemUI compact QS receipt")
    observed_receipt_sha256 = sha256_bytes(raw)
    if observed_receipt_sha256 != V21_RECEIPT_SHA256:
        raise PatchError(
            "V21 SystemUI compact QS receipt bytes changed: "
            f"{observed_receipt_sha256}, expected {V21_RECEIPT_SHA256}"
        )
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError(
            "V21 SystemUI compact QS receipt schema mismatch: "
            f"observed {value.get('schema')!r}, expected {REPORT_SCHEMA!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        raise PatchError(
            "V21 SystemUI compact QS receipt must report an applied state, "
            f"got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"V21 SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    if (
        not isinstance(patch, dict)
        or patch.get("path") != str(V21_RECEIPT_PATCH_RELATIVE)
        or patch.get("sha256") != V21_PATCH_SHA256
    ):
        raise PatchError(
            "V21 SystemUI compact QS receipt patch record does not match the "
            f"pinned predecessor: observed {patch!r}, expected path "
            f"{V21_RECEIPT_PATCH_RELATIVE} with sha256 {V21_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(V21_SOURCE_FILES):
        raise PatchError(
            "V21 SystemUI compact QS receipt source_files do not match the "
            "pinned four-file predecessor source contract"
        )
    if value.get("layout_contract") != V21_LAYOUT_CONTRACT:
        raise PatchError(
            "V21 SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("composition") != COMPOSITION_CONTRACT:
        raise PatchError(
            "V21 SystemUI compact QS receipt composition does not match the "
            "reviewed composition contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "V21 SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    expected_migration = {
        "from": "legacy-v19",
        "legacy_patch": {
            "archive_path": str(V19_PATCH_RELATIVE),
            "path": str(V19_RECEIPT_PATCH_RELATIVE),
            "sha256": V19_PATCH_SHA256,
        },
        "legacy_receipt": {
            "archive_path": ".meomeoplayer-systemui-compact-qs-patch.legacy-v19.json",
            "sha256": "0ef80e5c58581c7d383dd888e2814ec7435fe4c8941393ef6fb736c66eb13f37",
        },
        "reverse": "git-apply-reverse-check-p3",
    }
    if value.get("migration") != expected_migration:
        raise PatchError(
            "V21 SystemUI compact QS receipt migration does not match the "
            "retained V21 capture"
        )
    return value, raw


def validate_legacy_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the exact old receipt before any source mutation."""

    value, raw = read_json_object(report_path, "legacy SystemUI compact QS receipt")
    expected_patch_paths = {
        str(LEGACY_PATCH_RELATIVE),
        str(HISTORICAL_LEGACY_PATCH_RELATIVE),
    }
    checks = [("schema", value.get("schema"), REPORT_SCHEMA)]
    for field, observed, expected in checks:
        if observed != expected:
            raise PatchError(
                f"legacy SystemUI compact QS receipt {field} mismatch: "
                f"observed {observed!r}, expected {expected!r}"
            )
    if value.get("status") != "already_applied":
        raise PatchError(
            "legacy SystemUI compact QS receipt must be the recorded "
            f"already_applied state, got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"legacy SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    patch_path = patch.get("path") if isinstance(patch, dict) else None
    if (
        not isinstance(patch, dict)
        or not isinstance(patch_path, str)
        or patch_path not in expected_patch_paths
        or patch.get("sha256") != LEGACY_PATCH_SHA256
    ):
        raise PatchError(
            "legacy SystemUI compact QS receipt patch record does not match "
            f"the pinned predecessor: observed {patch!r}, expected one of "
            f"{sorted(expected_patch_paths)!r} with sha256 {LEGACY_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(LEGACY_SOURCE_FILES):
        raise PatchError(
            "legacy SystemUI compact QS receipt source_files do not match the "
            "pinned predecessor source contract"
        )
    if value.get("layout_contract") != LEGACY_LAYOUT_CONTRACT:
        raise PatchError(
            "legacy SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "legacy SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    return value, raw


def validate_alpha2_receipt(report_path: Path) -> tuple[dict[str, object], bytes]:
    """Validate the exact two-file Alpha2 predecessor receipt."""

    value, raw = read_json_object(report_path, "Alpha2 SystemUI compact QS receipt")
    expected_patch_paths = {
        str(ALPHA2_PATCH_RELATIVE),
        str(HISTORICAL_LEGACY_PATCH_RELATIVE),
        str(PATCH_RELATIVE),
    }
    if value.get("schema") != REPORT_SCHEMA:
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt schema mismatch: "
            f"observed {value.get('schema')!r}, expected {REPORT_SCHEMA!r}"
        )
    if value.get("status") != "already_applied":
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt must be the recorded "
            f"already_applied state, got {value.get('status')!r}"
        )
    expected_scalars = {
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": SYSTEMUI_PROJECT_REVISION,
        "runtime_verified": False,
    }
    for field, expected in expected_scalars.items():
        if value.get(field) != expected:
            raise PatchError(
                f"Alpha2 SystemUI compact QS receipt {field} mismatch: "
                f"observed {value.get(field)!r}, expected {expected!r}"
            )
    patch = value.get("patch")
    patch_path = patch.get("path") if isinstance(patch, dict) else None
    if (
        not isinstance(patch, dict)
        or not isinstance(patch_path, str)
        or patch_path not in expected_patch_paths
        or patch.get("sha256") != ALPHA2_PATCH_SHA256
    ):
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt patch record does not match "
            "the pinned predecessor: "
            f"observed {patch!r}, expected one of {sorted(expected_patch_paths)!r} "
            f"with sha256 {ALPHA2_PATCH_SHA256}"
        )
    if value.get("source_files") != source_file_records(ALPHA2_SOURCE_FILES):
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt source_files do not match the "
            "pinned two-file predecessor contract"
        )
    if value.get("layout_contract") != ALPHA2_LAYOUT_CONTRACT:
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt layout_contract does not match "
            "the recorded predecessor contract"
        )
    if value.get("source_inventory_roles") != SOURCE_INVENTORY_ROLES:
        raise PatchError(
            "Alpha2 SystemUI compact QS receipt source_inventory_roles do not "
            "match the recorded producer contract"
        )
    return value, raw


def archive_legacy_receipt(
    report_path: Path, raw: bytes, suffix: str = LEGACY_REPORT_SUFFIX
) -> Path:
    """Archive a predecessor receipt byte-for-byte, refusing conflicts."""

    archived = report_path.with_name(f"{report_path.stem}{suffix}")
    if archived.is_symlink():
        raise PatchError(f"refusing a symlink as the legacy receipt archive: {archived}")
    if archived.exists():
        require_regular(archived, "legacy receipt archive")
        if archived.read_bytes() != raw:
            raise PatchError(
                f"legacy receipt archive already exists with different bytes: {archived}"
            )
        return archived
    archived.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "wb",
        dir=archived.parent,
        prefix=f".{archived.name}.",
        delete=False,
    ) as stream:
        stream.write(raw)
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, archived)
    return archived


def resolve_legacy_patch(current_patch_path: Path) -> Path:
    """Find the tracked predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / LEGACY_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / LEGACY_PATCH_RELATIVE
    require_regular(candidate, "legacy SystemUI compact QS source patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != LEGACY_PATCH_SHA256:
        raise PatchError(
            "legacy SystemUI compact QS source patch hash changed: "
            f"{observed}, expected {LEGACY_PATCH_SHA256}"
        )
    return candidate


def resolve_alpha2_patch(current_patch_path: Path) -> Path:
    """Find the tracked Alpha2 predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / ALPHA2_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / ALPHA2_PATCH_RELATIVE
    require_regular(candidate, "Alpha2 SystemUI compact QS source patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != ALPHA2_PATCH_SHA256:
        raise PatchError(
            "Alpha2 SystemUI compact QS source patch hash changed: "
            f"{observed}, expected {ALPHA2_PATCH_SHA256}"
        )
    return candidate


def resolve_historical_composed_patch(current_patch_path: Path) -> Path:
    """Find the pinned V9 patch archive without accepting a symlink."""

    adjacent = current_patch_path.parent / HISTORICAL_COMPOSED_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = (
            Path(__file__).resolve().parents[2]
            / HISTORICAL_COMPOSED_PATCH_RELATIVE
        )
    require_regular(candidate, "historical composed SystemUI compact QS source patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != HISTORICAL_COMPOSED_PATCH_SHA256:
        raise PatchError(
            "historical composed SystemUI compact QS source patch hash changed: "
            f"{observed}, expected {HISTORICAL_COMPOSED_PATCH_SHA256}"
        )
    return candidate


def resolve_v18_patch(current_patch_path: Path) -> Path:
    """Find the immutable V18 predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / V18_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / V18_PATCH_RELATIVE
    require_regular(candidate, "V18 SystemUI compact QS predecessor patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != V18_PATCH_SHA256:
        raise PatchError(
            "V18 SystemUI compact QS predecessor patch hash changed: "
            f"{observed}, expected {V18_PATCH_SHA256}"
        )
    return candidate


def resolve_v19_patch(current_patch_path: Path) -> Path:
    """Find the immutable V19 predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / V19_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / V19_PATCH_RELATIVE
    require_regular(candidate, "V19 SystemUI compact QS predecessor patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != V19_PATCH_SHA256:
        raise PatchError(
            "V19 SystemUI compact QS predecessor patch hash changed: "
            f"{observed}, expected {V19_PATCH_SHA256}"
        )
    return candidate


def resolve_v21_patch(current_patch_path: Path) -> Path:
    """Find the immutable V21 predecessor patch without accepting a symlink."""

    adjacent = current_patch_path.parent / V21_PATCH_RELATIVE.name
    if adjacent.is_file() and not adjacent.is_symlink():
        candidate = adjacent
    else:
        candidate = Path(__file__).resolve().parents[2] / V21_PATCH_RELATIVE
    require_regular(candidate, "V21 SystemUI compact QS predecessor patch")
    observed = sha256_bytes(candidate.read_bytes())
    if observed != V21_PATCH_SHA256:
        raise PatchError(
            "V21 SystemUI compact QS predecessor patch hash changed: "
            f"{observed}, expected {V21_PATCH_SHA256}"
        )
    return candidate


def reverse_legacy_patch(systemui_root: Path, legacy_patch_path: Path) -> None:
    """Reverse only the verified predecessor patch at the frameworks/base root."""

    # The patch paths include ``a/frameworks/base``.  From the frameworks/base
    # repository root, -p3 leaves the source-relative ``packages/...`` path.
    run_git(
        systemui_root,
        "apply",
        "--reverse",
        "--check",
        "-p3",
        str(legacy_patch_path),
    )
    run_git(
        systemui_root,
        "apply",
        "--reverse",
        "-p3",
        str(legacy_patch_path),
    )


def write_report(report_path: Path, record: dict[str, object]) -> None:
    if report_path.is_symlink():
        raise PatchError(f"refusing a symlink as the SystemUI patch report: {report_path}")
    report_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w",
        encoding="utf-8",
        dir=report_path.parent,
        prefix=f".{report_path.name}.",
        delete=False,
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, report_path)


def apply_patch(
    aosp_root: Path, report_path: Path, supplied_patch_path: Path | None = None
) -> dict[str, object]:
    require_directory(aosp_root, "AOSP root")
    systemui_root = aosp_root / SYSTEMUI_PROJECT
    require_directory(systemui_root, "frameworks/base project")

    top_level = Path(run_git(systemui_root, "rev-parse", "--show-toplevel")).resolve()
    if top_level != systemui_root.resolve():
        raise PatchError(
            f"frameworks/base git root escaped the selected AOSP checkout: {top_level}"
        )

    revision = run_git(systemui_root, "rev-parse", "HEAD")
    if revision != SYSTEMUI_PROJECT_REVISION:
        raise PatchError(
            "frameworks/base revision drifted: "
            f"observed {revision}, expected {SYSTEMUI_PROJECT_REVISION} ({AOSP_TAG})"
        )

    patch_path = supplied_patch_path or (aosp_root / PATCH_RELATIVE)
    if supplied_patch_path is None and (not patch_path.is_file() or patch_path.is_symlink()):
        patch_path = Path(__file__).resolve().parents[2] / PATCH_RELATIVE
    require_regular(patch_path, "SystemUI compact QS source patch")
    observed_patch_sha256 = sha256_bytes(patch_path.read_bytes())
    if observed_patch_sha256 != PATCH_SHA256:
        raise PatchError(
            "SystemUI compact QS source patch hash changed: "
            f"{observed_patch_sha256}, expected {PATCH_SHA256}"
        )

    source_paths: dict[Path, Path] = {}
    for relative in SOURCE_FILES:
        path = systemui_root / relative
        require_regular(path, f"SystemUI source {relative}")
        source_paths[relative] = path
        observed_blob = run_git(systemui_root, "rev-parse", f"HEAD:{relative}")
        expected_blob = SOURCE_FILES[relative]["blob_sha1"]
        if observed_blob != expected_blob:
            raise PatchError(
                f"SystemUI baseline blob drifted for {relative}: "
                f"{observed_blob}, expected {expected_blob}"
            )

    before_hashes = {
        relative: sha256_bytes(path.read_bytes())
        for relative, path in source_paths.items()
    }
    expected_before = {
        relative: values["before_sha256"] for relative, values in SOURCE_FILES.items()
    }
    expected_after = {
        relative: values["after_sha256"] for relative, values in SOURCE_FILES.items()
    }
    legacy_v1_hashes = legacy_v1_source_hashes()
    alpha2_hashes = alpha2_source_hashes()
    historical_composed_hashes = historical_composed_source_hashes()
    v21_hashes = v21_source_hashes()
    v19_hashes = v19_source_hashes()
    v18_hashes = v18_source_hashes()
    migration: dict[str, object] | None = None
    if before_hashes == expected_before:
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
    elif before_hashes == v21_hashes:
        # V21 left the exact four-file predecessor in the shared AOSP
        # checkout. Require the retained product receipt and immutable
        # predecessor patch bytes before reversing anything. This branch is
        # deliberately separate from V18/V19 because only the Pager
        # postimage distinguishes these states.
        _, v21_raw = validate_v21_receipt(report_path)
        v21_patch_path = resolve_v21_patch(patch_path)
        archived_receipt = archive_legacy_receipt(
            report_path, v21_raw, V21_REPORT_SUFFIX
        )
        reverse_legacy_patch(systemui_root, v21_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified V21 SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v21",
            "legacy_patch": {
                "path": str(V21_RECEIPT_PATCH_RELATIVE),
                "sha256": V21_PATCH_SHA256,
                "archive_path": str(V21_PATCH_RELATIVE),
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(v21_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
        }
    elif before_hashes == v19_hashes:
        # V19 left the exact four-file predecessor in the shared AOSP
        # checkout.  Require its captured receipt and immutable archived patch
        # bytes, then reverse only that exact tuple before applying the current
        # patch.  The V19 branch must precede V18 because the two states share
        # three postimages and differ only in the pager file.
        _, v19_raw = validate_v19_receipt(report_path)
        v19_patch_path = resolve_v19_patch(patch_path)
        archived_receipt = archive_legacy_receipt(
            report_path, v19_raw, V19_REPORT_SUFFIX
        )
        reverse_legacy_patch(systemui_root, v19_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified V19 SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v19",
            "legacy_patch": {
                "path": str(V19_RECEIPT_PATCH_RELATIVE),
                "sha256": V19_PATCH_SHA256,
                "archive_path": str(V19_PATCH_RELATIVE),
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(v19_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
        }
    elif before_hashes == v18_hashes:
        # V18 left the exact four-file predecessor in the shared AOSP
        # checkout.  Require its receipt and immutable archived patch bytes,
        # then reverse only that exact tuple before applying the current patch.
        # This branch intentionally precedes the older three-file migrations;
        # no mixed or partially continuous-corner state is accepted.
        _, v18_raw = validate_v18_receipt(report_path)
        v18_patch_path = resolve_v18_patch(patch_path)
        archived_receipt = archive_legacy_receipt(
            report_path, v18_raw, V18_REPORT_SUFFIX
        )
        reverse_legacy_patch(systemui_root, v18_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified V18 SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v18",
            "legacy_patch": {
                "path": str(V18_RECEIPT_PATCH_RELATIVE),
                "sha256": V18_PATCH_SHA256,
                "archive_path": str(V18_PATCH_RELATIVE),
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(v18_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
        }
    elif before_hashes == historical_composed_hashes:
        # V9 applied the exact three-file compact-QS patch. The current V10
        # contract adds a fourth source file, so require the old receipt, the
        # archived old patch bytes, and the complete four-file state map before
        # reversing anything. This is a bounded migration, not a mixed-state
        # fallback.
        _, historical_raw = validate_historical_composed_receipt(report_path)
        historical_patch_path = resolve_historical_composed_patch(patch_path)
        archived_receipt = archive_legacy_receipt(
            report_path, historical_raw, HISTORICAL_COMPOSED_REPORT_SUFFIX
        )
        reverse_legacy_patch(systemui_root, historical_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified V9 composed SystemUI compact QS patch "
                "did not restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v3-composed",
            "legacy_patch": {
                "path": str(HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE),
                "sha256": HISTORICAL_COMPOSED_PATCH_SHA256,
                "archive_path": str(HISTORICAL_COMPOSED_PATCH_RELATIVE),
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(historical_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
            "fourth_source_preimage_sha256": SOURCE_FILES[
                Path("packages/SystemUI/res/values/dimens.xml")
            ]["before_sha256"],
        }
    elif before_hashes == legacy_v1_hashes:
        # A previous build may have left the exact first-generation patch in
        # the shared checkout.  Tile must still be pristine r4 even though
        # that predecessor touched only two files.  Validate its receipt and
        # patch bytes before touching source; then use git's reverse check at
        # the frameworks/base boundary.  No reset, checkout, or broad cleanup
        # is permitted here because the rest of AOSP may contain unrelated
        # work.
        _, legacy_raw = validate_legacy_receipt(report_path)
        legacy_patch_path = resolve_legacy_patch(patch_path)
        archived_receipt = archive_legacy_receipt(report_path, legacy_raw)
        reverse_legacy_patch(systemui_root, legacy_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified legacy SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        migration = {
            "from": "legacy-v1",
            "legacy_patch": {
                "path": str(LEGACY_PATCH_RELATIVE),
                "sha256": LEGACY_PATCH_SHA256,
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(legacy_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
        }
    elif before_hashes == alpha2_hashes:
        # Alpha2 left the exact current predecessor in QSFragmentCompose and
        # PaginatedGridLayout while Tile remained pristine r4.  The complete
        # three-file tuple and the exact receipt/archived patch are required;
        # accepting the two changed files alone would allow an unrelated Tile
        # state to pass into the current patch.
        _, alpha2_raw = validate_alpha2_receipt(report_path)
        alpha2_patch_path = resolve_alpha2_patch(patch_path)
        archived_receipt = archive_legacy_receipt(
            report_path, alpha2_raw, ALPHA2_REPORT_SUFFIX
        )
        reverse_legacy_patch(systemui_root, alpha2_patch_path)
        before_hashes = {
            relative: sha256_bytes(path.read_bytes())
            for relative, path in source_paths.items()
        }
        if before_hashes != expected_before:
            raise PatchError(
                "reversing the verified Alpha2 SystemUI compact QS patch did not "
                "restore the reviewed current-patch baseline: "
                + json.dumps(
                    {str(relative): before_hashes[relative] for relative in SOURCE_FILES},
                    sort_keys=True,
                )
            )
        patch_command(aosp_root, patch_path, dry_run=True)
        patch_command(aosp_root, patch_path, dry_run=False)
        status = "applied"
        tile_relative = next(
            relative for relative in SOURCE_FILES if relative.name == "Tile.kt"
        )
        migration = {
            "from": "legacy-v2-alpha2",
            "legacy_patch": {
                "path": str(ALPHA2_PATCH_RELATIVE),
                "sha256": ALPHA2_PATCH_SHA256,
            },
            "legacy_receipt": {
                "archive_path": str(archived_receipt.name),
                "sha256": sha256_bytes(alpha2_raw),
            },
            "reverse": "git-apply-reverse-check-p3",
            "tile_pristine_sha256": SOURCE_FILES[tile_relative]["before_sha256"],
        }
    elif before_hashes == expected_after:
        status = "already_applied"
    else:
        details = {
            str(relative): {
                "observed": before_hashes[relative],
                "expected_before": expected_before[relative],
                "expected_after": expected_after[relative],
                "legacy_v1": legacy_v1_hashes[relative],
                "alpha2_predecessor": alpha2_hashes[relative],
                "legacy_v3_composed": historical_composed_hashes.get(relative),
                "legacy_v21": v21_hashes.get(relative),
                "legacy_v19": v19_hashes.get(relative),
                "legacy_v18": v18_hashes.get(relative),
            }
            for relative in SOURCE_FILES
        }
        raise PatchError(
            "SystemUI source has an unknown working-tree state: "
            + json.dumps(details, sort_keys=True)
        )

    after_hashes = {
        relative: sha256_bytes(path.read_bytes())
        for relative, path in source_paths.items()
    }
    if after_hashes != expected_after:
        raise PatchError(
            "SystemUI source hashes after patch do not match the reviewed result: "
            + json.dumps(
                {str(relative): after_hashes[relative] for relative in SOURCE_FILES},
                sort_keys=True,
            )
        )

    record: dict[str, object] = {
        "schema": REPORT_SCHEMA,
        "status": status,
        "aosp_tag": AOSP_TAG,
        "source_project": str(SYSTEMUI_PROJECT),
        "source_project_revision": revision,
        "source_files": [
            {
                "path": str(SYSTEMUI_PROJECT / relative),
                "blob_sha1": values["blob_sha1"],
                "before_sha256": values["before_sha256"],
                "after_sha256": values["after_sha256"],
            }
            for relative, values in SOURCE_FILES.items()
        ],
        "patch": {
            "path": str(PATCH_RELATIVE),
            "sha256": PATCH_SHA256,
        },
        "layout_contract": CURRENT_LAYOUT_CONTRACT,
        "composition": COMPOSITION_CONTRACT,
        "source_inventory_roles": SOURCE_INVENTORY_ROLES,
        "runtime_verified": False,
    }
    if migration is not None:
        record["migration"] = migration
    write_report(report_path, record)
    return record


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Apply the pinned Android 16 r4 compact Quick Settings Compose patch."
    )
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument(
        "--patch",
        type=Path,
        help="source patch path when the product checkout is not adjacent to this helper",
    )
    args = parser.parse_args()
    try:
        record = apply_patch(
            args.aosp_root.resolve(),
            args.report,
            args.patch.resolve() if args.patch is not None else None,
        )
    except PatchError as error:
        raise SystemExit(f"systemui-compact-qs: error: {error}") from error
    print(f"status={record['status']}")
    print(f"source_revision={record['source_project_revision']}")
    print(f"patch_sha256={PATCH_SHA256}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
