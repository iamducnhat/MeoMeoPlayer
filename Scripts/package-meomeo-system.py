#!/usr/bin/env python3
"""Build one self-contained, provenance-checked MeoMeo Android distribution.

The package produced by this script is the input consumed by
``ManagedAndroidSystem.load``.  It deliberately joins two independently
built artifacts only after checking their provenance:

* the Apple Silicon host engine prepared by ``prepare-android-engine.py``;
  or a complete previously validated managed package whose host layer is
  reused without changing its bytes or provenance;
* the Linux AOSP ``meomeo_arm64`` product and its emulator-format images.

The script never downloads AOSP, boots a VM, edits an SDK image, installs a
Google package, or claims that Play Store, Play Integrity, or a game works.
It creates a private package atomically outside ``Documents``.  A failed
package leaves the source inputs untouched and removes only its own staging
directory.
"""

from __future__ import annotations

import argparse
import copy
import ctypes
import datetime as dt
import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import shutil
import stat
import sys
import uuid
from typing import Any, NoReturn
import xml.etree.ElementTree as ET


SYSTEM_SCHEMA = "meomeoplayer.managed-android-system.v1"
GUEST_WRAPPER_SCHEMA = "meomeoplayer.managed-android-guest-provenance.v1"
HOST_WRAPPER_SCHEMA = "meomeoplayer.managed-android-host-provenance.v1"
HOST_RECEIPT_SCHEMA = "meomeoplayer.android-engine-receipt.v1"
HOST_BUILD_SCHEMA = "meomeoplayer.android-engine-build-provenance.v1"
HOST_SOURCE_SCHEMA = "meomeoplayer.android-engine-source-provenance.v1"
GUEST_FORMAT_SCHEMA = "meomeoplayer.emulator-format-provenance.v1"

PRODUCT = "MeoMeoPlayer"
PRODUCT_ID = "meomeo_arm64"
VARIANT = "userdebug"
ABI = "arm64-v8a"
API_LEVEL = 36
IMAGE_PACKAGE = "system-images;android-36;meomeo;arm64-v8a"
PACKAGE_ID = "meomeoplayer;android-16;arm64-v8a"
DISPLAY_NAME = "MeoMeo Android"
# These are emitted by the Android Emulator image export alongside the core
# QEMU images.  They are part of the boot contract, not optional decoration.
# ``system/build.prop`` is flattened to ``build.prop`` in the managed image
# root to match the canonical emulator ZIP layout.
HARD_BOOT_FILE_SPECS = (
    ("verified_boot_params", "VerifiedBootParams.textproto", "VerifiedBootParams.textproto"),
    ("advanced_features", "advancedFeatures.ini", "advancedFeatures.ini"),
    ("encryption_key", "encryptionkey.img", "encryptionkey.img"),
    ("kernel_cmdline", "kernel_cmdline.txt", "kernel_cmdline.txt"),
    ("build_properties", "system/build.prop", "build.prop"),
    ("notice", "NOTICE.txt", "NOTICE.txt"),
)
HARD_BOOT_DIRECTORY_SPEC = ("data", "data")
EMULATOR_ROOT_RELATIVE = PurePosixPath("emulator") / "arm64-v8a"
EMULATOR_INPUT_HASHES_FILENAME = "meomeoplayer-emulator-inputs.sha256"
GUEST_PROVENANCE_FILENAME = "meomeoplayer-provenance.txt"
GUEST_MANIFEST_FILENAME = "meomeoplayer-manifest.lock.xml"
GUEST_SOURCE_HASHES_FILENAME = "meomeoplayer-source.sha256"
GUEST_ARTIFACT_HASHES_FILENAME = "meomeoplayer-artifacts.sha256"
APP_RESOURCE_PROOF_FILENAME = "meomeoplayer-app-resources.json"
AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME = "aosp-only-distribution-audit.json"
AOSP_ONLY_DISTRIBUTION_AUDIT_SCHEMA = "meomeoplayer.aosp-only-distribution-audit.v1"
AOSP_ONLY_DISTRIBUTION_MODE = "AOSP_ONLY"
AOSP_ONLY_GOOGLE_BUNDLE_STATUS = "EXCLUDED_FROM_BUILD"
CANONICAL_APP_MANIFESTS = {
    "home": Path("GuestTools/MeoMeoHome/AndroidManifest.xml"),
    "root": Path(
        "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager/AndroidManifest.xml"
    ),
}
CANONICAL_APP_PACKAGES = {
    "home": "dev.meomeoplayer.home",
    "root": "dev.meomeoplayer.root",
}
# The product browser is a newer optional app role.  Legacy exports remain
# valid without it; once the browser source row and compiled proof are both
# present, the same canonical-manifest and resource gates become mandatory.
CANONICAL_OPTIONAL_APP_MANIFESTS = {
    "browser": Path("GuestTools/MeoMeoBrowser/AndroidManifest.xml"),
}
CANONICAL_OPTIONAL_APP_PACKAGES = {
    "browser": "dev.meomeoplayer.browser",
}
# Exports made before source-manifest provenance was added remain readable only
# through this exact, bounded profile.  This is a compatibility profile for
# existing 0.9.10 exports, not a version supplied by the input receipt.
LEGACY_APP_VERSION_PROFILE = {
    "home": (2026102214, "0.9.10"),
    "root": (2026102301, "0.5.9"),
}
WALLPAPER_RESOURCE_PROOF_FILENAME = "meomeoplayer-wallpaper-resources.json"
SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME = "meomeoplayer-system-apps-modernization.json"
SYSTEM_APPS_MODERNIZATION_SCRIPT_RELATIVE = "GuestOS/apps/apply-system-apps-modernization.py"
SYSTEM_APPS_MODERNIZATION_PROVENANCE_RELATIVE = "GuestOS/apps/system-apps-modernization.provenance.json"
SYSTEM_APPS_MODERNIZATION_REPORT_RELATIVE = ".meomeoplayer-system-apps-modernization.json"
SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256 = "ee9540055df126e133271e49d709f245f24aba662c30fbcad54a57b46785c3b5"
SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256 = "fe12cdd521c4163265b71a86d93c66d2f7653861a04f705471c0bc95fe42c925"
SYSTEM_APPS_MODERNIZATION_RECEIPT_SCHEMA = "meomeo.system-apps-modernization-check.v1"
# The first builds used the helper's short ``preimages.json`` record name.
# Current builds record the repository-pinned manifest name. Keep both exact
# names accepted at the provenance boundary; path and SHA-256 checks remain
# mandatory and the recorded Linux path is never followed on the host.
SYSTEM_APPS_MODERNIZATION_PREIMAGE_MANIFEST_BASENAMES = frozenset(
    {
        "preimages.json",
        Path("GuestOS/apps/pinned-resource-preimages.json").name,
    }
)
SYSTEM_APPS_UI_PATCH_REPORT_FILENAME = "meomeoplayer-system-apps-ui-patches.json"
SYSTEM_APPS_UI_PATCH_SCRIPT_RELATIVE = "GuestOS/apps/apply-system-apps-ui-patches.py"
SYSTEM_APPS_UI_PATCH_PROVENANCE_RELATIVE = "GuestOS/apps/system-apps-ui-patches.provenance.json"
SYSTEM_APPS_UI_PATCH_DESKCLOCK_RELATIVE = "GuestOS/apps/patches/deskclock-meomeoui.patch"
SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_RELATIVE = "GuestOS/apps/patches/documentsui-meomeoui.patch"
SYSTEM_APPS_UI_PATCH_REPORT_RELATIVE = ".meomeoplayer-system-apps-ui-patches.json"
SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256 = "c192ae56a31aa98cae91af22ce480d609caf89153f58f28dd0e7d8009b0ce9a9"
SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256 = "199eafc711438ec555f3d81a05f00ca5497e45e77fa65b5c255369b73a71a4e2"
SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256 = "1f606ea814c7f9580134ffd7dab559d790584117abfe82039d7cd58b2dfa93ff"
SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256 = "33cda744f79b1ac939c6ec5747bdb768ef0ab730b37340ffb68240177a2777c7"
SYSTEM_APPS_UI_PATCH_RECEIPT_SCHEMA = "meomeo.system-apps-ui-patches.v1"
SYSTEM_APPS_UI_PATCH_PROJECT_REVISIONS = {
    "DeskClock": "862d59edb22a4dba31066ece596e87c1cbfe36d0",
    "DocumentsUI": "ca99454776b47322576e6dfb5f00cb778e3b3fd0",
}
SYSTEM_APPS_UI_PATCH_SHARED_UI_SHA256 = {
    "MeoMeoColorMath.java": "cd5f1be8b40ebca86765611d195feb3a67ca268448ffab839779e0d65fde412d",
    "MeoMeoContinuousCornerDrawable.java": "0d83b4b95f2f8cf55fa53c1d62147839efdfd4b738250254b8f5ca1be89cc932",
    "MeoMeoCornerGeometry.java": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    "MeoMeoCornerPath.java": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    "MeoMeoDensity.java": "b0449e6abe29e21da4269799a7da1e6222eeb52eb1d45b0bbd00503517071a8f",
    "MeoMeoDesignTokens.java": "8b97b0b39e53701e76a32e6f8539c259002703540c74a82f16e966e38eafd3d5",
    "MeoMeoIconMetrics.java": "7f5ad165aabb4c4437f830f2634952f9d38a6a5c0e27d3ff9a7a03fd4fe42c5c",
    "MeoMeoMotion.java": "68017508a6c260f4f7e0edd71607ad5102419f47a2046960f9ad7ef3595256ff",
}
# The UI-patch helper records the app-local wrappers separately from the
# shared MeoMeoUI Java foundation. Keep those hashes independently pinned so
# accepting the helper's additional receipt field does not drop wrapper
# provenance validation.
SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256 = {
    "DeskClock": "384033d43482d3ba54f826308c4a440cb9166af0641d540e471345b5922a39f2",
    "DocumentsUI": "b250a4aa259c5cc692b9432c6885d1e432ff60a0c4951c4ae937ce03c16faeab",
}
SYSTEM_APPS_UI_PATCH_ASSET_SHA256 = {
    "clock-regular.svg": "b8c6c2899d2b9af48a55ba02ba6d7faf89b757915772dd24f5397f7b0d02aa5c",
    "folder-simple-regular.svg": "64d0a5a5a35582fc369e5723b6f4095cfa581402d070108ff328befdd29b06d7",
    "LICENSE": "b5b1f1da112d18ea2147decfd48ddc1bf2b5aeb6c265381579340e95b15a2bb2",
}
SAFETY_CENTER_PATCH_RECEIPT_FILENAME = "meomeoplayer-safety-center-patch.json"
SAFETY_CENTER_PATCH_RECEIPT_SCHEMA = "meomeoplayer-guest-safety-center-patch.v1"
PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME = "meomeoplayer-permission-dialog-patch.json"
PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA = "meomeoplayer-guest-permission-dialog-patch.v1"
PERMISSION_DIALOG_STYLES_RELATIVE = "packages/modules/Permission/PermissionController/res/values-v36/styles.xml"
PERMISSION_DIALOG_PATCH_SCRIPT_RELATIVE = "Scripts/patch-guest-permission-dialog.py"
QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME = "meomeoplayer-quickstep-hidden-navigation-patch.json"
QUICKSTEP_NAVIGATION_PATCH_RECEIPT_SCHEMA = "meomeoplayer.quickstep-hidden-navigation-patch.v1"
QUICKSTEP_NAVIGATION_PATCH_RELATIVE = "GuestOS/navigation/quickstep-hidden-navigation.patch"
QUICKSTEP_NAVIGATION_PATCH_SCRIPT_RELATIVE = "GuestOS/navigation/apply-quickstep-hidden-navigation.py"
QUICKSTEP_NAVIGATION_PATCH_REPORT_RELATIVE = ".meomeoplayer-quickstep-hidden-navigation-patch.json"
QUICKSTEP_NAVIGATION_PATCH_REPORT_EXPORT_RELATIVE = QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME
# These values mirror the pinned source contract in
# ``GuestOS/navigation/apply-quickstep-hidden-navigation.py``.  The guest
# builder checks them before compiling, and the packager repeats the checks at
# the relocation boundary so a self-consistent but modified export cannot
# silently become a managed package.
QUICKSTEP_NAVIGATION_PATCH_SHA256 = "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5"
QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256 = "0fcae636eb9cb53c0b66b8359f771517bbc67bdd0b54ea4e0890888d3f55a41d"
QUICKSTEP_NAVIGATION_SOURCE_PROJECT = "packages/apps/Launcher3"
QUICKSTEP_NAVIGATION_SOURCE_FILE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
    "TouchInteractionService.java"
)
QUICKSTEP_NAVIGATION_SOURCE_PROJECT_REVISION = "bbd0e27be08cf2f957b62f5af95669b3203b92a0"
QUICKSTEP_NAVIGATION_SOURCE_PROJECT_TAG_OBJECT = "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
QUICKSTEP_NAVIGATION_SOURCE_BLOB_SHA1 = "1cebd811f9dbc34bfacaf694232b3b6d40a709b8"
QUICKSTEP_NAVIGATION_SOURCE_BEFORE_SHA256 = (
    "326eb47a64d92b5c394e03962220b41545026c9bf04a8eb0a4946f0190102a1b"
)
QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256 = (
    "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
)
QUICKSTEP_NAVIGATION_RECEIPT_KEYS = frozenset(
    {
        "aosp_tag",
        "patch",
        "runtime_verified",
        "schema",
        "source_after_sha256",
        "source_before_sha256",
        "source_blob_sha1",
        "source_file",
        "source_project",
        "source_project_revision",
        "source_project_tag_object",
        "status",
    }
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PREVIOUS_RECEIPT_KEYS = frozenset(
    {"schema", "status", "source_after_sha256", "sha256"}
)
QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME = "meomeoplayer-quickstep-modern-recents-patch.json"
QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_SCHEMA = "meomeoplayer.quickstep-modern-recents-patch.v2"
QUICKSTEP_MODERN_RECENTS_PATCH_RELATIVE = "GuestOS/navigation/quickstep-modern-recents.patch"
QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE = "GuestOS/navigation/quickstep-modern-recents-v12.patch"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_RELATIVE = "GuestOS/navigation/apply-quickstep-modern-recents.py"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_RELATIVE = ".meomeoplayer-quickstep-modern-recents-patch.json"
QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_EXPORT_RELATIVE = QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME
QUICKSTEP_MODERN_RECENTS_PATCH_SHA256 = "0e8afde005e03d51dc23563aea0d5dfb017cf766941c377789d148cc53ec8992"
QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256 = "973d3421ab110de00fc8247a4ac08714a2424c9dd9c1c73956d9b872cd8ec89a"
QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256 = "547cd2ada049fa72cea2be615377d34baa49b963296ef55a8662c3ab14f05b46"
QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT = "packages/apps/Launcher3"
QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION = "bbd0e27be08cf2f957b62f5af95669b3203b92a0"
QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_TAG_OBJECT = "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
QUICKSTEP_MODERN_RECENTS_SHARED_UI_SOURCES = (
    {
        "path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java",
        "sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    },
    {
        "path": "GuestTools/MeoMeoUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java",
        "sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    },
)
QUICKSTEP_MODERN_RECENTS_SOURCE_FILES = (
    {
        "path": "packages/apps/Launcher3/quickstep/res/values/dimens.xml",
        "blob_sha1": "1b0a6ed69516cf11c26a95eafad86b6d39011e8c",
        "before_sha256": "33ca5caf64a8a44e012128be2cd721d820a4f5dab5b7d09e6ded98a2955f5d37",
        "after_sha256": "156ca9c0d9bbfe4892cf5272b8c6028ef9f2e1032233a0744e68ad2938c70f84",
        "v12_after_sha256": "156ca9c0d9bbfe4892cf5272b8c6028ef9f2e1032233a0744e68ad2938c70f84",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/res/values-w225dp/dimens.xml",
        "blob_sha1": None,
        "before_sha256": None,
        "after_sha256": "3554921270318afa51807a5b2769d9f173cabe06ac3332cb4cd17738e3cbebff",
        "v12_after_sha256": "3554921270318afa51807a5b2769d9f173cabe06ac3332cb4cd17738e3cbebff",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/MeoMeoRecentsGeometry.kt",
        "blob_sha1": None,
        "before_sha256": None,
        "after_sha256": "8d6759355c818e06ba808d9b032d0a32d7112e9d6c7a0ece3a19c4a88495ce4d",
        "v12_after_sha256": "80fb9ec6b4300d3a566cfd5ea318b0a22499f1ea894a2aee5eec021e1e48ad81",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/task/thumbnail/TaskContentView.kt",
        "blob_sha1": "dabb20b92d21ed1dfb5c41e99785544dddc80302",
        "before_sha256": "9c9c835d2f5e7f869dbdc85cf5747621e575df6d531bcb887d61e7a8bda465d8",
        "after_sha256": "a9c80b62a78edc2f97dd84aebea961f74a8aa81564e8a60059cab7fdf9c4965d",
        "v12_after_sha256": "a9c80b62a78edc2f97dd84aebea961f74a8aa81564e8a60059cab7fdf9c4965d",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/task/thumbnail/TaskThumbnailView.kt",
        "blob_sha1": "b6928ae67b1d48ebb9df88a9d4b13ddfae56d7ea",
        "before_sha256": "3cda99dccfd26828e32461a726fd5cd72aae09fc6fc0ecb799b3c2d9461f8ba4",
        "after_sha256": "37cf75bc3d470de3f0a66690fa529621724496aa61b4e9971ff7a7643341eb12",
        "v12_after_sha256": "37cf75bc3d470de3f0a66690fa529621724496aa61b4e9971ff7a7643341eb12",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskMenuView.kt",
        "blob_sha1": "da61ab1739a751dc9aee525c206a05a7ec7fad8d",
        "before_sha256": "6a9bf7112ca58d0de2d80d6a4dbfb9ebaf4174bd4753a2dddab1e405526ae384",
        "after_sha256": "198d6ed812aeebbcd77fc6b14ca3017e61a0bce98e3010980f023f2feaee536c",
        "v12_after_sha256": "198d6ed812aeebbcd77fc6b14ca3017e61a0bce98e3010980f023f2feaee536c",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskThumbnailViewDeprecated.java",
        "blob_sha1": "a39100ebc2af1fe135a46fc1b15fba207e447eee",
        "before_sha256": "2f9ed587bab426395830ad11882b96816608bbc379ccfadfb18ebe50e0ad40a7",
        "after_sha256": "0a4b2d35639ef7da27ba07d22cf9440992b9d6f459ea78c72e44e6273bfa96db",
        "v12_after_sha256": "0a4b2d35639ef7da27ba07d22cf9440992b9d6f459ea78c72e44e6273bfa96db",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java",
        "blob_sha1": None,
        "before_sha256": None,
        "after_sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
        "v12_after_sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    },
    {
        "path": "packages/apps/Launcher3/quickstep/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java",
        "blob_sha1": None,
        "before_sha256": None,
        "after_sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
        "v12_after_sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    },
    {
        "path": "packages/apps/Launcher3/res/values/styles.xml",
        "blob_sha1": "e6eb8313a77153529e61a1d9bc5d71380a0ba276",
        "before_sha256": "a8339af720af9e3bf0ec587f209ba25cc2103a5b7f8f40242287905d1702a7a4",
        "after_sha256": "69934d90740a1a69e78052833050db5b1d28bc212fcab6bd140312be61b94e62",
        "v12_after_sha256": None,
    },
)
QUICKSTEP_MODERN_RECENTS_SCOPE = {
    "actual_quickstep_task_cards": True,
    "actual_snapshot_thumbnails": True,
    "actual_task_action_popup": True,
    "task_stack_snapshot_binding_launch_dismiss_switch_preserved": True,
    "continuous_corner_smoothing": 0.60,
    "compact_max_width_dp": 225,
    "compact_font_scale_threshold": 1.5,
    "font_scale_mutated_or_clamped": False,
    "platform_touch_target_shrunk": False,
    "activity_root_clipped": False,
    "software_rendering_requested": False,
    "fallback_recents_opaque_material_surface": True,
    "fallback_recents_dynamic_light_dark_surface": True,
    "fallback_recents_home_state_unchanged": True,
    "fallback_recents_empty_state_semantics_preserved": True,
    "non_finite_corner_radius_sanitized": True,
}
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-quickstep-landscape-recents-balance.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.quickstep-landscape-recents-balance.v3"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-balance.patch"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/navigation/apply-quickstep-landscape-recents-balance.py"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-balance.provenance.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-quickstep-landscape-recents-balance.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_EXPORT_RELATIVE = (
    QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256 = (
    "5841f7fbabacc896d2a6694ed61db787a43c578c6639f7af8d4f1138ceeb7791"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256 = (
    "1a5c60a27e828223dcedf906a66af76bde018fab2e5ac2c23ba6b561837c45f8"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256 = (
    "06663953165b2a25a743f956dec2bd6d9b24c00436c406aaed333acda80a3a84"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SCRIPT_SHA256 = (
    "5bcb3b46c98080ec15d33337255e6502e6a93c57280c6e64668bb38957745f53"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256 = (
    "8b180ac982685337cd592d0f7c6c2e36882a3afbe7fb51888e2ab2c88140f0e6"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PROVENANCE_SHA256 = (
    "8860e15e0e35e36a3450526b966ac24a7aad67977d8e617ae5b7ddd2555da010"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256 = (
    "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256 = (
    "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_PREIMAGE_SHA256 = (
    "a645c90440dde38ac75abc443370ab44ca617026c16b9fa68dc58c87775f2f07"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256 = (
    "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/TaskView.kt"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256 = (
    "015848a01f86a2bcf1279bf0252e870a1f5053a77ae3a5a70fad320015286677"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256 = (
    "7d3ffb99905ecb21bdb7eb54b3465033f92096f2b13e3c48174b0ead459de91e"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/ClearAllButton.kt"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256 = (
    "cd26c97652b4bcf5cb75afcbf1eb5846c1e9838f4bff1de60741f039c4338e7a"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256 = (
    "56414bd06ee7fe5d0eff232c8a40d76afcbd012babb0b9b3af67a8569790ff3e"
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_POLICY = {
    "show_as_grid_required": True,
    "grid_only_required": True,
    "tablet_required": True,
    "landscape_required": True,
    "large_task_disables_balance": True,
    "group_must_fit_grid": True,
    "phone_portrait_density_font_scale_unchanged": True,
    "snapped_and_clear_all_reference_edges_shift_together": True,
}
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-quickstep-landscape-recents-diagnostics.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.quickstep-landscape-recents-diagnostics.v1"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-diagnostics.patch"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-diagnostics-v1.patch"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/navigation/apply-quickstep-landscape-recents-diagnostics.py"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_RELATIVE = (
    "GuestOS/navigation/quickstep-landscape-recents-diagnostics.provenance.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-quickstep-landscape-recents-diagnostics.json"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_EXPORT_RELATIVE = (
    QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256 = (
    "d30fedb2c5a178ff968abaef25b60a8db0f68254889ff5cb74c7bf29068bff82"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256 = (
    "146d58f34a569e84801d8c818f7478852897b6af2938e2c821acd620c1fc01f7"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256 = (
    "9944924819ac717e7cb831f6385669d2e1630f170437666a586fd14a61489f2c"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SCRIPT_SHA256 = (
    "a0d3b7c6de01cbe714e436773648bece8ec6393d708080a93d97fa6f90d4ef2a"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256 = (
    "1e945520194bb12d1faf9441f21e0db70ebdb038703633d7664f99ea64f78a9a"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PROVENANCE_SHA256 = (
    "bf706d0e1849a234e7d3858164d72de3e440698ff0a421d211f06ef1218a2758"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/views/RecentsView.java"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256 = (
    "f73b0fa99b3dbfb0e94a5aa6b5932f6df0a5bcca99c53af40f1562a022122196"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256 = (
    "5fa57954b14955659b2a08678ea08170dd63b6f18d5894eca9d85ec9c1144029"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256 = (
    "2909059f9a47607c7af1eb6ef94c459b77241a35b6c00c5a02fd4db715771a90"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_POSTIMAGE_SHA256 = (
    "bfd05bf462bc2eb0502cc03263e44c804404d796ac42a04c33ef254f3bdbd223"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/TouchInteractionService.java"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PREIMAGE_SHA256 = (
    "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256 = (
    "0fbdeb8b96547dd1a8f5408ba48e8e03911b81c98c8a18f0b658b3504ec164cc"
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_POLICY = {
    "entrypoint": "TouchInteractionService.dump(FileDescriptor, PrintWriter, String[])",
    "on_demand_only": True,
    "continuous_logging": False,
    "layout_mutation": False,
    "runtime_claim": False,
    "build_claim": False,
}
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-quickstep-config-preload-readiness-patch.json"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.quickstep-config-preload-readiness-patch.v8"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE = (
    "GuestOS/navigation/quickstep-config-preload-readiness.patch"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/navigation/apply-quickstep-config-preload-readiness.py"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE = (
    "GuestOS/navigation/quickstep-config-preload-readiness.provenance.json"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-quickstep-config-preload-readiness-patch.json"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_EXPORT_RELATIVE = (
    QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256 = (
    "1a31600b8746e22d984a1dd47ecba5886f00fb6f7419d8ae0a9f5a2b4b6ad16e"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256 = (
    "dbf0760d7465504e6e5ad3ca14ed03fbbb0ad67e303961c34987f1343eed579c"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256 = (
    "42b7767113b7ca0bfe876acf3488e08febe9fd47f8402233e8eac981b907ed14"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SCHEMA = (
    "meomeoplayer.quickstep-config-preload-readiness-provenance.v8"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT = "packages/apps/Launcher3"
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_REVISION = (
    "bbd0e27be08cf2f957b62f5af95669b3203b92a0"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_TAG_OBJECT = (
    "d4462e983b65f0eed7c570b70b2ce172bfc8ad7e"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILE = (
    "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
    "TouchInteractionService.java"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_BLOB_SHA1 = (
    "1cebd811f9dbc34bfacaf694232b3b6d40a709b8"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_BEFORE_SHA256 = (
    "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_AFTER_SHA256 = (
    "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILES = (
    {
        "path": (
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
            "util/ActivityPreloadUtil.kt"
        ),
        "blob_sha1": "8110f27da613cb8e2715fe75a589b44bb3321850",
        "before_sha256": (
            "7a277481790455ec61bac38b01da0f2b0d733010d277e9bb23a88d84bde7991a"
        ),
        "after_sha256": (
            "b043614d4bcbcc47345ddcbd2cb9dafe44a396fc69875362960124a89e171122"
        ),
    },
    {
        "path": (
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
            "OverviewCommandHelper.kt"
        ),
        "blob_sha1": "d32e1226ef3988f4b6329542f9445ff8cfcaf0a9",
        "before_sha256": (
            "a470ee93f6a780c6b425c5c0a7a048663cea1710be946696ffcfdd70a7191169"
        ),
        "after_sha256": (
            "46655537353915d506114f5ccfa573fd95ec70410e6de5790f793a4bd62685c9"
        ),
    },
    {
        "path": QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILE,
        "blob_sha1": "1cebd811f9dbc34bfacaf694232b3b6d40a709b8",
        "before_sha256": (
            "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
        ),
        "after_sha256": (
            "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
        ),
    },
    {
        "path": (
            "packages/apps/Launcher3/quickstep/src/com/android/quickstep/"
            "AbsSwipeUpHandler.java"
        ),
        "blob_sha1": "cac4a95ded0bf599c855f45a09e8015be00a4d52",
        "before_sha256": (
            "353ae952f6d1e90413cffc48cb4a1fe1794a593e8fd82891f8b1694ed5bfb44c"
        ),
        "after_sha256": (
            "34fe9ee871460feb46f941b420666a464d7554956e5b31d1b8336dd24b6a7187"
        ),
    },
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_COMPOSITION = {
    "required_previous_helper": {
        "path": "GuestOS/navigation/apply-quickstep-hidden-navigation.py",
        "sha256": (
            "0fcae636eb9cb53c0b66b8359f771517bbc67bdd0b54ea4e0890888d3f55a41d"
        ),
    },
    "required_previous_patch": {
        "path": "GuestOS/navigation/quickstep-hidden-navigation.patch",
        "sha256": (
            "bc1d3e7cef950566150cc84de250329450afb67816ff052a5c4231513c6129e5"
        ),
    },
    "required_previous_source_sha256": (
        "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
    ),
    "required_previous_receipt": {
        "schema": "meomeoplayer.quickstep-hidden-navigation-patch.v1",
        "keys": [
            "aosp_tag",
            "patch",
            "runtime_verified",
            "schema",
            "source_after_sha256",
            "source_before_sha256",
            "source_blob_sha1",
            "source_file",
            "source_project",
            "source_project_revision",
            "source_project_tag_object",
            "status",
        ],
        "status": ["applied", "already_applied"],
        "source_after_sha256": (
            "3cac74ac934a10e512aee9ab4598d5e953fb32de73660f748eb15e062a1ee2ea"
        ),
        "runtime_verified": False,
        "explicit_argument": "--previous-report",
        "dynamic_report_hash_not_pinned": True,
    },
    "combined_source_after_sha256": (
        "e9bd91c6abb3b2d313a4011d8c7ef6408c0a006e827a5090e774d0153981aa45"
    ),
}
QUICKSTEP_CONFIG_PRELOAD_READINESS_SCOPE = {
    "dedicated_config_preload_path": (
        "only unhandled density/font-scale RecentsActivity path"
    ),
    "boot_home_overview_gate_preserved_outside_config_path": True,
    "readiness_callback": "ContextTracker reports a different RecentsActivity container with matching density/fontScale",
    "replacement_started_event": (
        "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
    ),
    "replacement_container_started_required": True,
    "same_container_is_never_ready": True,
    "direct_state_recheck": True,
    "configuration_recreation_preserves_animation_handler": True,
    "ordinary_destroy_invalidates_animation_handler": True,
    "destroy_classification_log": (
        "AbsSwipeUpHandler changingConfigurations/handlerPreserved"
    ),
    "rapid_configuration_updates_retarget_pending": True,
    "generation_diagnostics": True,
    "existing_command_timeout_ms": 5000,
    "arbitrary_delay_poll_retry": False,
    "runtime_cached_process_behavior_masked": False,
    "runtime_mutation_or_tested": False,
    "pending_overview_command_uses_native_foreground_request": True,
    "native_foreground_request_waits_for_latest_generation": True,
    "blind_recents_activity_recreate": False,
    "existing_lifecycle_path": [
        "src/com/android/launcher3/BaseActivity.java",
        "src/com/android/launcher3/util/ContextTracker.java",
        "quickstep/src/com/android/quickstep/BaseContainerInterface.java",
        "quickstep/src/com/android/quickstep/FallbackActivityInterface.java",
        "quickstep/src/com/android/quickstep/RecentsActivity.java",
        "quickstep/src/com/android/quickstep/views/RecentsViewContainer.java",
        "quickstep/src/com/android/quickstep/OverviewComponentObserver.java",
        "quickstep/src/com/android/quickstep/TouchInteractionService.java",
        "quickstep/src/com/android/quickstep/util/ContextInitListener.java",
        "quickstep/src/com/android/quickstep/util/ActivityPreloadUtil.kt",
        "quickstep/src/com/android/quickstep/OverviewCommandHelper.kt",
    ],
}
QUICKSTEP_CONFIG_PRELOAD_READINESS_CONFIG_CHANGE_PRELOAD = {
    "activity": "com.android.quickstep.RecentsActivity",
    "configuration_bits_hex": {
        "density": "0x1000",
        "fontScale": "0x40000000",
    },
    "preload_entrypoint": "ActivityPreloadUtil.preloadOverviewForTISConfigChange",
    "trigger": "RecentsActivity with unhandled CONFIG_DENSITY or CONFIG_FONT_SCALE",
    "existing_preload_guards_preserved": [
        "user_unlocked",
        "device_state_user_unlocked",
        "restore_pending",
        "setup_in_progress",
        "UI_HELPER_EXECUTOR",
    ],
    "first_boot_home_overview_gate": {
        "bypass": "only dedicated unhandled density/font-scale TIS path",
        "initialization_and_suw_paths_preserved": True,
    },
    "old_container_ignored": False,
    "new_container_required": True,
    "replacement_container_started_required": True,
    "same_container_is_never_ready": True,
    "matching_configuration_required": True,
    "direct_state_recheck": True,
    "configuration_recreation_preserves_animation_handler": True,
    "ordinary_destroy_invalidates_animation_handler": True,
    "destroy_classification_log": (
        "AbsSwipeUpHandler changingConfigurations/handlerPreserved"
    ),
    "rapid_configuration_updates_retarget_pending": True,
    "framework_cached_process_skip_masked": False,
    "replacement_started_event": (
        "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
    ),
}
QUICKSTEP_CONFIG_PRELOAD_READINESS_READINESS_GATE = {
    "activity_creation_source": "ContextTracker via ContextInitListener",
    "replacement_started_event": (
        "RecentsViewContainer.addEventCallback(BaseActivity.EVENT_STARTED)"
    ),
    "pending_command_source": (
        "OverviewCommandHelper.executeWhenRecentsIsNotVisible"
    ),
    "old_container_identity_ignored": False,
    "new_container_identity_required": True,
    "replacement_container_started_required": True,
    "same_container_is_never_ready": True,
    "expected_density_font_scale_required": True,
    "direct_state_recheck": True,
    "configuration_recreation_preserves_animation_handler": True,
    "ordinary_destroy_invalidates_animation_handler": True,
    "rapid_configuration_updates_retarget_pending": True,
    "generation_diagnostics": True,
    "existing_command_timeout_ms": 5000,
    "existing_command_cancellation_removes_callback": True,
    "arbitrary_delay_poll_retry": False,
    "runtime_process_cache_skip_requires_runtime_diagnosis": True,
}
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_INVENTORY_ROLES = {
    "patch": "quickstep-config-preload-readiness-patch",
    "helper": "quickstep-config-preload-readiness-patch-script",
    "provenance": "quickstep-config-preload-readiness-provenance",
    "checkout_report": "quickstep-config-preload-readiness-patch-report",
    "exported_report": "quickstep-config-preload-readiness-patch-report-export",
}
SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME = "meomeoplayer-systemui-compact-qs-patch.json"
SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_SCHEMA = "meomeoplayer.android16-systemui-compact-qs-patch.v1"
SYSTEMUI_COMPACT_QS_PROVENANCE_SCHEMA = (
    "meomeoplayer.android16-systemui-compact-qs-provenance.v2"
)
SYSTEMUI_COMPACT_QS_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
)
SYSTEMUI_COMPACT_QS_V18_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v18.patch"
)
SYSTEMUI_COMPACT_QS_V19_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-v19.patch"
)
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE = "GuestOS/systemui/apply-compact-qs-patch.py"
SYSTEMUI_COMPACT_QS_PATCH_REPORT_RELATIVE = ".meomeoplayer-systemui-compact-qs-patch.json"
SYSTEMUI_COMPACT_QS_PATCH_REPORT_EXPORT_RELATIVE = SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME
SYSTEMUI_COMPACT_QS_PATCH_SHA256 = "0deab4275ccc2c333c0a1562c944ee629371af4f31138ff508a6aaadc90ad5c7"
SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256 = (
    "c4adce95ad5e12c51b21f1d6006a3b83ba566060d456bb6be072b0ce853dba16"
)
SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256 = (
    "535ddb0728214c1254b0d0be929e1c0d646db4b69fbcca3cb4034e91ce56f1f8"
)
SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256 = "128d1cf359ff4b9cbd36b706919f8c465df9bd53ad4191e19bbf80ac7ea29bb1"
SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE = (
    "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json"
)
SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256 = "4a4db66aa1f6a22497400a715704501286bb9cdd595d0f17d0ed1546211da7f9"
SYSTEMUI_COMPACT_QS_LEGACY_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-legacy.patch"
)
SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256 = (
    "eedb10af4e8df369a8aeaea7eda8cb2fb75007d1754f83911ac8d6c14556e43a"
)
SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-alpha2.patch"
)
SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256 = (
    "a5938a64057fec6eeb6ae0a83e17b368968888471c7201799dadfa11db34cfd5"
)
SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_RELATIVE = (
    "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-alpha2.json"
)
SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256 = (
    "1d0f96045afad6af30ae1ecd78a0c72e00bf8e4df9ca54069e5815ae40da41e9"
)
SYSTEMUI_OVERLAY_VALIDATOR_RELATIVE = "GuestOS/systemui/validate-overlay.py"
SYSTEMUI_OVERLAY_VALIDATOR_SHA256 = (
    "e3d78479409d0c001e4f207f74dcfaf0d7d3fa8856245c72a3f0510aff4ce3ab"
)
SYSTEMUI_COMPACT_QS_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
SYSTEMUI_COMPACT_QS_SOURCE_FILES = (
    {
        "path": (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/"
            "composefragment/QSFragmentCompose.kt"
        ),
        "blob_sha1": "b32d7ad9654f1d9ff0dab9e57871402ea9e0f846",
        "before_sha256": "9bdf9431e3b642141294b8757a415489a08c5209f4d24b781d594d154208ff24",
        "after_sha256": "95d04d049fdc5dc693ec9e9d8e11995e61cbd0bcc1dd5d504f1c438c5a714a7d",
    },
    {
        "path": (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/"
            "panels/ui/compose/PaginatedGridLayout.kt"
        ),
        "blob_sha1": "899cf6bdddefe8ae2874ebbfce2424c517310572",
        "before_sha256": "4e515da296cd5358ca961cace6255ffc1b927b4b1db4b99b023d4a1f478fd245",
        "after_sha256": "ba192ee35a4cda47c1c51f8c92ae1167d551df3fbfb6f215ff7fc001fe6a4b3c",
    },
    {
        "path": (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/"
            "panels/ui/compose/infinitegrid/Tile.kt"
        ),
        "blob_sha1": "1d254bff91a38ef492e19193fbbd226d3871fc9e",
        "before_sha256": "f343189ba5aa42cbf39d26723dc386cbccd115ea75c4c536abcad2d07b123e9e",
        "after_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
    },
    {
        "path": "frameworks/base/packages/SystemUI/res/values/dimens.xml",
        "blob_sha1": "db7d27110a888627d97a58f4f790062a4185ed8b",
        "before_sha256": "cf3403d84e5bb30680a60018f10914bb9c047c62de1417435de0de88d58c427d",
        "after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a",
    },
)
SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT = {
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
SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT = {
    "required_order": [
        "volume-panel-accessibility",
        "compact-qs",
        "compact-notification-width",
        "continuous-corners",
    ],
    "continuous_corners_tile_contract": {
        "patch_sha256": "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2",
        "path": (
            "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/"
            "panels/ui/compose/infinitegrid/Tile.kt"
        ),
        "preimage_sha256": "4904306d1a76e54d4f06d8aede3d4e51f1b803fed5a968d396dbd91968a090f2",
        "postimage_sha256": "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d",
    },
    "unknown_or_mixed_state": "reject",
    "forward_reverse_fuzz": 0,
}
SYSTEMUI_COMPACT_QS_SCOPE = {
    "adaptive_tile_height": True,
    "font_scale_clamped": False,
    "density_overridden": False,
    "interaction_target_changed": False,
    "renderer_changed": False,
    "compact_spacing_changed": True,
    "compact_brightness_thumb_height_changed": True,
}
SYSTEMUI_COMPACT_QS_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-qs-patch",
    "helper": "systemui-compact-qs-patch-script",
    "checkout_report": "systemui-compact-qs-patch-report",
    "exported_report": "systemui-compact-qs-patch-report-export",
}
SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME = "meomeoplayer-systemui-statusbar-battery-patch.json"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA = "meomeoplayer.android16-systemui-statusbar-battery-patch.v1"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
)
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE = "GuestOS/systemui/apply-statusbar-battery-patch.py"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_RELATIVE = ".meomeoplayer-systemui-statusbar-battery-patch.json"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_EXPORT_RELATIVE = SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256 = "e87fb891d03680b33260ec62780da986beeb5ce7ba65910d47842765ff3676f5"
SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256 = "304c9164f3a1831b0593c4dab6d3982c8c1444396a2d2984fed36e2354a28d0b"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION = "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_FILE = (
    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/pipeline/battery/ui/"
    "viewmodel/BatteryViewModel.kt"
)
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BLOB_SHA1 = "06040fa8971613f0f4a4e037bc7b5731db99304b"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BEFORE_SHA256 = "9e31c70b48f82b4067bac16addfad6dd615741e13fa283ab8349bc841c93d749"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_AFTER_SHA256 = "850ce788ea66e9fe2f061a6ef8dec8a5a887a18a4f4d19f54e2faa3d43b726e7"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-statusbar-battery-patch",
    "helper": "systemui-statusbar-battery-patch-script",
    "checkout_report": "systemui-statusbar-battery-patch-report",
    "exported_report": "systemui-statusbar-battery-patch-report-export",
}
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME = "meomeoplayer-systemui-compact-notification-width-patch.json"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA = "meomeoplayer.android16-systemui-compact-notification-width-patch.v1"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/systemui/apply-compact-notification-width-patch.py"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-systemui-compact-notification-width-patch.json"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_EXPORT_RELATIVE = (
    SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256 = (
    "a5614f323fc4d8a413a615c2e8a9ca0d693e2d809ce10992a559f9be2246723a"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256 = (
    "3bf7acd6732469b1f5c7faad986acdfab3316a0710c8b1d738a21bbbeb577350"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_FILE = (
    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/"
    "notification/stack/NotificationStackScrollLayout.java"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BLOB_SHA1 = (
    "8ce2b5f637a1810c46e8f54b30d3a1d611ca1293"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BEFORE_SHA256 = (
    "a214a9c99ddcaf19d89933b145225cc57f843eeed4139455563eee6f25268970"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_AFTER_SHA256 = (
    "2d639edb9b8639238c27da11e204647329b8d89df0f00c2d9b81fdc020812cda"
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_CONTRACT = {
    "consumer": "NotificationStackScrollLayout.updateSidePadding",
    "resource": "config_skinnyNotifsInLandscape",
    "compact_landscape_value": False,
    "regular_landscape_value": True,
    "wide_landscape_value": False,
    "false_behavior": "mMinimumPaddings",
    "split_shade_enabled": False,
    "font_scale_clamped": False,
    "interaction_target_floor_dp": 48,
    "renderer_changed": False,
}
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-notification-width-patch",
    "helper": "systemui-compact-notification-width-patch-script",
    "checkout_report": "systemui-compact-notification-width-patch-report",
    "exported_report": "systemui-compact-notification-width-patch-report-export",
}
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-finite-qs-expansion-patch.json"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-finite-qs-expansion-patch.v2"
)
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-finite-qs-expansion-patch.v1"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion.patch"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/systemui/apply-finite-qs-expansion-patch.py"
)
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_RELATIVE = (
    "GuestOS/systemui/provenance/android-16.0.0_r4-finite-qs-expansion.json"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-systemui-finite-qs-expansion-patch.json"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_EXPORT_RELATIVE = (
    SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256 = (
    "e64ed77020bde5f47e9c8b5d28588209db5de1b599d6c5c2dea85e672cd34fb5"
)
SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256 = (
    "b98733f03d1ab72df71ea40932a285551a4e23f8293bc094897e700ce97741a2"
)
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256 = (
    "0e5f737bf5bbc183c673d695b0184618a7da1e57af471c383c13849d0d2534b0"
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_FILE = (
    "frameworks/base/packages/SystemUI/src/com/android/systemui/shade/"
    "QuickSettingsControllerImpl.java"
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BLOB_SHA1 = (
    "9391d2785473e75e3ecade6605043cda83bfe227"
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BEFORE_SHA256 = (
    "05f36a630af185097361dcf1b61d59f1be7c024ee8800dac62ef36f71fb043ee"
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_AFTER_SHA256 = (
    "056d7e7d7a5c8f066875efad4b8949b4af1c8a4161ba5bb208fffec40a64cb6b"
)
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SHA256 = (
    "67d798e7646f91a1eeb25b68d1ada1b3ef09cec6d71981a6736d78ad18fa7fa6"
)
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SCRIPT_SHA256 = (
    "0f96a142d3be24f6b6287360667c963f39bf5fa8d7a2f6812e273b1fa6fed317"
)
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PROVENANCE_SHA256 = (
    "826d352df3bc283c159433013fb8a28888da32e49478f41373cac06d4e20e308"
)
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256 = (
    "2d2393c8e57ba4ce43d38ed64bd644c552e1320049c6ae25f3b9e8afa58284ce"
)
SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION_PATCH_SHA256 = (
    "8c4142f04e31f988ac480b3f93249af3ee1ce3ce83ca9208727950d9fee849ff"
)
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SHA256 = (
    "b21f172aeaff9266c2f2a79bed619b14578efaa8461057deb6252aef7f51ff40"
)
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SCRIPT_SHA256 = (
    "09e453e1378fa8271978362a5733fcbbb671cd8830fe5198019fb925ab414d76"
)
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PROVENANCE_SHA256 = (
    "f43b0d0f10fc9f0fd242619c6bbfd33a4c0faea83d66105ddd6899c1cc48044c"
)
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_SOURCE_AFTER_SHA256 = (
    "d83c0d2e9df60c4d1a1dde496a19006cce6b2aea60f5ac9acdc4241bffa1da39"
)
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_CONTRACT = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction and setExpansionHeight",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": (
        "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0"
    ),
    "expanded_outer_shade_result": (
        "1 only when maxHeight > 0, mShadeExpandedFraction > 0, mShadeExpandedHeight > 0, (mShadeExpandedFraction >= 1 or isExpandImmediate), and not mAnimatingHiddenFromCollapsed"
    ),
    "zero_length_logical_qs_expansion": (
        "promote only when maxHeight > 0 and shade is fully expanded (fraction >= 1) or isExpandImmediate, with positive shade height"
    ),
    "zero_length_logical_qs_collapse": (
        "collapse when the outer shade is closed or the zero-range expansion intent is absent"
    ),
    "equal_height_state_recomputed": True,
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": (
        "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)"
    ),
    "positive_range_state_transition_unchanged": True,
    "overscroll_guard_unchanged": True,
    "doze_guard_unchanged": True,
    "animating_away_guard_unchanged": True,
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "renderer_changed": False,
}
SYSTEMUI_FINITE_QS_EXPANSION_CONTRACT = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction and setExpansionHeight",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": (
        "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0"
    ),
    "expanded_outer_shade_result": (
        "1 only when maxHeight > 0, mShadeExpandedFraction > 0, mShadeExpandedHeight > 0, (mShadeExpandedFraction >= 1 or isExpandImmediate), and not mAnimatingHiddenFromCollapsed"
    ),
    "zero_length_logical_qs_expansion": (
        "promote only when maxHeight > 0 and shade is fully expanded (fraction >= 1) or isExpandImmediate, with positive shade height"
    ),
    "zero_length_logical_qs_collapse": (
        "collapse when the outer shade is closed or the zero-range expansion intent is absent"
    ),
    "equal_height_state_recomputed": True,
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": (
        "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)"
    ),
    "positive_range_state_transition_unchanged": True,
    "overscroll_guard_unchanged": True,
    "doze_guard_unchanged": True,
    "animating_away_guard_unchanged": True,
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "finite_height_invariant": True,
    "nonfinite_height_policy": "NaN or infinity uses the full zero-range max, otherwise the finite current height or min height",
    "nonfinite_positive_range_fraction": "0",
    "renderer_changed": False,
}
SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_CONTRACT = {
    "consumer": "QuickSettingsControllerImpl.computeExpansionFraction",
    "zero_length_range_guard": "mMaxExpansionHeight - mMinExpansionHeight <= 0",
    "collapsed_outer_shade_result": (
        "0 when mShadeExpandedFraction <= 0 or mShadeExpandedHeight <= 0"
    ),
    "expanded_outer_shade_result": (
        "1 when mShadeExpandedFraction > 0 and mShadeExpandedHeight > 0"
    ),
    "hidden_animation_result": "0 before zero-length range guard",
    "positive_range_expression": (
        "Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange)"
    ),
    "normal_range_unchanged": True,
    "font_scale_clamped": False,
    "renderer_changed": False,
}
SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION = {
    "legacy_source_after_sha256": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256,
    "patch_sha256": SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION_PATCH_SHA256,
    "predecessor_source_after_sha256": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_SOURCE_AFTER_SHA256,
    "predecessor_patch_sha256": "f22b496179a8e617bb0ac0bf822f7e1e21db99f84f4c6d72819e4d09ccf282ff",
    "strict": True,
}
SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_MIGRATION = {
    "legacy_source_after_sha256": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256,
    "patch_sha256": SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION_PATCH_SHA256,
    "strict": True,
}
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-finite-qs-expansion-patch",
    "helper": "systemui-finite-qs-expansion-patch-script",
    "checkout_report": "systemui-finite-qs-expansion-patch-report",
    "exported_report": "systemui-finite-qs-expansion-patch-report-export",
}
SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SOURCE_ROLE = (
    "systemui-finite-qs-expansion-provenance"
)
WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME = "meomeoplayer-wms-boot-lock-patch.json"
WMS_BOOT_LOCK_PATCH_RECEIPT_SCHEMA = "meomeoplayer.wms-boot-lock-patch.v1"
WMS_BOOT_LOCK_PATCH_RELATIVE = "GuestOS/patches/new0012-wms-boot-lock.patch"
WMS_BOOT_LOCK_PATCH_SCRIPT_RELATIVE = "GuestOS/patches/apply-wms-boot-lock-patch.py"
WMS_BOOT_LOCK_PROVENANCE_RELATIVE = "GuestOS/patches/new0012-wms-boot-lock.provenance.json"
WMS_BOOT_LOCK_PATCH_REPORT_RELATIVE = ".meomeoplayer-wms-boot-lock-patch.json"
WMS_BOOT_LOCK_PATCH_REPORT_EXPORT_RELATIVE = WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME
WMS_BOOT_LOCK_PATCH_SHA256 = (
    "1a133b7b66f80561efc7b0272e94dde2a8a2bbd16005891a2e4a5152a956dec6"
)
WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256 = (
    "815510de17445e55083470ad556348391e8cb1d3ae17363f4b45ffe95b52e2cb"
)
WMS_BOOT_LOCK_PROVENANCE_SHA256 = (
    "2116ebd6994937839caaff304f8c3ab3dbf1ee0824db176d6a71677e96d398b6"
)
WMS_BOOT_LOCK_SOURCE_PROJECT = "frameworks/base"
WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
WMS_BOOT_LOCK_SOURCE_FILE = (
    "frameworks/base/services/core/java/com/android/server/wm/WindowManagerService.java"
)
WMS_BOOT_LOCK_SOURCE_BLOB_SHA1 = "686a2208a14ea8c52697a9cc6185d727150aba4b"
WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256 = (
    "a4f3890b225a6a1d5b6376d659caf353f55c37549185413ab2ce90f9009f1c4e"
)
WMS_BOOT_LOCK_SOURCE_AFTER_SHA256 = (
    "0efe9616350e71c57a03efc1ba7db95399bb71c08874a4967f02bf8273a70df1"
)
WMS_BOOT_LOCK_DESIGN = {
    "global_lock_held_during_surface_flinger_wait": False,
    "concurrent_callers": "guarded in-progress gate with wait/notify",
    "interrupted_wait": "restore interrupt and return without retrying",
    "failed_attempt_waiters": "re-enter the full locked precondition phase without recursion",
    "completion_order": [
        "bootFinished",
        "wm_boot_animation_done_event",
        "stop_bootanim_trace_end",
        "display_enabled",
        "input_dispatch_enabled",
        "activity_manager_boot_animation_complete",
        "policy_enable_screen_after_boot",
        "rotation_update",
        "transition_display_ready",
    ],
    "runtime_verified": False,
}
WMS_BOOT_LOCK_SOURCE_PATHS = {
    "wms-boot-lock-patch": WMS_BOOT_LOCK_PATCH_RELATIVE,
    "wms-boot-lock-patch-script": WMS_BOOT_LOCK_PATCH_SCRIPT_RELATIVE,
    "wms-boot-lock-provenance": WMS_BOOT_LOCK_PROVENANCE_RELATIVE,
    "wms-boot-lock-patch-report": WMS_BOOT_LOCK_PATCH_REPORT_RELATIVE,
    "wms-boot-lock-patch-report-export": WMS_BOOT_LOCK_PATCH_REPORT_EXPORT_RELATIVE,
    "wms-boot-lock-source": WMS_BOOT_LOCK_SOURCE_FILE,
}
WMS_BOOT_LOCK_SOURCE_ROLES = frozenset(WMS_BOOT_LOCK_SOURCE_PATHS)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME = "meomeoplayer-systemui-compact-notification-scroll-patch.json"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA = "meomeoplayer.android16-systemui-compact-notification-scroll-patch.v1"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/systemui/apply-compact-notification-scroll-patch.py"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-systemui-compact-notification-scroll-patch.json"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_EXPORT_RELATIVE = (
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256 = (
    "f3a095eb94bbc4e38443b12fe928af8bf0bd7e04ff9f08c67c8f42fabfbdaab8"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256 = (
    "9c9f9ddde1679373582fc1d6f828836f13b4bb5041a41e05648cff003b1ecfc8"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES = (
    "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/"
    "notification/stack/StackScrollAlgorithm.java",
    "frameworks/base/packages/SystemUI/res/values/config.xml",
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BLOB_SHA1 = {
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[0]: "918db535ce7bffe254241b59c2048ac199655c61",
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[1]: "4a633064e6d8fedd492c414925e70b71f98b6870",
}
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BEFORE_SHA256 = {
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[0]: "92732b7972e270bad1f829723c560b466ea3edbc62ea91161dd3d98ea13dec36",
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[1]: "754eb97f0910330fdbe655418bee97dc1d80efc1dc045a9a996bf3999e7a5098",
}
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_AFTER_SHA256 = {
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[0]: "f9b9f3dfecd59cddf794bf98fdb22f3b86ee87a837d71f82f9d85eb6b0091839",
    SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES[1]: "ca20798bbcf0c31436d146416b45844646732a2aedb0204bdfdee2323b9313ef",
}
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_CONTRACT = {
    "consumer": "StackScrollAlgorithm.initAlgorithmState/updateChild",
    "resource": "config_compact_notification_scroll",
    "compact_policy": "keep_notification_rows_scrollable_when_row_plus_shelf_does_not_fit",
    "shelf_behavior_when_budget_is_insufficient": "hidden_while_rows_remain_scrollable",
    "activation_state": "expanded_shade_only",
    "guarded_states": [
        "collapsed_shade",
        "keyguard",
        "dozing",
        "expansion_changing",
    ],
    "row_minimum_height_unchanged": True,
    "height_budget_scope": "first_notification_row_plus_shelf_and_inter_element_padding; leading_media_or_header_offsets_remain_stock",
    "interaction_target_floor_dp": 48,
    "font_scale_clamped": False,
    "regular_and_tall_layouts_unchanged": True,
    "renderer_changed": False,
}
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-notification-scroll-patch",
    "helper": "systemui-compact-notification-scroll-patch-script",
    "checkout_report": "systemui-compact-notification-scroll-patch-report",
    "exported_report": "systemui-compact-notification-scroll-patch-report-export",
}
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-continuous-corners-patch.json"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-continuous-corners-patch.v1"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
)
SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v1.patch"
)
SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners-v12.patch"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/systemui/apply-continuous-corners-patch.py"
)
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE = (
    "GuestOS/systemui/provenance/android-16.0.0_r4-continuous-corners.json"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-systemui-continuous-corners-patch.json"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_EXPORT_RELATIVE = (
    SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256 = (
    "545740e56dee8f97fc6af07a5ee508127184d39df608925617e962327ec078d2"
)
SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256 = (
    "5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f"
)
SYSTEMUI_CONTINUOUS_CORNERS_V12_LEGACY_PATCH_SHA256 = (
    "5020314cd4fff6e83e153ecc83b78215abfce302278f3248bd30384430f7eebd"
)
SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256 = (
    "ee010c054a9ce2dec0b1c5ff9fa1155129f58d7e2e7bd79df60572d04613dc79"
)
SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256 = (
    "5d7ab88293271dfd21a0ce9a4b5fef5231fff15b0dd12f28c439d971e92f42ef"
)
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES = (
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
        "sha256": "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7",
    },
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/BottomComponentButtonSurface.kt",
        "sha256": "65c2244a095f50aa8ab619a56a4a0e626458d2d5390f99d12b2cc089f7639df1",
    },
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/button/ui/composable/ButtonComponent.kt",
        "sha256": "e64e0627c02b41515ee8b3a7a1df38d1debd979de35cd4e2e0a7afe195f67517",
    },
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt",
        "sha256": "298316b6f722a02468619f38849bc50498f1af2d7ba9ad4ebb7cda84a0a6e9ea",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/meomeo/ui/MeoMeoContinuousCornerShape.kt",
        "sha256": "1e88f736c9475db845d135765970a297192d9e552d402fce53bab8ecda3364f5",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/qs/panels/ui/compose/infinitegrid/Tile.kt",
        "sha256": "e829368f490dfc1adaa5271f90b5cbaf1274b0b5b6c9f5bbcd806d50946a4c8d",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/ExpandableOutlineView.java",
        "sha256": "b08a9e3d955107b88c978e817ab5af98abbda2a8d6eb37cf81480f4a153ec8c2",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/row/NotificationBackgroundView.java",
        "sha256": "f1117417a4fa4f848edfd06a4e6cb834e428c50f7573c50ad87b63faf9bde360",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/com/android/systemui/statusbar/notification/stack/NotificationStackScrollLayout.java",
        "sha256": "b1e324b417f9a7caf35c3d02f225cb1713d84324553bf549e0d910d6a88125f8",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerGeometry.java",
        "sha256": "b937f3beb9c502c4dd7581f131a7ea2fbb68a4a5a00dd0dd12889c8055b829d5",
    },
    {
        "path": "frameworks/base/packages/SystemUI/src/dev/meomeoplayer/ui/MeoMeoCornerPath.java",
        "sha256": "cd806f93af53c6bb73026e6ec3670ad09d5e0056c9dd59d9b7380d35fee7bd31",
    },
)
# The footer-width stage may already have rewritten FooterActions.kt when a
# repeat build replays continuous-corners.  Accept that one complete,
# explicitly reviewed successor tuple in addition to the ordinary postimage;
# every one of the eleven paths remains pinned in either tuple.
SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES = (
    {
        "path": "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
        "sha256": "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5",
    },
    *SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES[1:],
)
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILE_VARIANTS = (
    SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES,
    SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES,
)
SYSTEMUI_CONTINUOUS_CORNERS_SCOPE = {
    "notification_rows_and_stack_clip": True,
    "quick_settings_tiles_and_footer": True,
    "volume_panel_and_media_output": True,
    "full_activity_root_clip": False,
    "input_or_accessibility_bounds_changed": False,
    "font_scale_clamped": False,
}
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-continuous-corners-patch",
    "helper": "systemui-continuous-corners-patch-script",
    "provenance": "systemui-continuous-corners-provenance",
    "checkout_report": "systemui-continuous-corners-patch-report",
    "exported_report": "systemui-continuous-corners-patch-report-export",
}
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-systemui-compact-qs-footer-patch.json"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.android16-systemui-compact-qs-footer-patch.v1"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE = (
    "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-footer-accessibility.patch"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/systemui/apply-compact-qs-footer-patch.py"
)
SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE = (
    "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-footer-accessibility.json"
)
SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_RELATIVE = (
    "GuestOS/systemui/validate-compact-qs-footer.py"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-systemui-compact-qs-footer-patch.json"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_EXPORT_RELATIVE = (
    SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256 = (
    "91c5e8e750c3e61ec80954f1461771fd91e900e76b6653e2fffc614aa7b816be"
)
SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256 = (
    "3806933fa5406553404e70f75a21e39e24439b08d6c4e606c6e9e94cb5b8983f"
)
SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256 = (
    "7a22fd162f7e9a75c23e240ae9ce6615db70b906bd48e3d3340a9ca6d18596ae"
)
SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256 = (
    "78d7b2e4127b11a8b7ccbd6e82cded5c7f759cf7fe926844bb70ee69b1ea3f83"
)
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_PROJECT = "frameworks/base"
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_PROJECT_REVISION = (
    "45034f0663f960d9ee5fb0a101a4732b71f6e2f4"
)
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_FILES = (
    {
        "path": (
            "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
            "qs/footer/ui/compose/FooterActions.kt"
        ),
        "before_sha256": "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7",
        "after_sha256": "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5",
    },
)
SYSTEMUI_COMPACT_QS_FOOTER_LAYOUT_CONTRACT = {
    "footer_action_button_dp": 48,
    "footer_actions_height_dp": 60,
    "footer_text_row_width": "finite_parent_width",
    "weighted_text_ellipsis": True,
    "native_animated_content_preserved": True,
    "font_scale_clamped": False,
    "density_overridden": False,
    "renderer_changed": False,
    "navigation_touched": False,
}
SYSTEMUI_COMPACT_QS_FOOTER_APPLICATION_ORDER = (
    "compact-qs",
    "continuous-corners",
    "compact-qs-footer-accessibility",
)
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_INVENTORY_ROLES = {
    "patch": "systemui-compact-qs-footer-patch",
    "helper": "systemui-compact-qs-footer-patch-script",
    "provenance": "systemui-compact-qs-footer-provenance",
    "validator": "systemui-compact-qs-footer-validator",
    "checkout_report": "systemui-compact-qs-footer-patch-report",
    "exported_report": "systemui-compact-qs-footer-patch-report-export",
}
SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME = "meomeoplayer-volume-panel-patch.json"
SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA = "meomeoplayer.volume-panel-accessibility-patch.v1"
SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_RELATIVE = "GuestOS/systemui/patch-volume-panel.py"
SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_RELATIVE = ".meomeoplayer-volume-panel-patch.json"
SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_EXPORT_RELATIVE = SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME
SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_SHA256 = "5b2f9ddd69e87779b78353eeade2b72dfbb3f1acedfefc07a81862892d2f9113"
SYSTEMUI_VOLUME_PANEL_ROOT_RELATIVE = (
    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    "volume/panel/ui/composable/VolumePanelRoot.kt"
)
SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_RELATIVE = (
    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/"
    "volume/panel/component/mediaoutput/ui/composable/MediaOutputComponent.kt"
)
SYSTEMUI_VOLUME_PANEL_ROOT_BASE_SHA256 = "fd25f827bf14a753a1ed276d87afc43b367ea8d9c2fab2f8f10950f9f6591d9b"
SYSTEMUI_VOLUME_PANEL_ROOT_PATCHED_SHA256 = "f06c97d88af100cbe223ae7b52b0e4f27025d0e7734ace5c049efaad2b448100"
SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_BASE_SHA256 = "ada1a9f3d09cecaf9334e39f70075fcba3cec184e9beccba058e03260e05cc8d"
SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_PATCHED_SHA256 = "d7d1717940b5e11265458187bc7aa904483f71bfc996fa745906f3f692a1bd51"
SYSTEMUI_VOLUME_PANEL_CONTRACT = {
    "normal_font_scale_layout_unchanged": True,
    "accessibility_font_scale_uses_vertical_scrollable_layout": True,
    "output_card_row_fills_measured_width": True,
    "output_card_uses_intrinsic_height_above_80dp": True,
    "output_card_icon_bounded_at_48dp": True,
    "font_clamping": False,
    "label_replacement": False,
}
SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES = frozenset(
    {
        "volume-panel-patch-script",
        "volume-panel-patch-report",
        "volume-panel-patch-report-export",
    }
)
GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-gfxstream-process-metadata-patch.json"
)
GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.gfxstream-process-metadata-patch.v1"
)
GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE = (
    "GuestOS/patches/new0010-gfxstream-process-metadata.patch"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/patches/apply-gfxstream-process-metadata-patch.py"
)
GFXSTREAM_PROCESS_METADATA_PATCH_REPORT_RELATIVE = (
    ".meomeoplayer-gfxstream-process-metadata-patch.json"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SHA256 = (
    "6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
)
GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256 = (
    "dbbfca4cee8015715cbce946051fc4e7c02444a725592d86bc0af827dc2586a6"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT = "hardware/google/gfxstream"
GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION = (
    "7e9d595b097b23f5fa5c114088245c819e29a9af"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_FILE = (
    "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256 = (
    "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256 = (
    "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
)
GFXSTREAM_PROCESS_METADATA_SOURCE_INVENTORY_ROLES = {
    "patch": "gfxstream-process-metadata-patch",
    "helper": "gfxstream-process-metadata-patch-script",
    "checkout_report": "gfxstream-process-metadata-report",
    "exported_report": "gfxstream-process-metadata-report-export",
}
GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA = {
    "key": "process_name",
    "source": "gfxstream::guest::getProcessName()",
    "max_utf8_bytes": 255,
    "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
    "packet_order": "after_rcSetPuid_before_first_GL_string_query",
    "puid_zero_remains_failure_sentinel": True,
    "vulkan_device_name_override": False,
}
GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES = frozenset(
    GFXSTREAM_PROCESS_METADATA_SOURCE_INVENTORY_ROLES.values()
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME = (
    "meomeoplayer-renderengine-context-priority-cache-patch.json"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA = (
    "meomeoplayer.renderengine-context-priority-cache-patch.v1"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE = (
    "GuestOS/patches/new0011-renderengine-context-priority-cache.patch"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE = (
    "GuestOS/patches/apply-renderengine-context-priority-cache-patch.py"
)
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE = (
    "GuestOS/patches/new0011-renderengine-context-priority-cache.provenance.json"
)
RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE = (
    ".meomeoplayer-renderengine-context-priority-cache-patch.json"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256 = (
    "a4838ea0deae0dc4ec2a6292aa8c6e45491d35b32606edf811447038f0bca333"
)
RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256 = (
    "d42f3713d6a6b415e1674191a09f797250d686414a5e08c83115e9d4658fa833"
)
RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256 = (
    "fbba8da5c69f750051560aeb0b2159fe2f54ed07af913e49f713ab63d074f627"
)
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT = "frameworks/native"
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION = (
    "fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103"
)
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES = [
    {
        "path": "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h",
        "before_sha256": "b4c335b8f17092a4f0b0265908bb9fe5677556b7853e062e5ff912b867c63d65",
        "after_sha256": "4ffe7593bbd411ebaaad5583fdab85a519c94e5f3e72f93ad7b59a713a4673e2",
    },
    {
        "path": "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.cpp",
        "before_sha256": "f606f08d3236284161e9985a19e7b2dbc3f7b0b01e2ea48beb9658dad90666c3",
        "after_sha256": "bb43c08e415662cfbef899c5f0e71fbf4826dca021527d604b91b8e9296e2f56",
    },
    {
        "path": "frameworks/native/libs/renderengine/tests/RenderEngineThreadedTest.cpp",
        "before_sha256": "ee158e40ba813e7564b1182bcac7efed5675424f2f135ff265f5fbadf2ec9302",
        "after_sha256": "7ce28d720e5dd165db01eca082dd6fef738469143dc53fe33300442b4bb027ae",
    },
]
RENDERENGINE_CONTEXT_PRIORITY_DESIGN = {
    "leaf_query": "RenderEngineThreaded::threadMain queries the leaf EGL priority once after factory creation",
    "publication": "mContextPriority is stored before mIsInitialized is released",
    "getter": "getContextPriority waits for initialization then reads the immutable cache without queueing",
    "queue_fence": "RenderEngineThreadedTest uses the existing synchronous dump() queue barrier after primeCache and cleanup",
    "java_async": False,
    "shader_disable": False,
    "timeout_change": False,
}
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS = {
    "renderengine-context-priority-patch": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE,
    "renderengine-context-priority-patch-script": RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE,
    "renderengine-context-priority-provenance": RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE,
    "renderengine-context-priority-report": RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE,
    "renderengine-context-priority-report-export": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
}
RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES = frozenset(
    RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PATHS
)
SAFETY_CENTER_CONFIG_RELATIVE = "packages/modules/Permission/SafetyCenter/Resources/res/raw-v36/safety_center_config.xml"
SAFETY_CENTER_STRINGS_RELATIVE = "packages/modules/Permission/SafetyCenter/Resources/res/values-v36/strings.xml"
GUEST_RECORDED_PATHS = (
    ("manifest_lock", "manifest_lock", GUEST_MANIFEST_FILENAME),
    ("source_hashes", "source_hashes", GUEST_SOURCE_HASHES_FILENAME),
    ("artifact_hashes", "artifact_hashes", GUEST_ARTIFACT_HASHES_FILENAME),
    ("emulator_inputs", "emulator_inputs", EMULATOR_INPUT_HASHES_FILENAME),
    ("app_resources", "app_resources", APP_RESOURCE_PROOF_FILENAME),
    (
        "safety_center_patch_report_export",
        "safety_center_patch_report_export",
        SAFETY_CENTER_PATCH_RECEIPT_FILENAME,
    ),
)
# The wallpaper proof was added after the first managed-package lineage was
# published.  New builds record it, while older product exports remain
# readable as long as neither wallpaper field is present.  Once either field
# is present, both the path and its digest are required and the proof is
# copied into the managed package.
GUEST_OPTIONAL_RECORDED_PATHS = (
    ("wallpaper_resources", "wallpaper_resources", WALLPAPER_RESOURCE_PROOF_FILENAME),
    (
        "system_apps_modernization_report_export",
        "system_apps_modernization_report_export",
        SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
    ),
    (
        "system_apps_ui_patches_report_export",
        "system_apps_ui_patches_report_export",
        SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
    ),
    # Android 16 exports that apply the reviewed Quickstep navigation patch
    # carry its exported receipt alongside the mandatory Safety Center proof.
    # The role remains optional so older guest exports retain compatibility;
    # when present it is copied and hash-bound exactly like the required proof.
    (
        "quickstep_navigation_patch_report_export",
        "quickstep_navigation_patch_report_export",
        QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
    ),
    (
        "quickstep_modern_recents_patch_report_export",
        "quickstep_modern_recents_patch_report_export",
        QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME,
    ),
    (
        "quickstep_config_preload_readiness_patch_report_export",
        "quickstep_config_preload_readiness_patch_report_export",
        QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME,
    ),
    (
        "quickstep_landscape_recents_balance_patch_report_export",
        "quickstep_landscape_recents_balance_patch_report_export",
        QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME,
    ),
    (
        "quickstep_landscape_recents_diagnostics_patch_report_export",
        "quickstep_landscape_recents_diagnostics_patch_report_export",
        QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_compact_qs_patch_report_export",
        "systemui_compact_qs_patch_report_export",
        SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_statusbar_battery_patch_report_export",
        "systemui_statusbar_battery_patch_report_export",
        SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_compact_notification_width_patch_report_export",
        "systemui_compact_notification_width_patch_report_export",
        SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_finite_qs_expansion_patch_report_export",
        "systemui_finite_qs_expansion_patch_report_export",
        SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
    ),
    (
        "wms_boot_lock_patch_report_export",
        "wms_boot_lock_patch_report_export",
        WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_compact_notification_scroll_patch_report_export",
        "systemui_compact_notification_scroll_patch_report_export",
        SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_continuous_corners_patch_report_export",
        "systemui_continuous_corners_patch_report_export",
        SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME,
    ),
    (
        "systemui_compact_qs_footer_patch_report_export",
        "systemui_compact_qs_footer_patch_report_export",
        SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME,
    ),
    (
        "permission_dialog_patch_report_export",
        "permission_dialog_patch_report_export",
        PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
    ),
    (
        "volume_panel_patch_report_export",
        "volume_panel_patch_report_export",
        SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
    ),
    (
        "gfxstream_process_metadata_report_export",
        "gfxstream_process_metadata_report_export",
        GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
    ),
    (
        "renderengine_context_priority_report_export",
        "renderengine_context_priority_report_export",
        RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
    ),
)
AOSP_TAG = "android-16.0.0_r4"
AOSP_MANIFEST_COMMIT = "15128c9e27cfa599c48d294babd39286ee8f1426"
AOSP_GOLDFISH_COMMIT = "f3487b53aafe47000f08501243f5924526f1809a"
EXPECTED_WALLPAPER_SOURCE_SHA256 = "1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1"
EXPECTED_WALLPAPER_BASE_RESOURCE_ID = "0x01080305"
EXPECTED_WALLPAPER_QUALIFIER_LOOKUPS = {
    "nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
    "sw600dp-nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
    "sw720dp-nodpi": "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg",
}
EXPECTED_WALLPAPER_ALIAS_PATHS = {
    "overlay/frameworks/base/core/res/res/values-nodpi-v4/default_wallpaper.xml",
    "overlay/frameworks/base/core/res/res/values-sw600dp-nodpi-v13/default_wallpaper.xml",
    "overlay/frameworks/base/core/res/res/values-sw720dp-nodpi-v13/default_wallpaper.xml",
}
EXPECTED_WALLPAPER_COMPILED_PATH = "res/drawable-nodpi-v4/meomeo_default_wallpaper.jpg"
EXPECTED_WALLPAPER_COMPILED_REFERENCE_TYPE = "TYPE_REFERENCE"
EXPECTED_WALLPAPER_COMPILED_REFERENCE = "@drawable/meomeo_default_wallpaper"
EXPECTED_WALLPAPER_RUNTIME_DECODE = (
    "not executed during offline build; verify after boot"
)

HASH_RE = re.compile(r"^[0-9a-fA-F]{64}$")
ANDROID_API_VERSION_RE = re.compile(r"^(0|[1-9][0-9]*)(?:\.(0|[1-9][0-9]*))?$")
SAFE_RELEASE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,255}$")
CHUNK_BYTES = 1024 * 1024
MAX_INVENTORY = 100_000
MAX_JSON_BYTES = 4 * 1024 * 1024
COPY_MODE_BYTE_COPY = "byte-copy"
COPY_MODE_REQUIRED_CLONE = "required-clone"
COPY_MODES = (COPY_MODE_BYTE_COPY, COPY_MODE_REQUIRED_CLONE)
CLONE_THRESHOLD_BYTES = 1024 * 1024
COPY_STRATEGY_SCHEMA = "meomeoplayer.package-copy-strategy.v1"


class PackagingError(RuntimeError):
    """A caller or input failed the package contract."""


def fail(message: str) -> NoReturn:
    raise PackagingError(message)


def absolute(path_value: str | os.PathLike[str], label: str) -> Path:
    path = Path(path_value).expanduser()
    if not path.is_absolute():
        fail(f"{label} must be an absolute path: {path}")
    if "\x00" in os.fspath(path) or "\\" in os.fspath(path):
        fail(f"{label} contains an unsafe path spelling: {path}")
    return Path(os.path.abspath(os.fspath(path)))


def resolved(path: Path) -> Path:
    return path.resolve(strict=False)


def is_within(path: Path, parent: Path) -> bool:
    try:
        path.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def under_documents(path: Path) -> bool:
    return is_within(path, Path.home() / "Documents")


def lexists(path: Path) -> bool:
    return os.path.lexists(path)


def reject_symlink(path: Path, label: str) -> Path:
    if path.is_symlink():
        fail(f"{label} must not be a symlink: {path}")
    return path


def regular_file(path: Path, label: str) -> Path:
    reject_symlink(path, label)
    if not path.is_file():
        fail(f"{label} is not a regular file: {path}")
    return path


def directory(path: Path, label: str) -> Path:
    reject_symlink(path, label)
    if not path.is_dir():
        fail(f"{label} is not a directory: {path}")
    return path


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with path.open("rb") as source:
            for block in iter(lambda: source.read(CHUNK_BYTES), b""):
                digest.update(block)
    except OSError as exc:
        fail(f"could not hash {path}: {exc}")
    return digest.hexdigest()


def sha256_bytes(value: bytes) -> str:
    return hashlib.sha256(value).hexdigest()


def load_json(path: Path, label: str) -> dict[str, Any]:
    regular_file(path, label)
    size = path.stat().st_size
    if size > MAX_JSON_BYTES:
        fail(f"{label} is too large ({size} bytes): {path}")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a JSON object: {path}")
    return value


def required_string(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} must be a non-empty string")
    return value


def required_hash(value: Any, label: str) -> str:
    result = required_string(value, label).lower()
    if not HASH_RE.fullmatch(result):
        fail(f"{label} must be a SHA-256 digest")
    return result


def recorded_file(path_value: Any, hash_value: Any, label: str, base: Path | None = None) -> tuple[Path, str]:
    raw = Path(required_string(path_value, f"{label}.path")).expanduser()
    if not raw.is_absolute():
        if base is None:
            fail(f"{label}.path must be absolute")
        raw = base / raw
    path = absolute(raw, f"{label}.path")
    regular_file(path, label)
    expected = required_hash(hash_value, f"{label}.sha256")
    actual = sha256_file(path)
    if actual != expected:
        fail(f"{label} SHA-256 mismatch: expected {expected}, got {actual}")
    return path, actual


def named_guest_input(path_value: Path, expected_basename: str, label: str) -> Path:
    """Bind one explicitly supplied local guest input to its role basename."""
    path = absolute(path_value, label)
    if path.name != expected_basename:
        fail(f"{label} must use basename {expected_basename!r}; got {path.name!r}")
    return regular_file(path, label)


def recorded_guest_path(value: Any, field: str, expected_basename: str) -> str:
    """Validate a build-recorded path without trying to open the old host path.

    Linux guest provenance is copied to the Mac together with separately
    supplied inventories.  The recorded path is evidence from the guest, not
    a path the Mac may follow after relocation.  We therefore validate its
    spelling and role basename only, then bind it to the validated local input.
    """
    raw = required_string(value, f"guest provenance {field}")
    if "\x00" in raw or "\\" in raw:
        fail(f"guest provenance {field} contains an unsafe path spelling: {raw!r}")
    candidate = PurePosixPath(raw)
    if not candidate.is_absolute() or ".." in candidate.parts:
        fail(f"guest provenance {field} must be an absolute path without parent traversal: {raw!r}")
    if candidate.name != expected_basename:
        fail(
            f"guest provenance {field} must end with {expected_basename!r}; "
            f"got {candidate.name!r}"
        )
    return raw


def validate_system_apps_modernization_preimage_manifest(
    path_value: Any, hash_value: Any
) -> tuple[str, str]:
    """Validate the recorded system-app preimage path and its SHA-256.

    The path is evidence from the Linux guest build and is intentionally not
    opened after the build has been relocated to the Mac. Accept only the
    legacy and current manifest basenames, while retaining the same absolute,
    traversal-free path contract and strict SHA-256 syntax check.
    """
    raw = required_string(
        path_value,
        "guest provenance system_apps_modernization_preimage_manifest",
    )
    if "\x00" in raw or "\\" in raw:
        fail(
            "guest provenance system_apps_modernization_preimage_manifest "
            f"contains an unsafe path spelling: {raw!r}"
        )
    candidate = PurePosixPath(raw)
    if (
        not candidate.is_absolute()
        or ".." in candidate.parts
        or candidate.name not in SYSTEM_APPS_MODERNIZATION_PREIMAGE_MANIFEST_BASENAMES
    ):
        allowed = ", ".join(
            repr(name)
            for name in sorted(SYSTEM_APPS_MODERNIZATION_PREIMAGE_MANIFEST_BASENAMES)
        )
        fail(
            "guest provenance system_apps_modernization_preimage_manifest "
            f"must be an absolute path without parent traversal ending in one "
            f"of {allowed}; got {raw!r}"
        )
    digest = required_hash(
        hash_value,
        "guest provenance system_apps_modernization_preimage_manifest_sha256",
    )
    return raw, digest


def _android_component_name(package: str, raw_name: Any, label: str) -> str:
    """Resolve an Android manifest component name to its binary name."""
    name = required_string(raw_name, f"{label}.android:name")
    if name.startswith("."):
        return package + name
    if "." not in name:
        return package + "." + name
    return name


def canonical_app_contracts(*, include_optional: bool = False) -> dict[str, dict[str, Any]]:
    """Read the package/version/launcher contract from this source checkout.

    APK receipts are build evidence, not an authority for their own expected
    version.  The packager therefore derives the current identity from the
    checked-in manifests and binds the receipt's source-contract hashes to the
    same files.  The manifest paths are deliberately resolved from this
    script's repository root so a relocated guest export cannot redirect the
    expected contract.
    """
    repository_root = Path(__file__).resolve().parents[1]
    android_namespace = "{http://schemas.android.com/apk/res/android}"
    contracts: dict[str, dict[str, Any]] = {}
    manifest_map = dict(CANONICAL_APP_MANIFESTS)
    package_map = dict(CANONICAL_APP_PACKAGES)
    if include_optional:
        manifest_map.update(CANONICAL_OPTIONAL_APP_MANIFESTS)
        package_map.update(CANONICAL_OPTIONAL_APP_PACKAGES)
    for role, relative_path in manifest_map.items():
        manifest = repository_root / relative_path
        regular_file(manifest, f"canonical {role} app manifest")
        try:
            document = ET.parse(manifest)
        except (ET.ParseError, OSError) as exc:
            fail(f"canonical {role} app manifest cannot be parsed: {manifest}: {exc}")
        root = document.getroot()
        package = root.attrib.get("package", "")
        expected_package = package_map[role]
        if package != expected_package:
            fail(
                f"canonical {role} app manifest package must be "
                f"{expected_package!r}; got {package!r}"
            )
        version_code = root.attrib.get(f"{android_namespace}versionCode", "")
        version_name = root.attrib.get(f"{android_namespace}versionName", "")
        if not version_code.isdigit() or int(version_code) <= 0 or not version_name:
            fail(
                f"canonical {role} app manifest must declare a positive "
                "versionCode and non-empty versionName"
            )

        launchers: set[str] = set()
        for component in root.iter():
            component_kind = component.tag.rsplit("}", 1)[-1]
            if component_kind not in {"activity", "activity-alias"}:
                continue
            component_name = component.attrib.get(f"{android_namespace}name")
            if component_name is None:
                continue
            for intent_filter in component:
                if intent_filter.tag.rsplit("}", 1)[-1] != "intent-filter":
                    continue
                actions = {
                    child.attrib.get(f"{android_namespace}name")
                    for child in intent_filter
                    if child.tag.rsplit("}", 1)[-1] == "action"
                }
                categories = {
                    child.attrib.get(f"{android_namespace}name")
                    for child in intent_filter
                    if child.tag.rsplit("}", 1)[-1] == "category"
                }
                if (
                    "android.intent.action.MAIN" in actions
                    and "android.intent.category.LAUNCHER" in categories
                ):
                    launchers.add(
                        _android_component_name(
                            package,
                            component_name,
                            f"canonical {role} launcher",
                        )
                    )
        if len(launchers) != 1:
            fail(
                f"canonical {role} app manifest must declare exactly one "
                f"MAIN/LAUNCHER component; got {sorted(launchers)!r}"
            )
        if role == "browser":
            view_schemes: set[str] = set()
            for component in root.iter():
                component_kind = component.tag.rsplit("}", 1)[-1]
                if component_kind not in {"activity", "activity-alias"}:
                    continue
                for intent_filter in component:
                    if intent_filter.tag.rsplit("}", 1)[-1] != "intent-filter":
                        continue
                    actions = {
                        child.attrib.get(f"{android_namespace}name")
                        for child in intent_filter
                        if child.tag.rsplit("}", 1)[-1] == "action"
                    }
                    categories = {
                        child.attrib.get(f"{android_namespace}name")
                        for child in intent_filter
                        if child.tag.rsplit("}", 1)[-1] == "category"
                    }
                    if (
                        "android.intent.action.VIEW" not in actions
                        or not {
                            "android.intent.category.DEFAULT",
                            "android.intent.category.BROWSABLE",
                        }.issubset(categories)
                    ):
                        continue
                    view_schemes.update(
                        child.attrib.get(f"{android_namespace}scheme")
                        for child in intent_filter
                        if child.tag.rsplit("}", 1)[-1] == "data"
                        and child.attrib.get(f"{android_namespace}scheme") in {"http", "https"}
                    )
            if view_schemes != {"http", "https"}:
                fail(
                    "canonical browser app manifest must handle VIEW/DEFAULT/BROWSABLE "
                    f"http and https intents; got {sorted(view_schemes)!r}"
                )
        contracts[role] = {
            "package": package,
            "version_code": int(version_code),
            "version_name": version_name,
            "activity": next(iter(launchers)),
            "manifest_path": manifest,
            "manifest_sha256": sha256_file(manifest),
        }
    return contracts


def validate_app_resource_proof(
    path: Path,
    recorded_sha256: Any,
    label: str = "guest APK resource proof",
) -> tuple[Path, str, dict[str, Any]]:
    """Validate the build-produced proof before it enters a managed package.

    The APK bytes are not copied into the macOS package.  The Linux builder
    therefore has to prove the compiled resource table and platform signer,
    and this export gate binds that proof to the raw build provenance hash.
    Keeping the check on the structured proof prevents a stale or handwritten
    text marker from satisfying the export contract.
    """
    proof = named_guest_input(path, APP_RESOURCE_PROOF_FILENAME, label)
    expected_hash = required_hash(recorded_sha256, f"{label}.sha256")
    actual_hash = sha256_file(proof)
    if actual_hash != expected_hash:
        fail(f"{label} SHA-256 mismatch: expected {expected_hash}, got {actual_hash}")
    try:
        if proof.stat().st_size > 128 * 1024:
            fail(f"{label} exceeds 128 KiB: {proof}")
        value = json.loads(proof.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {proof}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a JSON object")
    if value.get("schema") != "meomeoplayer.android-app-resource-proof.v1" or value.get("status") != "PASSED":
        fail(f"{label} is not a passed compiled APK resource proof")
    platform_cert = value.get("platform_cert_sha256")
    if not isinstance(platform_cert, str) or not HASH_RE.fullmatch(platform_cert):
        fail(f"{label} has no valid platform certificate digest")
    apps = value.get("apps")
    if not isinstance(apps, dict):
        fail(f"{label} apps must be an object")
    app_roles = set(apps)
    if app_roles not in ({"home", "root"}, {"home", "root", "browser"}):
        fail(f"{label} must contain Home and Root, with Browser only as a complete new role")
    browser_shipping = "browser" in app_roles
    resource_contracts = {
        "home": {
            "resources": {
                "anim/meomeo_home_enter",
                "anim/meomeo_home_exit",
                "drawable/ic_home_foreground",
                "drawable/meomeo_folder",
                "drawable/meomeo_root",
                "drawable/meomeo_settings",
                "drawable/phosphor_folder_simple_bold",
                "drawable/phosphor_gear_bold",
                "drawable/phosphor_magnifying_glass_bold",
                "drawable/phosphor_shield_check_bold",
                "drawable/phosphor_x_bold",
                "mipmap/ic_launcher",
            },
            # Values resources are present in resources.arsc and do not have a
            # standalone ZIP payload entry like drawable/mipmap/anim resources.
            "compiled_only": {
                "color/meomeo_home_icon_background",
            },
            "payload_suffixes": {
                "drawable/meomeo_root": ".png",
                "drawable/meomeo_settings": ".png",
                "drawable/meomeo_folder": ".png",
                "drawable/ic_home_foreground": ".xml",
                "drawable/phosphor_folder_simple_bold": ".xml",
                "drawable/phosphor_gear_bold": ".xml",
                "drawable/phosphor_magnifying_glass_bold": ".xml",
                "drawable/phosphor_shield_check_bold": ".xml",
                "drawable/phosphor_x_bold": ".xml",
                "anim/meomeo_home_enter": ".xml",
                "anim/meomeo_home_exit": ".xml",
                "mipmap/ic_launcher": ".xml",
            },
        },
        "root": {
            "resources": {
                "drawable/ic_root_foreground",
                "drawable/phosphor_magnifying_glass_bold",
                "drawable/phosphor_shield_check_bold",
                "drawable/phosphor_x_bold",
                "mipmap/ic_launcher",
            },
            "payload_suffixes": {
                "drawable/ic_root_foreground": ".xml",
                "drawable/phosphor_magnifying_glass_bold": ".xml",
                "drawable/phosphor_shield_check_bold": ".xml",
                "drawable/phosphor_x_bold": ".xml",
                "mipmap/ic_launcher": ".xml",
            },
        },
        "browser": {
            "resources": {
                "drawable/ic_arrow_clockwise",
                "drawable/ic_arrow_left",
                "drawable/ic_arrow_right",
                "drawable/ic_bookmarks_simple",
                "drawable/ic_dots_three_vertical",
                "drawable/ic_download_simple",
                "drawable/ic_globe_regular",
                "drawable/ic_info",
                "drawable/ic_magnifying_glass",
                "drawable/ic_plus",
                "drawable/ic_share_network",
                "drawable/ic_star",
                "drawable/ic_x",
            },
            "payload_suffixes": {
                "drawable/ic_arrow_clockwise": ".xml",
                "drawable/ic_arrow_left": ".xml",
                "drawable/ic_arrow_right": ".xml",
                "drawable/ic_bookmarks_simple": ".xml",
                "drawable/ic_dots_three_vertical": ".xml",
                "drawable/ic_download_simple": ".xml",
                "drawable/ic_globe_regular": ".xml",
                "drawable/ic_info": ".xml",
                "drawable/ic_magnifying_glass": ".xml",
                "drawable/ic_plus": ".xml",
                "drawable/ic_share_network": ".xml",
                "drawable/ic_star": ".xml",
                "drawable/ic_x": ".xml",
            },
        },
    }
    # The pre-source-manifest proof format is a reviewed legacy export. Keep
    # its Home resource surface exact so old 0.9.10 proofs remain verifiable;
    # adaptive Home identity resources are required only by current proofs
    # that carry source_contracts.
    legacy_resource_contracts = {
        "home": {
            "resources": {
                "anim/meomeo_home_enter",
                "anim/meomeo_home_exit",
                "drawable/meomeo_folder",
                "drawable/meomeo_root",
                "drawable/meomeo_settings",
                "drawable/phosphor_folder_simple_bold",
                "drawable/phosphor_gear_bold",
                "drawable/phosphor_magnifying_glass_bold",
                "drawable/phosphor_shield_check_bold",
                "drawable/phosphor_x_bold",
            },
            "payload_suffixes": {
                "drawable/meomeo_root": ".png",
                "drawable/meomeo_settings": ".png",
                "drawable/meomeo_folder": ".png",
                "drawable/phosphor_folder_simple_bold": ".xml",
                "drawable/phosphor_gear_bold": ".xml",
                "drawable/phosphor_magnifying_glass_bold": ".xml",
                "drawable/phosphor_shield_check_bold": ".xml",
                "drawable/phosphor_x_bold": ".xml",
                "anim/meomeo_home_enter": ".xml",
                "anim/meomeo_home_exit": ".xml",
            },
        },
        "root": resource_contracts["root"],
    }
    canonical = canonical_app_contracts(include_optional=browser_shipping)
    if browser_shipping and "source_contracts" not in value:
        fail(f"{label} Browser app records require source_contracts")
    contract_roles = ("home", "root", "browser") if browser_shipping else ("home", "root")
    contracts = {
        role: {
            **resource_contracts[role],
            "package": canonical[role]["package"],
            "version_code": canonical[role]["version_code"],
            "version_name": canonical[role]["version_name"],
            "activity": canonical[role]["activity"],
        }
        for role in contract_roles
    }
    legacy_contracts = {
        role: {
            **legacy_resource_contracts[role],
            "package": canonical[role]["package"],
            "version_code": LEGACY_APP_VERSION_PROFILE[role][0],
            "version_name": LEGACY_APP_VERSION_PROFILE[role][1],
            "activity": canonical[role]["activity"],
        }
        for role in ("home", "root")
    }
    if "source_contracts" not in value:
        # The pre-source-manifest proof shape is accepted only for the exact
        # reviewed legacy profile.  Its version is never read from the proof.
        contracts = legacy_contracts
    else:
        source_contracts = value.get("source_contracts")
        if not isinstance(source_contracts, dict) or set(source_contracts) != set(contracts):
            fail(
                f"{label} source_contracts must contain exactly the compiled app roles: "
                f"{sorted(contracts)!r}"
            )
        expected_source_fields = {
            "manifest_path",
            "manifest_sha256",
            "package",
            "version_code",
            "version_name",
        }
        for role, expected in canonical.items():
            source = source_contracts[role]
            if not isinstance(source, dict) or set(source) != expected_source_fields:
                fail(f"{label} source_contracts.{role} has an invalid manifest contract")
            recorded_guest_path(
                source["manifest_path"],
                f"{label} source_contracts.{role}.manifest_path",
                "AndroidManifest.xml",
            )
            source_hash = required_hash(
                source["manifest_sha256"],
                f"{label} source_contracts.{role}.manifest_sha256",
            )
            if source_hash != expected["manifest_sha256"]:
                fail(
                    f"{label} source_contracts.{role} manifest SHA-256 does not "
                    "match the canonical source manifest"
                )
            if (
                source["package"] != expected["package"]
                or source["version_code"] != expected["version_code"]
                or source["version_name"] != expected["version_name"]
            ):
                fail(
                    f"{label} source_contracts.{role} package/version does not "
                    "match the canonical source manifest"
                )
        receipt_contract = value.get("contract")
        if not isinstance(receipt_contract, dict):
            fail(f"{label} has no compiled app contract record")
        if (
            receipt_contract.get("home_version_code") != contracts["home"]["version_code"]
            or receipt_contract.get("root_version_code") != contracts["root"]["version_code"]
            or (
                browser_shipping
                and receipt_contract.get("browser_version_code")
                != contracts["browser"]["version_code"]
            )
        ):
            fail(f"{label} contract versions do not match the canonical source manifests")
    for role, contract in contracts.items():
        record = apps[role]
        if not isinstance(record, dict):
            fail(f"{label} {role} record is not an object")
        for field in ("apk_path", "apk_sha256", "package", "version_name", "launchable_activity", "signer_cert_sha256"):
            if not isinstance(record.get(field), str) or not record[field]:
                fail(f"{label} {role} record is missing {field}")
        if not Path(record["apk_path"]).is_absolute() or not HASH_RE.fullmatch(record["apk_sha256"]):
            fail(f"{label} {role} APK path/digest is invalid")
        if (
            record["package"] != contract["package"]
            or record.get("version_code") != contract["version_code"]
            or record["version_name"] != contract["version_name"]
            or record["launchable_activity"] != contract["activity"]
        ):
            fail(f"{label} {role} package/version/activity does not match the export contract")
        if record["signer_cert_sha256"].lower() != platform_cert.lower():
            fail(f"{label} {role} signer does not match platform_cert_sha256")
        if record.get("v3_verified") is not True:
            fail(f"{label} {role} was not verified with APK Signature Scheme v3")
        compiled = record.get("compiled_resources")
        required_compiled_resources = set(contract["resources"]) | set(
            contract.get("compiled_only", ())
        )
        if not isinstance(compiled, list) or not required_compiled_resources.issubset(set(compiled)):
            fail(f"{label} {role} compiled resource IDs are incomplete")
        payloads = record.get("payload_entries")
        if not isinstance(payloads, dict):
            fail(f"{label} {role} has no compiled payload entry map")
        for resource in contract["resources"]:
            resource_type, resource_name = resource.split("/", 1)
            expected_suffix = contract["payload_suffixes"].get(resource)
            if expected_suffix not in {".png", ".xml"}:
                fail(f"{label} {role} has no payload suffix contract for {resource}")
            entry = payloads.get(resource)
            if not isinstance(entry, str) or not entry.startswith(f"res/{resource_type}") or Path(entry).name != resource_name + expected_suffix:
                fail(f"{label} {role} is missing payload for {resource}")
    signer_values = {apps[role]["signer_cert_sha256"].lower() for role in contracts}
    if len(signer_values) != 1:
        fail(f"{label} product app signer certificates differ")
    return proof, actual_hash, value


def validate_wallpaper_resource_proof(
    path: Path,
    recorded_sha256: Any,
    label: str = "guest default-wallpaper resource proof",
) -> tuple[Path, str, dict[str, Any]]:
    """Validate the compiled framework wallpaper proof from a new guest build.

    The build-side validator checks both the overlay source and the final
    ``framework-res.apk``.  The managed package carries the compact JSON
    proof instead of the framework APK, so this boundary rechecks the proof
    schema and binds its bytes to the raw guest provenance digest.  This
    function is intentionally only called when the guest provenance contains
    the newer optional wallpaper fields; old package lineages remain valid.
    """
    proof = named_guest_input(
        path,
        WALLPAPER_RESOURCE_PROOF_FILENAME,
        label,
    )
    expected_hash = required_hash(recorded_sha256, f"{label}.sha256")
    actual_hash = sha256_file(proof)
    if actual_hash != expected_hash:
        fail(f"{label} SHA-256 mismatch: expected {expected_hash}, got {actual_hash}")
    try:
        if proof.stat().st_size > 128 * 1024:
            fail(f"{label} exceeds 128 KiB: {proof}")
        value = json.loads(proof.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        fail(f"could not read {label} {proof}: {exc}")
    if not isinstance(value, dict):
        fail(f"{label} must contain a JSON object")
    if value.get("schema") != "meomeoplayer.android-default-wallpaper-proof.v1":
        fail(f"{label} has an unsupported schema")

    overlay = value.get("overlay")
    if not isinstance(overlay, dict):
        fail(f"{label} has no overlay proof")
    source = overlay.get("source")
    if source != "overlay/frameworks/base/core/res/res/drawable-nodpi/meomeo_default_wallpaper.jpg":
        fail(f"{label} identifies an unexpected wallpaper source")
    source_sha256 = required_hash(overlay.get("source_sha256"), f"{label} overlay.source_sha256")
    aliases = overlay.get("aliases")
    if not isinstance(aliases, list) or len(aliases) != len(EXPECTED_WALLPAPER_ALIAS_PATHS) or {
        item.get("path") for item in aliases if isinstance(item, dict)
    } != EXPECTED_WALLPAPER_ALIAS_PATHS:
        fail(f"{label} does not cover all reviewed wallpaper qualifiers")
    if any(
        not isinstance(item, dict)
        or item.get("source") != "@drawable/meomeo_default_wallpaper"
        for item in aliases
    ):
        fail(f"{label} contains an invalid wallpaper alias source")
    if overlay.get("alias_kind") != "values-resource-reference":
        fail(f"{label} does not identify values-resource wallpaper references")
    if overlay.get("runtime_decode_contract") != (
        "WallpaperManager-openRawResource-resolves-to-single-jpeg; "
        "runtime-bitmap-decode-not-executed"
    ):
        fail(f"{label} makes an invalid runtime wallpaper decode claim")

    compiled = value.get("compiled")
    if not isinstance(compiled, dict):
        fail(f"{label} is missing compiled framework-res evidence")
    framework_res = compiled.get("framework_res")
    if not isinstance(framework_res, str) or not framework_res.endswith("framework-res.apk"):
        fail(f"{label} has no compiled framework-res APK path")
    required_hash(compiled.get("framework_res_sha256"), f"{label} compiled.framework_res_sha256")
    artifact_kind = compiled.get("artifact_kind", "merged-framework-res")
    if artifact_kind not in {"merged-framework-res", "runtime-resource-overlay"}:
        fail(f"{label} has an unsupported compiled artifact kind")
    if compiled.get("compiled_reference_type") != EXPECTED_WALLPAPER_COMPILED_REFERENCE_TYPE:
        fail(f"{label} does not prove a compiled TYPE_REFERENCE wallpaper entry")
    if compiled.get("compiled_reference_target") != EXPECTED_WALLPAPER_COMPILED_REFERENCE:
        fail(f"{label} compiled wallpaper reference target is invalid")
    compiled_payload_id = compiled.get("compiled_reference_payload_resource_id")
    if (
        not isinstance(compiled_payload_id, str)
        or re.fullmatch(r"0x[0-9a-fA-F]{8}", compiled_payload_id) is None
    ):
        fail(f"{label} has no compiled JPEG resource ID for the wallpaper reference")
    if compiled.get("runtime_bitmap_decode") != EXPECTED_WALLPAPER_RUNTIME_DECODE:
        fail(f"{label} makes an offline runtime BitmapFactory claim")
    compiled_qualifiers = compiled.get("compiled_qualifier_configs")
    if not isinstance(compiled_qualifiers, list) or set(compiled_qualifiers) != {
        "nodpi",
        "sw600dp-nodpi",
        "sw720dp-nodpi",
    }:
        fail(f"{label} compiled TYPE_REFERENCE qualifier table is incomplete")
    compiled_entries = compiled.get("compiled_qualifier_entries")
    if not isinstance(compiled_entries, dict) or set(compiled_entries) != set(compiled_qualifiers):
        fail(f"{label} compiled TYPE_REFERENCE qualifier entries are incomplete")
    for qualifier in compiled_qualifiers:
        entry = compiled_entries.get(qualifier)
        if (
            not isinstance(entry, dict)
            or entry.get("type") != EXPECTED_WALLPAPER_COMPILED_REFERENCE_TYPE
            or entry.get("reference") != EXPECTED_WALLPAPER_COMPILED_REFERENCE
            or entry.get("payload") != EXPECTED_WALLPAPER_COMPILED_PATH
        ):
            fail(f"{label} compiled wallpaper entry {qualifier} does not resolve to the JPEG")
    if artifact_kind == "runtime-resource-overlay":
        compiled_overlay = compiled.get("compiled_overlay")
        if (
            not isinstance(compiled_overlay, str)
            or not compiled_overlay.endswith(
                "framework-res__meomeo_arm64__auto_generated_rro_vendor.apk"
            )
        ):
            fail(f"{label} has no compiled framework RRO APK path")
        required_hash(
            compiled.get("compiled_overlay_sha256"),
            f"{label} compiled.compiled_overlay_sha256",
        )
        if compiled.get("overlay_target_package") != "android":
            fail(f"{label} compiled framework RRO does not target android")
        if compiled.get("overlay_is_static") is not True or compiled.get("overlay_priority") != 0:
            fail(f"{label} compiled framework RRO is not static with priority 0")
        base_resource_id = compiled.get("base_resource_id")
        if base_resource_id != EXPECTED_WALLPAPER_BASE_RESOURCE_ID:
            fail(
                f"{label} compiled base wallpaper resource ID is not the reviewed Android 16 ID: "
                f"expected {EXPECTED_WALLPAPER_BASE_RESOURCE_ID}, got {base_resource_id!r}"
            )
        overlay_resource_id = compiled.get("overlay_resource_id")
        if (
            not isinstance(overlay_resource_id, str)
            or re.fullmatch(r"0x[0-9a-fA-F]{8}", overlay_resource_id) is None
        ):
            fail(f"{label} has an invalid compiled RRO wallpaper resource ID")
        if compiled.get("idmap_id_binding") != (
            f"{EXPECTED_WALLPAPER_BASE_RESOURCE_ID} -> {overlay_resource_id}"
        ):
            fail(f"{label} has an invalid offline idmap wallpaper ID binding")
        if compiled.get("idmap_mode") != "offline-probe-ignore-overlayable":
            fail(f"{label} has an invalid offline idmap probe mode")
        qualifier_lookups = compiled.get("qualifier_lookups")
        if not isinstance(qualifier_lookups, dict) or set(qualifier_lookups) != set(
            EXPECTED_WALLPAPER_QUALIFIER_LOOKUPS
        ):
            fail(f"{label} does not cover all offline wallpaper qualifier lookups")
        for qualifier, expected_path in EXPECTED_WALLPAPER_QUALIFIER_LOOKUPS.items():
            lookup = qualifier_lookups.get(qualifier)
            if not isinstance(lookup, dict):
                fail(f"{label} has no structured offline lookup for {qualifier}")
            if lookup.get("resolved_path") != expected_path:
                fail(
                    f"{label} offline lookup {qualifier} resolved unexpectedly: "
                    f"expected {expected_path!r}, got {lookup.get('resolved_path')!r}"
                )
            if lookup.get("type") != EXPECTED_WALLPAPER_COMPILED_REFERENCE_TYPE:
                fail(f"{label} offline lookup {qualifier} is not TYPE_REFERENCE")
            resolved_id = lookup.get("resolved_resource_id")
            if (
                not isinstance(resolved_id, str)
                or re.fullmatch(r"0x[0-9a-fA-F]{8}", resolved_id) is None
                or int(resolved_id, 16) & 0x00FFFFFF
                != int(compiled_payload_id, 16) & 0x00FFFFFF
            ):
                fail(f"{label} offline lookup {qualifier} does not target the compiled JPEG resource")
            if lookup.get("overlay_payload_resource_id") != compiled_payload_id:
                fail(f"{label} offline lookup {qualifier} is not bound to the compiled JPEG resource ID")
            if not isinstance(lookup.get("raw"), str) or not lookup["raw"].strip():
                fail(f"{label} offline lookup {qualifier} has no raw idmap evidence")
        if compiled.get("runtime_idmap") != "not generated during offline build; verify after boot":
            fail(f"{label} has an invalid runtime idmap status")
    compiled_paths = compiled.get("compiled_resource_paths")
    if (
        not isinstance(compiled_paths, list)
        or compiled_paths != [EXPECTED_WALLPAPER_COMPILED_PATH]
    ):
        fail(f"{label} compiled wallpaper payload evidence is incomplete")
    if source_sha256 != EXPECTED_WALLPAPER_SOURCE_SHA256:
        fail(
            f"{label} source digest does not match the reviewed wallpaper: "
            f"expected {EXPECTED_WALLPAPER_SOURCE_SHA256}, got {source_sha256}"
        )
    return proof, actual_hash, value


def parse_key_value_file(path: Path, label: str) -> dict[str, str]:
    regular_file(path, label)
    result: dict[str, str] = {}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read {label} {path}: {exc}")
    for line in lines:
        if not line or line.lstrip().startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        result[key.strip()] = value.strip()
    return result


def parse_android_api_version(value: str, label: str) -> tuple[int, int | None]:
    """Parse the Android API spelling used by ``source.properties``.

    Android 16 has a minor API level (for example ``36.1``).  The managed
    image identity still binds to the major SDK API (36), so callers must
    retain the raw spelling while comparing the parsed major/minor pair.
    Leading zeroes, suffixes, and additional components are rejected rather
    than silently normalized.
    """
    match = ANDROID_API_VERSION_RE.fullmatch(value)
    if match is None:
        fail(f"{label} must be a decimal Android API version in major[.minor] form; got {value!r}")
    major = int(match.group(1))
    minor = int(match.group(2)) if match.group(2) is not None else None
    return major, minor


def validate_api_version_binding(
    source_properties: dict[str, str],
    label: str,
    build_properties_path: Path | None = None,
) -> None:
    """Bind source metadata to the base and full SDK values in ``build.prop``.

    ``AndroidVersion.ApiLevel`` is the package metadata spelling and may be
    ``36`` or ``36.1``.  ``ro.build.version.sdk`` is the major SDK value,
    while ``ro.build.version.sdk_full`` carries the minor level when one is
    present.  This keeps API 36.1 intact and rejects a source metadata file
    paired with a different minor or major SDK.
    """
    raw_source = source_properties.get("AndroidVersion.ApiLevel")
    if raw_source is None:
        fail(f"{label} AndroidVersion.ApiLevel must be present")
    source_major, source_minor = parse_android_api_version(raw_source, f"{label} AndroidVersion.ApiLevel")
    if source_major != API_LEVEL:
        fail(
            f"{label} AndroidVersion.ApiLevel major must be {API_LEVEL}; "
            f"got {source_major} from {raw_source!r}"
        )
    if build_properties_path is None:
        return

    build = parse_key_value_file(build_properties_path, f"{label} build properties")
    base_values = [
        (key, build[key])
        for key in ("ro.build.version.sdk", "ro.system.build.version.sdk")
        if key in build
    ]
    if not base_values:
        fail(
            f"{label} build properties must include ro.build.version.sdk or "
            "ro.system.build.version.sdk to bind AndroidVersion.ApiLevel"
        )
    parsed_base: list[tuple[str, int]] = []
    for key, raw in base_values:
        major, minor = parse_android_api_version(raw, f"{label} build property {key}")
        if minor is not None:
            fail(f"{label} build property {key} must contain the base major API only; got {raw!r}")
        if major != API_LEVEL:
            fail(f"{label} build property {key} must be {API_LEVEL}; got {raw!r}")
        parsed_base.append((key, major))
    if len({major for _key, major in parsed_base}) != 1:
        fail(f"{label} build properties disagree on the base SDK API")

    full_values = [
        (key, build[key])
        for key in ("ro.build.version.sdk_full", "ro.system.build.version.sdk_full")
        if key in build
    ]
    if source_minor is not None and not full_values:
        fail(
            f"{label} build properties must include ro.build.version.sdk_full or "
            "ro.system.build.version.sdk_full for a minor Android API"
        )
    parsed_full: list[tuple[str, int, int | None, str]] = []
    for key, raw in full_values:
        major, minor = parse_android_api_version(raw, f"{label} build property {key}")
        if major != API_LEVEL:
            fail(f"{label} build property {key} must have major API {API_LEVEL}; got {raw!r}")
        parsed_full.append((key, major, minor, raw))
    if len({(major, minor, raw) for _key, major, minor, raw in parsed_full}) > 1:
        fail(f"{label} build properties disagree on the full SDK API")
    if parsed_full:
        _key, _major, full_minor, full_raw = parsed_full[0]
        if source_minor is None:
            if full_minor not in (None, 0):
                fail(
                    f"{label} AndroidVersion.ApiLevel {raw_source!r} does not identify "
                    f"the full SDK API {full_raw!r}"
                )
        elif full_raw != raw_source:
            fail(
                f"{label} AndroidVersion.ApiLevel {raw_source!r} does not match "
                f"the full SDK API {full_raw!r}"
            )


def validate_source_properties_input(
    path: Path,
    label: str,
    build_properties_path: Path | None = None,
) -> dict[str, str]:
    """Validate the upstream source-built metadata before packaging it.

    AOSP's goldfish ``emu_img_zip`` rule expands the standard ARM64 system
    image template.  That template identifies a normal AOSP image with
    ``SystemImage.TagId=default`` and normally has no ``Pkg.Path`` field.  It
    is still the correct source-built input when the surrounding product and
    provenance identify ``meomeo_arm64``.  SDK/GMS tags remain rejected here;
    the package writer adds the managed MeoMeo tag below after this check.
    """
    properties = parse_key_value_file(path, label)
    if properties.get("SystemImage.Abi") != ABI:
        fail(f"{label} SystemImage.Abi must be {ABI!r}; got {properties.get('SystemImage.Abi')!r}")
    validate_api_version_binding(properties, label, build_properties_path)
    tag = properties.get("SystemImage.TagId")
    if tag not in {None, "default", "meomeo"}:
        fail(f"{label} has an unsupported system-image tag {tag!r}")
    package_path = properties.get("Pkg.Path")
    if package_path is not None and package_path != IMAGE_PACKAGE:
        fail(f"{label} Pkg.Path must be {IMAGE_PACKAGE!r} when present; got {package_path!r}")
    return properties


MANAGED_SOURCE_PROPERTY_OVERRIDES = {
    "Pkg.Desc": "MeoMeoPlayer Android 16 ARM64",
    "Pkg.Path": IMAGE_PACKAGE,
    "SystemImage.TagId": "meomeo",
    "SystemImage.TagDisplay": "MeoMeo Android",
    "SystemImage.Source": "meomeoplayer-aosp-product",
}


def write_managed_source_properties(
    source: Path,
    destination: Path,
    label: str,
    build_properties_path: Path | None = None,
) -> None:
    """Write package metadata with an explicit MeoMeo identity.

    The source file is retained as a hashed input under the emulator export;
    this output is the package-facing metadata consumed by the loader.  Only
    identity fields are normalized.  Other AOSP fields, such as dependency or
    GPU metadata, are preserved verbatim for the emulator runtime.
    """
    if build_properties_path is None:
        candidate = source.parent / "build.prop"
        if lexists(candidate):
            build_properties_path = candidate
    validate_source_properties_input(source, label, build_properties_path)
    regular_file(source, label)
    try:
        lines = source.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read {label} {source}: {exc}")
    output: list[str] = []
    override_keys = set(MANAGED_SOURCE_PROPERTY_OVERRIDES)
    for line in lines:
        key = line.split("=", 1)[0].strip() if "=" in line else None
        if key in override_keys:
            continue
        output.append(line)
    output.extend(f"{key}={value}" for key, value in MANAGED_SOURCE_PROPERTY_OVERRIDES.items())
    destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    destination.write_text("\n".join(output) + "\n", encoding="utf-8")
    os.chmod(destination, 0o644)


def fallback_android_api_version(build_properties_path: Path | None) -> str:
    """Return the source metadata API spelling for a legacy export layout.

    Some product exports do not carry ``source.properties`` beside the
    flattened emulator inputs.  The package writer still has the canonical
    ``build.prop`` in that layout, so derive the metadata from its SDK
    properties instead of silently dropping a minor API level.  A missing SDK
    declaration retains the historical major-only fallback used by small
    development fixtures; a declared, malformed, or conflicting SDK value is
    rejected before any package output is written.
    """
    if build_properties_path is None or not lexists(build_properties_path):
        return str(API_LEVEL)

    build = parse_key_value_file(build_properties_path, "guest build properties")
    base_values = [
        (key, build[key])
        for key in ("ro.build.version.sdk", "ro.system.build.version.sdk")
        if key in build
    ]
    parsed_base: list[tuple[str, int]] = []
    for key, raw in base_values:
        major, minor = parse_android_api_version(raw, f"guest build property {key}")
        if minor is not None:
            fail(f"guest build property {key} must contain the base major API only; got {raw!r}")
        if major != API_LEVEL:
            fail(f"guest build property {key} must be {API_LEVEL}; got {raw!r}")
        parsed_base.append((key, major))
    if len({major for _key, major in parsed_base}) > 1:
        fail("guest build properties disagree on the base SDK API")

    full_values = [
        (key, build[key])
        for key in ("ro.build.version.sdk_full", "ro.system.build.version.sdk_full")
        if key in build
    ]
    parsed_full: list[tuple[int, int | None, str]] = []
    for key, raw in full_values:
        major, minor = parse_android_api_version(raw, f"guest build property {key}")
        if major != API_LEVEL:
            fail(f"guest build property {key} must have major API {API_LEVEL}; got {raw!r}")
        parsed_full.append((major, minor, raw))
    if len({(major, minor, raw) for major, minor, raw in parsed_full}) > 1:
        fail("guest build properties disagree on the full SDK API")
    if parsed_full:
        return parsed_full[0][2]
    return str(API_LEVEL)


def parse_hash_inventory(path: Path, label: str) -> dict[str, str]:
    regular_file(path, label)
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(maxsplit=1)
        if len(parts) != 2 or not HASH_RE.fullmatch(parts[0]):
            fail(f"{label} has an invalid hash line: {line!r}")
        digest, name = parts
        result[Path(name.strip().lstrip("*" )).name] = digest.lower()
    if not result:
        fail(f"{label} is empty")
    return result


def parse_emulator_input_inventory(path: Path, label: str = "emulator input hashes") -> dict[str, str]:
    """Parse the hash list emitted from inside PRODUCT_OUT/emulator.

    The final Linux builder writes paths such as ``./arm64-v8a/system.img``
    and currently emits the same line twice while assembling the report.  A
    duplicate with the same digest is harmless; conflicting duplicates are a
    provenance failure.  The returned keys are relative to the ABI root, for
    example ``system.img`` or ``data/userdata.img``.
    """
    regular_file(path, label)
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(maxsplit=1)
        if len(parts) != 2 or not HASH_RE.fullmatch(parts[0]):
            fail(f"{label} has an invalid hash line: {line!r}")
        raw_name = parts[1].strip()
        if raw_name.startswith("./"):
            raw_name = raw_name[2:]
        candidate = PurePosixPath(raw_name)
        if candidate.is_absolute() or "\\" in raw_name or ".." in candidate.parts:
            fail(f"{label} contains an unsafe path: {raw_name!r}")
        parts_tuple = candidate.parts
        if parts_tuple[:1] != ("arm64-v8a",) or len(parts_tuple) == 1:
            fail(f"{label} path must be under arm64-v8a: {raw_name!r}")
        relative = PurePosixPath(*parts_tuple[1:]).as_posix()
        digest = parts[0].lower()
        previous = result.get(relative)
        if previous is not None and previous != digest:
            fail(f"{label} contains conflicting hashes for {relative}")
        result[relative] = digest
    if not result:
        fail(f"{label} is empty")
    return result


def validate_emulator_input_tree(root: Path, hashes: dict[str, str]) -> None:
    """Bind every regular canonical emulator input to its separate inventory."""
    root = directory(root, "canonical emulator input root")
    seen: set[str] = set()
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in files:
            source = current_path / name
            if source.is_symlink():
                fail(f"canonical emulator input tree contains a symlink: {source}")
            regular_file(source, "canonical emulator input")
            relative = source.relative_to(root).as_posix()
            expected = hashes.get(relative)
            if expected is None:
                fail(f"emulator input hash record does not contain {relative}")
            actual = sha256_file(source)
            if actual != expected:
                fail(f"canonical emulator input {relative} SHA-256 mismatch: expected {expected}, got {actual}")
            seen.add(relative)
    missing = sorted(set(hashes) - seen)
    if missing:
        fail(f"emulator input hash record names missing files: {missing[0]}")


def canonical_emulator_context(
    product_out: Path,
    supplied_hashes: Path | None,
) -> tuple[Path | None, dict[str, str], Path | None]:
    """Locate the final builder's emulator/arm64-v8a export, if present."""
    root = product_out / EMULATOR_ROOT_RELATIVE
    if not lexists(root):
        return None, {}, None
    directory(root, "canonical emulator input root")
    inventory_path = named_guest_input(
        supplied_hashes or (product_out / EMULATOR_INPUT_HASHES_FILENAME),
        EMULATOR_INPUT_HASHES_FILENAME,
        "emulator input hashes",
    )
    hashes = parse_emulator_input_inventory(inventory_path)
    validate_emulator_input_tree(root, hashes)
    validate_source_properties_input(
        root / "source.properties",
        "canonical emulator source.properties",
        root / "build.prop",
    )
    return root, hashes, inventory_path


GUEST_SOURCE_TREE_PATHS = {
    "overlay": "GuestOS/device/meomeo/meomeo_arm64",
    "guest-home": "GuestTools/MeoMeoHome",
    "guest-root": "GuestTools/MeoMeoRoot",
    "systemui": "GuestOS/systemui",
}
# The browser role is optional only for already-produced legacy exports.  A
# new export that records this row must also carry a browser APK proof; the
# package gate below enforces that pair instead of weakening the four core
# source-tree requirements above.
GUEST_OPTIONAL_SOURCE_TREE_PATHS = {
    # The Java foundation is staged once into the AOSP device tree and
    # compiled into each product APK. Keep this optional for already-produced
    # legacy exports, but bind it whenever a newer browser-aware export records
    # the shared source tree.
    "guest-ui": "GuestTools/MeoMeoUI",
    "guest-browser": "GuestTools/MeoMeoBrowser",
}
GUEST_SOURCE_FILE_PATHS = {
    "safety-center-patch-script": "Scripts/patch-guest-safety-center.py",
    "safety-center-patch-report": ".meomeoplayer-safety-center-patch.json",
    "safety-center-patch-report-export": SAFETY_CENTER_PATCH_RECEIPT_FILENAME,
    "safety-center-config": SAFETY_CENTER_CONFIG_RELATIVE,
    "safety-center-strings": SAFETY_CENTER_STRINGS_RELATIVE,
    "goldfish-emu-img-zip-base": "device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk@HEAD",
    "goldfish-emu-img-zip-patched": "device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk",
    "goldfish-emu-img-zip-patch": "device/generic/goldfish/build/tasks.workaround/emu_img_zip.mk.meomeoplayer.patch",
}
# Newer Linux guest exports also record the source and applied receipt for the
# gfxstream bind/sync compatibility patch.  These records are optional for
# older, already-built guest exports, but when present they must be typed and
# path-bound just like the required source inventory rows.
GUEST_OPTIONAL_SOURCE_FILE_PATHS = {
    # Native AOSP DeskClock/DocumentsUI modernization is resource-only and
    # remains optional for legacy exports. A newer export must carry the
    # complete helper/provenance/receipt set so the package boundary cannot
    # silently accept an unrecorded app overlay.
    "system-apps-modernization-script": SYSTEM_APPS_MODERNIZATION_SCRIPT_RELATIVE,
    "system-apps-modernization-provenance": SYSTEM_APPS_MODERNIZATION_PROVENANCE_RELATIVE,
    "system-apps-modernization-report": SYSTEM_APPS_MODERNIZATION_REPORT_RELATIVE,
    "system-apps-modernization-report-export": SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
    "system-apps-ui-patches-script": SYSTEM_APPS_UI_PATCH_SCRIPT_RELATIVE,
    "system-apps-ui-patches-provenance": SYSTEM_APPS_UI_PATCH_PROVENANCE_RELATIVE,
    "system-apps-ui-patches-deskclock": SYSTEM_APPS_UI_PATCH_DESKCLOCK_RELATIVE,
    "system-apps-ui-patches-documentsui": SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_RELATIVE,
    "system-apps-ui-patches-report": SYSTEM_APPS_UI_PATCH_REPORT_RELATIVE,
    "system-apps-ui-patches-report-export": SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
    # Quickstep records are optional for old Android 16 exports.  A present
    # navigation tree/patch/report set is accepted only under these exact
    # role names and suffixes; unknown rows remain rejected below.
    "navigation": "GuestOS/navigation",
    "quickstep-navigation-patch-script": QUICKSTEP_NAVIGATION_PATCH_SCRIPT_RELATIVE,
    "quickstep-navigation-patch": QUICKSTEP_NAVIGATION_PATCH_RELATIVE,
    "quickstep-navigation-patch-report": QUICKSTEP_NAVIGATION_PATCH_REPORT_RELATIVE,
    "quickstep-navigation-patch-report-export": QUICKSTEP_NAVIGATION_PATCH_REPORT_EXPORT_RELATIVE,
    "quickstep-modern-recents-patch-script": QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_RELATIVE,
    "quickstep-modern-recents-patch": QUICKSTEP_MODERN_RECENTS_PATCH_RELATIVE,
    "quickstep-modern-recents-v12-legacy-patch": QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE,
    "quickstep-modern-recents-patch-report": QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_RELATIVE,
    "quickstep-modern-recents-patch-report-export": QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_EXPORT_RELATIVE,
    "quickstep-config-preload-readiness-patch-script": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE,
    "quickstep-config-preload-readiness-patch": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE,
    "quickstep-config-preload-readiness-provenance": QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE,
    "quickstep-config-preload-readiness-patch-report": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_RELATIVE,
    "quickstep-config-preload-readiness-patch-report-export": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_EXPORT_RELATIVE,
    "quickstep-landscape-recents-balance-patch-script": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_RELATIVE,
    "quickstep-landscape-recents-balance-patch": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE,
    "quickstep-landscape-recents-balance-legacy-patch": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_RELATIVE,
    "quickstep-landscape-recents-balance-provenance": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_RELATIVE,
    "quickstep-landscape-recents-balance-patch-report": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_RELATIVE,
    "quickstep-landscape-recents-balance-patch-report-export": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_EXPORT_RELATIVE,
    "quickstep-landscape-recents-balance-source": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE,
    "quickstep-landscape-recents-balance-task-view-source": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE,
    "quickstep-landscape-recents-balance-clear-all-source": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE,
    "quickstep-landscape-recents-diagnostics-patch-script": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_RELATIVE,
    "quickstep-landscape-recents-diagnostics-patch": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE,
    "quickstep-landscape-recents-diagnostics-legacy-patch": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_RELATIVE,
    "quickstep-landscape-recents-diagnostics-provenance": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_RELATIVE,
    "quickstep-landscape-recents-diagnostics-patch-report": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_RELATIVE,
    "quickstep-landscape-recents-diagnostics-patch-report-export": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_EXPORT_RELATIVE,
    "quickstep-landscape-recents-diagnostics-recents-source": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE,
    "quickstep-landscape-recents-diagnostics-touch-service-source": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE,
    "systemui-compact-qs-patch": SYSTEMUI_COMPACT_QS_PATCH_RELATIVE,
    "systemui-compact-qs-v18-patch": SYSTEMUI_COMPACT_QS_V18_PATCH_RELATIVE,
    "systemui-compact-qs-v19-patch": SYSTEMUI_COMPACT_QS_V19_PATCH_RELATIVE,
    "systemui-compact-qs-patch-script": SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE,
    "systemui-compact-qs-provenance": SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE,
    "systemui-compact-qs-legacy-patch": SYSTEMUI_COMPACT_QS_LEGACY_PATCH_RELATIVE,
    "systemui-compact-qs-alpha2-patch": SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_RELATIVE,
    "systemui-compact-qs-alpha2-provenance": SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_RELATIVE,
    "systemui-overlay-validator": SYSTEMUI_OVERLAY_VALIDATOR_RELATIVE,
    "systemui-compact-qs-patch-report": SYSTEMUI_COMPACT_QS_PATCH_REPORT_RELATIVE,
    "systemui-compact-qs-patch-report-export": SYSTEMUI_COMPACT_QS_PATCH_REPORT_EXPORT_RELATIVE,
    "systemui-statusbar-battery-patch": SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE,
    "systemui-statusbar-battery-patch-script": SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE,
    "systemui-statusbar-battery-patch-report": SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_RELATIVE,
    "systemui-statusbar-battery-patch-report-export": SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_EXPORT_RELATIVE,
    "systemui-compact-notification-width-patch": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE,
    "systemui-compact-notification-width-patch-script": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE,
    "systemui-compact-notification-width-patch-report": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_RELATIVE,
    "systemui-compact-notification-width-patch-report-export": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_EXPORT_RELATIVE,
    "systemui-finite-qs-expansion-patch": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE,
    "systemui-finite-qs-expansion-patch-script": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_RELATIVE,
    "systemui-finite-qs-expansion-provenance": SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_RELATIVE,
    "systemui-finite-qs-expansion-patch-report": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_RELATIVE,
    "systemui-finite-qs-expansion-patch-report-export": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_EXPORT_RELATIVE,
    "wms-boot-lock-patch": WMS_BOOT_LOCK_PATCH_RELATIVE,
    "wms-boot-lock-patch-script": WMS_BOOT_LOCK_PATCH_SCRIPT_RELATIVE,
    "wms-boot-lock-provenance": WMS_BOOT_LOCK_PROVENANCE_RELATIVE,
    "wms-boot-lock-patch-report": WMS_BOOT_LOCK_PATCH_REPORT_RELATIVE,
    "wms-boot-lock-patch-report-export": WMS_BOOT_LOCK_PATCH_REPORT_EXPORT_RELATIVE,
    "wms-boot-lock-source": WMS_BOOT_LOCK_SOURCE_FILE,
    "systemui-compact-notification-scroll-patch": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE,
    "systemui-compact-notification-scroll-patch-script": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE,
    "systemui-compact-notification-scroll-patch-report": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_RELATIVE,
    "systemui-compact-notification-scroll-patch-report-export": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_EXPORT_RELATIVE,
    "systemui-continuous-corners-patch": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE,
    "systemui-continuous-corners-patch-script": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_RELATIVE,
    "systemui-continuous-corners-provenance": SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE,
    "systemui-continuous-corners-patch-report": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_RELATIVE,
    "systemui-continuous-corners-patch-report-export": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_EXPORT_RELATIVE,
    "systemui-compact-qs-footer-patch": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE,
    "systemui-compact-qs-footer-patch-script": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_RELATIVE,
    "systemui-compact-qs-footer-provenance": SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE,
    "systemui-compact-qs-footer-validator": SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_RELATIVE,
    "systemui-compact-qs-footer-patch-report": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_RELATIVE,
    "systemui-compact-qs-footer-patch-report-export": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_EXPORT_RELATIVE,
    "volume-panel-patch-script": SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_RELATIVE,
    "volume-panel-patch-report": SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_RELATIVE,
    "volume-panel-patch-report-export": SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_EXPORT_RELATIVE,
    "permission-dialog-patch-script": PERMISSION_DIALOG_PATCH_SCRIPT_RELATIVE,
    "permission-dialog-patch-report": ".meomeoplayer-permission-dialog-patch.json",
    "permission-dialog-patch-report-export": PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
    "permission-dialog-styles": PERMISSION_DIALOG_STYLES_RELATIVE,
    "gfxstream-bind-sync-patch": "GuestOS/patches/new0009-colorbuffer-bind-sync-compatibility.patch",
    "gfxstream-bind-sync-report": ".meomeoplayer-gfxstream-bind-sync-patch.json",
    "gfxstream-bind-sync-report-export": "meomeoplayer-gfxstream-bind-sync-patch.json",
    "gfxstream-process-metadata-patch": GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE,
    "gfxstream-process-metadata-patch-script": GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE,
    "gfxstream-process-metadata-report": GFXSTREAM_PROCESS_METADATA_PATCH_REPORT_RELATIVE,
    "gfxstream-process-metadata-report-export": GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
    "renderengine-context-priority-patch": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE,
    "renderengine-context-priority-patch-script": RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE,
    "renderengine-context-priority-provenance": RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE,
    "renderengine-context-priority-report": RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE,
    "renderengine-context-priority-report-export": RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
}
GUEST_SOURCE_SUFFIX_PATHS = {
    "system-apps-modernization-script",
    "system-apps-modernization-provenance",
    "system-apps-modernization-report",
    "system-apps-modernization-report-export",
    "system-apps-ui-patches-script",
    "system-apps-ui-patches-provenance",
    "system-apps-ui-patches-deskclock",
    "system-apps-ui-patches-documentsui",
    "system-apps-ui-patches-report",
    "system-apps-ui-patches-report-export",
    "safety-center-patch-script",
    "safety-center-patch-report",
    "safety-center-patch-report-export",
    "navigation",
    "quickstep-navigation-patch-script",
    "quickstep-navigation-patch",
    "quickstep-navigation-patch-report",
    "quickstep-navigation-patch-report-export",
    "quickstep-modern-recents-patch-script",
    "quickstep-modern-recents-patch",
    "quickstep-modern-recents-v12-legacy-patch",
    "quickstep-modern-recents-patch-report",
    "quickstep-modern-recents-patch-report-export",
    "quickstep-config-preload-readiness-patch-script",
    "quickstep-config-preload-readiness-patch",
    "quickstep-config-preload-readiness-provenance",
    "quickstep-config-preload-readiness-patch-report",
    "quickstep-config-preload-readiness-patch-report-export",
    "quickstep-landscape-recents-balance-patch-script",
    "quickstep-landscape-recents-balance-patch",
    "quickstep-landscape-recents-balance-legacy-patch",
    "quickstep-landscape-recents-balance-provenance",
    "quickstep-landscape-recents-balance-patch-report",
    "quickstep-landscape-recents-balance-patch-report-export",
    "quickstep-landscape-recents-balance-source",
    "quickstep-landscape-recents-balance-task-view-source",
    "quickstep-landscape-recents-balance-clear-all-source",
    "quickstep-landscape-recents-diagnostics-patch-script",
    "quickstep-landscape-recents-diagnostics-patch",
    "quickstep-landscape-recents-diagnostics-legacy-patch",
    "quickstep-landscape-recents-diagnostics-provenance",
    "quickstep-landscape-recents-diagnostics-patch-report",
    "quickstep-landscape-recents-diagnostics-patch-report-export",
    "quickstep-landscape-recents-diagnostics-recents-source",
    "quickstep-landscape-recents-diagnostics-touch-service-source",
    "systemui-compact-qs-patch",
    "systemui-compact-qs-v18-patch",
    "systemui-compact-qs-v19-patch",
    "systemui-compact-qs-patch-script",
    "systemui-compact-qs-provenance",
    "systemui-compact-qs-legacy-patch",
    "systemui-compact-qs-alpha2-patch",
    "systemui-compact-qs-alpha2-provenance",
    "systemui-overlay-validator",
    "systemui-compact-qs-patch-report",
    "systemui-compact-qs-patch-report-export",
    "systemui-statusbar-battery-patch",
    "systemui-statusbar-battery-patch-script",
    "systemui-statusbar-battery-patch-report",
    "systemui-statusbar-battery-patch-report-export",
    "systemui-compact-notification-width-patch",
    "systemui-compact-notification-width-patch-script",
    "systemui-compact-notification-width-patch-report",
    "systemui-compact-notification-width-patch-report-export",
    "systemui-finite-qs-expansion-patch",
    "systemui-finite-qs-expansion-patch-script",
    "systemui-finite-qs-expansion-provenance",
    "systemui-finite-qs-expansion-patch-report",
    "systemui-finite-qs-expansion-patch-report-export",
    "wms-boot-lock-patch",
    "wms-boot-lock-patch-script",
    "wms-boot-lock-provenance",
    "wms-boot-lock-patch-report",
    "wms-boot-lock-patch-report-export",
    "wms-boot-lock-source",
    "systemui-compact-notification-scroll-patch",
    "systemui-compact-notification-scroll-patch-script",
    "systemui-compact-notification-scroll-patch-report",
    "systemui-compact-notification-scroll-patch-report-export",
    "systemui-continuous-corners-patch",
    "systemui-continuous-corners-patch-script",
    "systemui-continuous-corners-provenance",
    "systemui-continuous-corners-patch-report",
    "systemui-continuous-corners-patch-report-export",
    "systemui-compact-qs-footer-patch",
    "systemui-compact-qs-footer-patch-script",
    "systemui-compact-qs-footer-provenance",
    "systemui-compact-qs-footer-validator",
    "systemui-compact-qs-footer-patch-report",
    "systemui-compact-qs-footer-patch-report-export",
    "volume-panel-patch-script",
    "volume-panel-patch-report",
    "volume-panel-patch-report-export",
    "permission-dialog-patch-script",
    "permission-dialog-patch-report",
    "permission-dialog-patch-report-export",
    "permission-dialog-styles",
    "gfxstream-bind-sync-patch",
    "gfxstream-bind-sync-report",
    "gfxstream-bind-sync-report-export",
    "gfxstream-process-metadata-patch",
    "gfxstream-process-metadata-patch-script",
    "gfxstream-process-metadata-report",
    "gfxstream-process-metadata-report-export",
    "renderengine-context-priority-patch",
    "renderengine-context-priority-patch-script",
    "renderengine-context-priority-provenance",
    "renderengine-context-priority-report",
    "renderengine-context-priority-report-export",
}
QUICKSTEP_SOURCE_ROLES = frozenset(
    {
        "navigation",
        "quickstep-navigation-patch-script",
        "quickstep-navigation-patch",
        "quickstep-navigation-patch-report",
        "quickstep-navigation-patch-report-export",
    }
)
QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES = frozenset(
    {
        "quickstep-modern-recents-patch-script",
        "quickstep-modern-recents-patch",
        "quickstep-modern-recents-v12-legacy-patch",
        "quickstep-modern-recents-patch-report",
        "quickstep-modern-recents-patch-report-export",
    }
)
QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES = frozenset(
    {
        "quickstep-landscape-recents-balance-patch-script",
        "quickstep-landscape-recents-balance-patch",
        "quickstep-landscape-recents-balance-provenance",
        "quickstep-landscape-recents-balance-patch-report",
        "quickstep-landscape-recents-balance-patch-report-export",
        "quickstep-landscape-recents-balance-source",
        "quickstep-landscape-recents-balance-task-view-source",
        "quickstep-landscape-recents-balance-clear-all-source",
    }
)
QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES = frozenset(
    {
        "quickstep-landscape-recents-diagnostics-patch-script",
        "quickstep-landscape-recents-diagnostics-patch",
        "quickstep-landscape-recents-diagnostics-provenance",
        "quickstep-landscape-recents-diagnostics-patch-report",
        "quickstep-landscape-recents-diagnostics-patch-report-export",
        "quickstep-landscape-recents-diagnostics-recents-source",
        "quickstep-landscape-recents-diagnostics-touch-service-source",
    }
)
QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES = frozenset(
    QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_INVENTORY_ROLES.values()
)
SYSTEMUI_COMPACT_QS_SOURCE_ROLES = frozenset(
    {
        "systemui-compact-qs-patch",
        "systemui-compact-qs-patch-script",
        "systemui-compact-qs-patch-report",
        "systemui-compact-qs-patch-report-export",
    }
)
SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES = frozenset(
    {
        "systemui-compact-qs-legacy-patch",
        "systemui-compact-qs-alpha2-patch",
        "systemui-compact-qs-alpha2-provenance",
        "systemui-compact-qs-v18-patch",
        "systemui-compact-qs-v19-patch",
    }
)
SYSTEMUI_OVERLAY_VALIDATOR_SOURCE_ROLE = "systemui-overlay-validator"
SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE = "systemui-compact-qs-provenance"
SYSTEMUI_COMPACT_QS_V18_PREDECESSOR_SOURCE_ROLE = "systemui-compact-qs-v18-patch"
SYSTEMUI_COMPACT_QS_V19_PREDECESSOR_SOURCE_ROLE = "systemui-compact-qs-v19-patch"
SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES = frozenset(
    {
        "systemui-statusbar-battery-patch",
        "systemui-statusbar-battery-patch-script",
        "systemui-statusbar-battery-patch-report",
        "systemui-statusbar-battery-patch-report-export",
    }
)
SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES = frozenset(
    {
        "systemui-compact-notification-width-patch",
        "systemui-compact-notification-width-patch-script",
        "systemui-compact-notification-width-patch-report",
        "systemui-compact-notification-width-patch-report-export",
    }
)
SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES = frozenset(
    {
        *SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_INVENTORY_ROLES.values(),
        SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SOURCE_ROLE,
    }
)
SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES = frozenset(
    {
        "systemui-compact-notification-scroll-patch",
        "systemui-compact-notification-scroll-patch-script",
        "systemui-compact-notification-scroll-patch-report",
        "systemui-compact-notification-scroll-patch-report-export",
    }
)
SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES = frozenset(
    {
        "systemui-continuous-corners-patch",
        "systemui-continuous-corners-patch-script",
        "systemui-continuous-corners-provenance",
        "systemui-continuous-corners-patch-report",
        "systemui-continuous-corners-patch-report-export",
    }
)
SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES = frozenset(
    {
        "systemui-compact-qs-footer-patch",
        "systemui-compact-qs-footer-patch-script",
        "systemui-compact-qs-footer-provenance",
        "systemui-compact-qs-footer-validator",
        "systemui-compact-qs-footer-patch-report",
        "systemui-compact-qs-footer-patch-report-export",
    }
)
PERMISSION_DIALOG_SOURCE_ROLES = frozenset(
    {
        "permission-dialog-patch-script",
        "permission-dialog-patch-report",
        "permission-dialog-patch-report-export",
        "permission-dialog-styles",
    }
)
GUEST_BROWSER_SOURCE_ROLES = frozenset({"guest-browser"})
GUEST_UI_SOURCE_ROLES = frozenset({"guest-ui"})
SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES = frozenset(
    {
        "system-apps-modernization-script",
        "system-apps-modernization-provenance",
        "system-apps-modernization-report",
        "system-apps-modernization-report-export",
    }
)
SYSTEM_APPS_UI_PATCH_SOURCE_ROLES = frozenset(
    {
        "system-apps-ui-patches-script",
        "system-apps-ui-patches-provenance",
        "system-apps-ui-patches-deskclock",
        "system-apps-ui-patches-documentsui",
        "system-apps-ui-patches-report",
        "system-apps-ui-patches-report-export",
    }
)


def _validate_guest_source_path(role: str, raw_path: str, expected_suffix: str) -> None:
    """Validate a producer path while retaining it exactly as recorded.

    The tree records contain the builder's absolute Linux paths, while
    the goldfish records intentionally contain repository-relative paths.  We
    validate the role-specific suffix instead of rewriting either form or
    checking the old remote path on the Mac.
    """
    if not raw_path or "\x00" in raw_path or "\\" in raw_path or any(character.isspace() for character in raw_path):
        fail(f"guest source hashes has an unsafe path for {role}: {raw_path!r}")
    path = PurePosixPath(raw_path)
    if ".." in path.parts or "." in path.parts:
        fail(f"guest source hashes has an unsafe path for {role}: {raw_path!r}")
    if (
        role in GUEST_SOURCE_TREE_PATHS
        or role in GUEST_OPTIONAL_SOURCE_TREE_PATHS
        or role in GUEST_SOURCE_SUFFIX_PATHS
    ):
        if not (raw_path == expected_suffix or raw_path.endswith("/" + expected_suffix)):
            fail(f"guest source hashes has an unexpected {role} path: {raw_path!r}")
        return
    if raw_path != expected_suffix:
        fail(f"guest source hashes has an unexpected {role} path: {raw_path!r}")


def parse_guest_source_inventory(path: Path) -> dict[str, str]:
    """Parse the typed records emitted by ``build-android-guest.sh``.

    Tree hashes identify the product, apps and SystemUI source roots. The Safety Center
    records identify the exact patch helper, its raw and exported receipts,
    and the two patched AOSP resources.  The goldfish records identify the
    pinned upstream file at ``HEAD``, the patched file, and the exact patch
    payload.  Paths are checked for their role-specific spelling but are
    never replaced with a local or synthetic path.
    """
    regular_file(path, "guest source hashes")
    result: dict[str, str] = {}
    required_paths = {**GUEST_SOURCE_TREE_PATHS, **GUEST_SOURCE_FILE_PATHS}
    expected_paths = {
        **required_paths,
        **GUEST_OPTIONAL_SOURCE_TREE_PATHS,
        **GUEST_OPTIONAL_SOURCE_FILE_PATHS,
    }
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        fail(f"could not read guest source hashes {path}: {exc}")
    for raw_line in lines:
        if not raw_line:
            continue
        if raw_line != raw_line.strip():
            fail(f"guest source hashes has an invalid line: {raw_line!r}")
        parts = raw_line.split(maxsplit=2)
        if len(parts) != 3:
            fail(f"guest source hashes has an invalid line: {raw_line!r}")
        role, digest, recorded_path = parts
        expected_suffix = expected_paths.get(role)
        if expected_suffix is None or not HASH_RE.fullmatch(digest):
            fail(f"guest source hashes has an invalid line: {raw_line!r}")
        if role in result:
            fail(f"guest source hashes contains a duplicate record: {role}")
        _validate_guest_source_path(role, recorded_path, expected_suffix)
        result[role] = digest.lower()
    missing = sorted(set(required_paths) - set(result))
    if missing:
        fail(f"guest source hashes is missing record: {missing[0]}")
    system_apps_present = SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES & set(result)
    if (
        system_apps_present
        and system_apps_present != SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES
    ):
        missing_system_apps = sorted(
            SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES - system_apps_present
        )
        fail(
            "guest source hashes stock app modernization records must be complete; "
            f"missing {missing_system_apps[0]}"
        )
    system_apps_ui_present = SYSTEM_APPS_UI_PATCH_SOURCE_ROLES & set(result)
    if (
        system_apps_ui_present
        and system_apps_ui_present != SYSTEM_APPS_UI_PATCH_SOURCE_ROLES
    ):
        missing_system_apps_ui = sorted(
            SYSTEM_APPS_UI_PATCH_SOURCE_ROLES - system_apps_ui_present
        )
        fail(
            "guest source hashes stock app UI patch records must be complete; "
            f"missing {missing_system_apps_ui[0]}"
        )
    quickstep_present = QUICKSTEP_SOURCE_ROLES & set(result)
    if quickstep_present and quickstep_present != QUICKSTEP_SOURCE_ROLES:
        missing_quickstep = sorted(QUICKSTEP_SOURCE_ROLES - quickstep_present)
        fail(
            "guest source hashes Quickstep navigation records must be complete; "
            f"missing {missing_quickstep[0]}"
        )
    modern_recents_present = QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES & set(result)
    if (
        modern_recents_present
        and modern_recents_present != QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES
    ):
        missing_modern_recents = sorted(
            QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES - modern_recents_present
        )
        fail(
            "guest source hashes Quickstep modern Recents records must be complete; "
            f"missing {missing_modern_recents[0]}"
        )
    landscape_recents_balance_present = (
        QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES & set(result)
    )
    if (
        landscape_recents_balance_present
        and landscape_recents_balance_present
        != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES
    ):
        missing_landscape_recents_balance = sorted(
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES
            - landscape_recents_balance_present
        )
        fail(
            "guest source hashes Quickstep landscape Recents balance records must be "
            f"complete; missing {missing_landscape_recents_balance[0]}"
        )
    landscape_recents_diagnostics_present = (
        QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES & set(result)
    )
    if (
        landscape_recents_diagnostics_present
        and landscape_recents_diagnostics_present
        != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES
    ):
        missing_landscape_recents_diagnostics = sorted(
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES
            - landscape_recents_diagnostics_present
        )
        fail(
            "guest source hashes Quickstep landscape Recents diagnostics records "
            "must be complete; missing "
            f"{missing_landscape_recents_diagnostics[0]}"
        )
    config_preload_readiness_present = (
        QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES & set(result)
    )
    if (
        config_preload_readiness_present
        and config_preload_readiness_present
        != QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES
    ):
        missing_config_preload_readiness = sorted(
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES
            - config_preload_readiness_present
        )
        fail(
            "guest source hashes Quickstep config preload readiness records must be "
            f"complete; missing {missing_config_preload_readiness[0]}"
        )
    systemui_present = SYSTEMUI_COMPACT_QS_SOURCE_ROLES & set(result)
    if systemui_present and systemui_present != SYSTEMUI_COMPACT_QS_SOURCE_ROLES:
        missing_systemui = sorted(SYSTEMUI_COMPACT_QS_SOURCE_ROLES - systemui_present)
        fail(
            "guest source hashes SystemUI compact QS records must be complete; "
            f"missing {missing_systemui[0]}"
        )
    compact_predecessor_present = (
        SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES & set(result)
    )
    if (
        compact_predecessor_present
        and compact_predecessor_present != SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES
    ):
        missing_compact_predecessor = sorted(
            SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES - compact_predecessor_present
        )
        fail(
            "guest source hashes SystemUI compact QS predecessor records must be "
            f"complete; missing {missing_compact_predecessor[0]}"
        )
    battery_present = SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES & set(result)
    if battery_present and battery_present != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES:
        missing_battery = sorted(SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES - battery_present)
        fail(
            "guest source hashes SystemUI status-bar battery records must be complete; "
            f"missing {missing_battery[0]}"
        )
    width_present = SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES & set(result)
    if width_present and width_present != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES:
        missing_width = sorted(SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES - width_present)
        fail(
            "guest source hashes SystemUI compact notification-width records must be complete; "
            f"missing {missing_width[0]}"
        )
    finite_qs_present = SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES & set(result)
    if finite_qs_present and finite_qs_present != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES:
        missing_finite_qs = sorted(
            SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES - finite_qs_present
        )
        fail(
            "guest source hashes SystemUI finite QS expansion records must be complete; "
            f"missing {missing_finite_qs[0]}"
        )
    wms_boot_lock_present = WMS_BOOT_LOCK_SOURCE_ROLES & set(result)
    if wms_boot_lock_present and wms_boot_lock_present != WMS_BOOT_LOCK_SOURCE_ROLES:
        missing_wms_boot_lock = sorted(WMS_BOOT_LOCK_SOURCE_ROLES - wms_boot_lock_present)
        fail(
            "guest source hashes WMS boot-lock records must be complete; "
            f"missing {missing_wms_boot_lock[0]}"
        )
    scroll_present = SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES & set(result)
    if scroll_present and scroll_present != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES:
        missing_scroll = sorted(SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES - scroll_present)
        fail(
            "guest source hashes SystemUI compact notification-scroll records must be complete; "
            f"missing {missing_scroll[0]}"
        )
    continuous_corners_present = SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES & set(result)
    if (
        continuous_corners_present
        and continuous_corners_present != SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES
    ):
        missing_continuous_corners = sorted(
            SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES - continuous_corners_present
        )
        fail(
            "guest source hashes SystemUI continuous-corners records must be complete; "
            f"missing {missing_continuous_corners[0]}"
        )
    compact_qs_footer_present = SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES & set(result)
    if (
        compact_qs_footer_present
        and compact_qs_footer_present != SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES
    ):
        missing_compact_qs_footer = sorted(
            SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES - compact_qs_footer_present
        )
        fail(
            "guest source hashes SystemUI compact QS footer records must be complete; "
            f"missing {missing_compact_qs_footer[0]}"
        )
    volume_present = SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES & set(result)
    if volume_present and volume_present != SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES:
        missing_volume = sorted(SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES - volume_present)
        fail(
            "guest source hashes SystemUI Volume Panel records must be complete; "
            f"missing {missing_volume[0]}"
        )
    permission_present = PERMISSION_DIALOG_SOURCE_ROLES & set(result)
    if permission_present and permission_present != PERMISSION_DIALOG_SOURCE_ROLES:
        missing_permission = sorted(PERMISSION_DIALOG_SOURCE_ROLES - permission_present)
        fail(
            "guest source hashes Permission dialog records must be complete; "
            f"missing {missing_permission[0]}"
        )
    gfxstream_process_present = GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES & set(result)
    if (
        gfxstream_process_present
        and gfxstream_process_present != GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES
    ):
        missing_gfxstream_process = sorted(
            GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES - gfxstream_process_present
        )
        fail(
            "guest source hashes gfxstream process-metadata records must be complete; "
            f"missing {missing_gfxstream_process[0]}"
        )
    renderengine_context_priority_present = RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES & set(result)
    if (
        renderengine_context_priority_present
        and renderengine_context_priority_present != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES
    ):
        missing_renderengine_context_priority = sorted(
            RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES - renderengine_context_priority_present
        )
        fail(
            "guest source hashes RenderEngine context-priority records must be complete; "
            f"missing {missing_renderengine_context_priority[0]}"
        )
    return result


def validate_system_apps_modernization_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Bind the native DeskClock/DocumentsUI overlay receipt to the guest.

    The receipt is intentionally small and resource-only.  Its source/helper
    hashes are checked against the reviewed files, while the exported JSON is
    checked against both source inventory copies and the product artifact
    inventory.  This keeps a self-consistent but unreviewed overlay from
    crossing the managed-package boundary.
    """
    receipt = named_guest_input(
        path,
        SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
        "stock app modernization receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    for role, field, expected in (
        (
            "system-apps-modernization-script",
            "system_apps_modernization_script_sha256",
            SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256,
        ),
        (
            "system-apps-modernization-provenance",
            "system_apps_modernization_provenance_sha256",
            SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256,
        ),
    ):
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        if source_hash != expected:
            fail(f"guest source hashes {role} does not match the reviewed stock app modernization file")
        if required_hash(guest_fields.get(field), f"guest provenance {field}") != source_hash:
            fail(f"guest provenance {field} does not match source role {role}")
    for role, field in (
        (
            "system-apps-modernization-report",
            "system_apps_modernization_report_sha256",
        ),
        (
            "system-apps-modernization-report-export",
            "system_apps_modernization_report_export_sha256",
        ),
    ):
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        if source_hash != actual_receipt_sha or provenance_hash != actual_receipt_sha:
            fail("stock app modernization receipt does not match source/provenance hashes")
    artifact_sha = artifact_hashes.get(SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME)
    if artifact_sha != actual_receipt_sha:
        fail("stock app modernization receipt does not match the artifact inventory")

    value = load_json(receipt, "stock app modernization receipt")
    expected_keys = {
        "schema",
        "mode",
        "aosp_root",
        "overlay_root",
        "overlay_files",
        "failures",
        "staged_destination",
    }
    if set(value) != expected_keys:
        fail("stock app modernization receipt has unexpected fields")
    if value.get("schema") != SYSTEM_APPS_MODERNIZATION_RECEIPT_SCHEMA:
        fail("stock app modernization receipt has an unsupported schema")
    if value.get("mode") != "apply" or value.get("failures") != []:
        fail("stock app modernization receipt does not report a passing apply")
    for field in ("aosp_root", "overlay_root", "staged_destination"):
        raw = value.get(field)
        candidate = PurePosixPath(raw) if isinstance(raw, str) else None
        if (
            candidate is None
            or not candidate.is_absolute()
            or ".." in candidate.parts
            or "\\" in raw
            or any(character.isspace() for character in raw)
        ):
            fail(f"stock app modernization receipt {field} path is invalid")
    overlay_files = value.get("overlay_files")
    if not isinstance(overlay_files, list) or not overlay_files:
        fail("stock app modernization receipt has no overlay files")
    for item in overlay_files:
        if not isinstance(item, dict) or set(item) != {"path", "sha256"}:
            fail("stock app modernization receipt overlay file record is malformed")
        relative = item.get("path")
        relative_path = PurePosixPath(relative) if isinstance(relative, str) else None
        if (
            relative_path is None
            or relative_path.is_absolute()
            or ".." in relative_path.parts
            or "\\" in relative
            or any(character.isspace() for character in relative)
            or relative_path.parts[0:1] not in (("DeskClock",), ("DocumentsUI",))
        ):
            fail("stock app modernization receipt contains an invalid overlay file path")
        required_hash(item.get("sha256"), "stock app modernization overlay file SHA-256")
    return value


def validate_system_apps_ui_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Bind the native DeskClock/DocumentsUI source-patch receipt.

    The source helper is intentionally separate from the resource overlay
    helper.  Keep both receipts independently typed and require the exact
    pinned helper, patch payloads, app revisions, shared Java bytes, and
    Phosphor asset hashes before a product can cross the package boundary.
    """
    receipt = named_guest_input(
        path,
        SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
        "stock app UI patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    source_expectations = (
        (
            "system-apps-ui-patches-script",
            "system_apps_ui_patches_script_sha256",
            SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256,
        ),
        (
            "system-apps-ui-patches-provenance",
            "system_apps_ui_patches_provenance_sha256",
            SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256,
        ),
        (
            "system-apps-ui-patches-deskclock",
            "system_apps_ui_patches_deskclock_sha256",
            SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256,
        ),
        (
            "system-apps-ui-patches-documentsui",
            "system_apps_ui_patches_documentsui_sha256",
            SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256,
        ),
    )
    for role, field, expected in source_expectations:
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        if source_hash != expected:
            fail(f"guest source hashes {role} does not match the reviewed source")
        if required_hash(guest_fields.get(field), f"guest provenance {field}") != source_hash:
            fail(f"guest provenance {field} does not match source role {role}")
    for role, field in (
        (
            "system-apps-ui-patches-report",
            "system_apps_ui_patches_report_sha256",
        ),
        (
            "system-apps-ui-patches-report-export",
            "system_apps_ui_patches_report_export_sha256",
        ),
    ):
        if required_hash(source_records.get(role), f"guest source hashes {role}") != actual_receipt_sha:
            fail("stock app UI patch receipt does not match source inventory")
        if required_hash(guest_fields.get(field), f"guest provenance {field}") != actual_receipt_sha:
            fail("stock app UI patch receipt does not match guest provenance")
    if artifact_hashes.get(SYSTEM_APPS_UI_PATCH_REPORT_FILENAME) != actual_receipt_sha:
        fail("stock app UI patch receipt does not match the artifact inventory")

    value = load_json(receipt, "stock app UI patch receipt")
    expected_keys = {
        "schema",
        "mode",
        "aosp_root",
        "shared_ui_root",
        "shared_ui_sha256",
        "app_wrapper_sha256",
        "phosphor_assets",
        "projects",
        "source_only",
        "runtime_verified",
    }
    if set(value) != expected_keys:
        fail("stock app UI patch receipt has unexpected fields")
    if value.get("schema") != SYSTEM_APPS_UI_PATCH_RECEIPT_SCHEMA:
        fail("stock app UI patch receipt has an unsupported schema")
    if value.get("mode") != "apply" or value.get("source_only") is not True:
        fail("stock app UI patch receipt does not report a source-only apply")
    if value.get("runtime_verified") is not False:
        fail("stock app UI patch receipt cannot claim runtime verification")
    for field in ("aosp_root", "shared_ui_root"):
        raw = value.get(field)
        candidate = PurePosixPath(raw) if isinstance(raw, str) else None
        if (
            candidate is None
            or not candidate.is_absolute()
            or ".." in candidate.parts
            or "\\" in raw
            or any(character.isspace() for character in raw)
        ):
            fail(f"stock app UI patch receipt {field} path is invalid")
    if value.get("shared_ui_sha256") != SYSTEM_APPS_UI_PATCH_SHARED_UI_SHA256:
        fail("stock app UI patch receipt shared MeoMeoUI hashes are not pinned")
    if value.get("app_wrapper_sha256") != SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256:
        fail("stock app UI patch receipt app-wrapper hashes are not pinned")
    if value.get("phosphor_assets") != SYSTEM_APPS_UI_PATCH_ASSET_SHA256:
        fail("stock app UI patch receipt Phosphor asset hashes are not pinned")
    projects = value.get("projects")
    if not isinstance(projects, dict) or set(projects) != set(SYSTEM_APPS_UI_PATCH_PROJECT_REVISIONS):
        fail("stock app UI patch receipt does not cover exactly DeskClock and DocumentsUI")
    expected_source_hashes = {
        f"src/dev/meomeoplayer/ui/{name}": digest
        for name, digest in SYSTEM_APPS_UI_PATCH_SHARED_UI_SHA256.items()
    }
    expected_wrapper_paths = {
        "DeskClock": "src/com/android/deskclock/MeoMeoAlarmActionDrawable.java",
        "DocumentsUI": "src/com/android/documentsui/MeoMeoBottomSheetDrawable.java",
    }
    expected_patch_hashes = {
        "DeskClock": SYSTEM_APPS_UI_PATCH_DESKCLOCK_SHA256,
        "DocumentsUI": SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_SHA256,
    }
    for app, expected_revision in SYSTEM_APPS_UI_PATCH_PROJECT_REVISIONS.items():
        record = projects.get(app)
        if not isinstance(record, dict):
            fail(f"stock app UI patch receipt {app} record is malformed")
        for field in ("project", "patch"):
            raw = record.get(field)
            candidate = PurePosixPath(raw) if isinstance(raw, str) else None
            if (
                candidate is None
                or not candidate.is_absolute()
                or ".." in candidate.parts
                or "\\" in raw
                or any(character.isspace() for character in raw)
            ):
                fail(f"stock app UI patch receipt {app} {field} path is invalid")
        if record.get("revision") != expected_revision:
            fail(f"stock app UI patch receipt {app} revision is not pinned")
        if record.get("patch_sha256") != expected_patch_hashes[app]:
            fail(f"stock app UI patch receipt {app} patch hash is not pinned")
        if record.get("source_state") != "applied":
            fail(f"stock app UI patch receipt {app} source state is not applied")
        expected_bp_state = "patched" if app == "DeskClock" else "base"
        if record.get("android_bp_state") != expected_bp_state:
            fail(f"stock app UI patch receipt {app} Android.bp state is unexpected")
        expected_app_source_hashes = {
            **expected_source_hashes,
            expected_wrapper_paths[app]: SYSTEM_APPS_UI_PATCH_APP_WRAPPER_SHA256[app],
        }
        if record.get("source_hashes") != expected_app_source_hashes:
            fail(f"stock app UI patch receipt {app} shared source hashes are not pinned")
    return value


def validate_safety_center_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the exported Safety Center receipt against build inventories.

    The builder keeps the raw receipt in the AOSP checkout and copies the same
    bytes into PRODUCT_OUT.  The package carries only that exported receipt,
    while this gate binds its digest to the source inventory, artifact
    inventory, and raw provenance.  The two patched resource hashes are then
    checked against the receipt's own source records.  The patch helper hash is
    retained in the source inventory and wrapper input bindings; newer receipts
    may additionally expose ``patch_script_sha256`` and are checked when
    present, without changing the existing v1 receipt shape.
    """
    receipt = named_guest_input(path, SAFETY_CENTER_PATCH_RECEIPT_FILENAME, "Safety Center patch receipt")
    actual_receipt_sha = sha256_file(receipt)
    recorded_export_sha = required_hash(
        guest_fields.get("safety_center_patch_report_export_sha256"),
        "guest provenance safety_center_patch_report_export_sha256",
    )
    if actual_receipt_sha != recorded_export_sha:
        fail(
            "Safety Center patch receipt export SHA-256 mismatch: "
            f"expected {recorded_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("safety-center-patch-report-export"),
        "guest source hashes safety-center-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "Safety Center patch receipt does not match the source inventory: "
            f"expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(SAFETY_CENTER_PATCH_RECEIPT_FILENAME)
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{SAFETY_CENTER_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "Safety Center patch receipt does not match the artifact inventory: "
            f"expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    for role, field in (
        ("safety-center-patch-script", "safety_center_patch_script_sha256"),
        ("safety-center-patch-report", "safety_center_patch_report_sha256"),
        ("safety-center-config", "safety_center_config_sha256"),
        ("safety-center-strings", "safety_center_strings_sha256"),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field),
            f"guest provenance {field}",
        )
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    value = load_json(receipt, "Safety Center patch receipt")
    if value.get("schema") != SAFETY_CENTER_PATCH_RECEIPT_SCHEMA:
        fail(
            "Safety Center patch receipt has an unsupported schema: "
            f"{value.get('schema')!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        fail("Safety Center patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Safety Center patch receipt has an unexpected AOSP tag")

    source = value.get("source")
    if not isinstance(source, list) or len(source) != 2:
        fail("Safety Center patch receipt must contain exactly two source records")
    expected_sources = {
        SAFETY_CENTER_CONFIG_RELATIVE: "safety-center-config",
        SAFETY_CENTER_STRINGS_RELATIVE: "safety-center-strings",
    }
    seen_paths: set[str] = set()
    for item in source:
        if not isinstance(item, dict):
            fail("Safety Center patch receipt has a malformed source record")
        raw_path = item.get("path")
        if not isinstance(raw_path, str) or raw_path not in expected_sources:
            fail(f"Safety Center patch receipt has an unexpected source path: {raw_path!r}")
        if raw_path in seen_paths:
            fail(f"Safety Center patch receipt contains a duplicate source: {raw_path}")
        seen_paths.add(raw_path)
        role = expected_sources[raw_path]
        patched_hash = required_hash(
            item.get("patched_sha256"),
            f"Safety Center patch receipt {raw_path}.patched_sha256",
        )
        expected_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        if patched_hash != expected_hash:
            fail(
                f"Safety Center patch receipt {raw_path} hash does not match "
                f"source role {role}: expected {expected_hash}, got {patched_hash}"
            )
        required_hash(
            item.get("original_sha256"),
            f"Safety Center patch receipt {raw_path}.original_sha256",
        )
        required_hash(
            item.get("observed_before_sha256"),
            f"Safety Center patch receipt {raw_path}.observed_before_sha256",
        )
        if item.get("state") not in {"applied", "already_applied"}:
            fail(f"Safety Center patch receipt {raw_path} has an invalid state")
    if seen_paths != set(expected_sources):
        fail("Safety Center patch receipt does not cover both patched resources")

    optional_script_hash = value.get("patch_script_sha256")
    if optional_script_hash is not None:
        if required_hash(optional_script_hash, "Safety Center patch receipt patch_script_sha256") != source_records["safety-center-patch-script"]:
            fail("Safety Center patch receipt patch_script_sha256 does not match the source helper")
    return value


def validate_permission_dialog_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional PermissionController expressive resource receipt."""
    receipt = named_guest_input(
        path,
        PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
        "Permission dialog patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    recorded_export_sha = required_hash(
        guest_fields.get("permission_dialog_patch_report_export_sha256"),
        "guest provenance permission_dialog_patch_report_export_sha256",
    )
    inventory_export_sha = required_hash(
        source_records.get("permission-dialog-patch-report-export"),
        "guest source hashes permission-dialog-patch-report-export",
    )
    artifact_export_sha = required_hash(
        artifact_hashes.get(PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME),
        f"guest artifact hashes {PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME}",
    )
    if actual_receipt_sha not in {recorded_export_sha, inventory_export_sha, artifact_export_sha}:
        fail("Permission dialog patch receipt is not bound to guest provenance inventories")
    if len({recorded_export_sha, inventory_export_sha, artifact_export_sha}) != 1:
        fail("Permission dialog patch receipt inventory digests disagree")
    report_source_sha = required_hash(
        source_records.get("permission-dialog-patch-report"),
        "guest source hashes permission-dialog-patch-report",
    )
    if report_source_sha != actual_receipt_sha:
        fail(
            "Permission dialog checkout report does not match the exported receipt: "
            f"{report_source_sha} != {actual_receipt_sha}"
        )

    for role, field in (
        ("permission-dialog-patch-script", "permission_dialog_patch_script_sha256"),
        ("permission-dialog-patch-report", "permission_dialog_patch_report_sha256"),
        ("permission-dialog-styles", "permission_dialog_styles_sha256"),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        if provenance_hash != source_hash:
            fail(f"guest provenance {field} does not match source role {role}")

    value = load_json(receipt, "Permission dialog patch receipt")
    if value.get("schema") != PERMISSION_DIALOG_PATCH_RECEIPT_SCHEMA:
        fail(f"Permission dialog patch receipt has an unsupported schema: {value.get('schema')!r}")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("Permission dialog patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Permission dialog patch receipt has an unexpected AOSP tag")
    if value.get("module_revision") != "e86c3ce11c473fe33c644296363a9d72069f40a3":
        fail("Permission dialog patch receipt has an unexpected Permission module revision")
    source = value.get("source")
    if not isinstance(source, dict) or source.get("path") != PERMISSION_DIALOG_STYLES_RELATIVE:
        fail("Permission dialog patch receipt has an unexpected source path")
    if source.get("original_sha256") != "67017998a6f87b2053998b445c04302d2d8b3b667bfdcbdc14c6282a5f67b84a":
        fail("Permission dialog patch receipt has an unexpected original resource hash")
    if source.get("patched_sha256") != source_records.get("permission-dialog-styles"):
        fail("Permission dialog patch receipt resource hash does not match source inventory")
    if source.get("patched_sha256") != "89ca0d8a7d20d795a8b7cab515f46542a89e87f6c2c8b409aa0b0eb05a01050c":
        fail("Permission dialog patch receipt has an unexpected patched resource hash")
    change = value.get("change")
    if not isinstance(change, dict) or change.get("style") != "PermissionGrantButtonExpressive":
        fail("Permission dialog patch receipt has an unexpected style contract")
    if change.get("layout_height") != "wrap_content" or change.get("min_height") != "@dimen/settingslib_expressive_space_medium4":
        fail("Permission dialog patch receipt does not carry the reachable button height contract")
    return value


def validate_quickstep_navigation_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional Android 16 Quickstep navigation receipt.

    The 6e guest export records the navigation source tree and the four
    producer-side Quickstep rows in ``aosp-source.sha256``.  The exported
    receipt is the same JSON object as the builder-side report, so its bytes
    are bound to the guest provenance, source inventory, and artifact
    inventory before it is relocated into a managed package.  This keeps
    older exports valid while preventing a new export from dropping or
    fabricating the Quickstep evidence.
    """
    receipt = named_guest_input(
        path,
        QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
        "Quickstep navigation patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    recorded_export_sha = required_hash(
        guest_fields.get("quickstep_navigation_patch_report_export_sha256"),
        "guest provenance quickstep_navigation_patch_report_export_sha256",
    )
    if actual_receipt_sha != recorded_export_sha:
        fail(
            "Quickstep navigation patch receipt export SHA-256 mismatch: "
            f"expected {recorded_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("quickstep-navigation-patch-report-export"),
        "guest source hashes quickstep-navigation-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "Quickstep navigation patch receipt does not match the source inventory: "
            f"expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME)
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "Quickstep navigation patch receipt does not match the artifact inventory: "
            f"expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    expected_source_hashes = {
        "quickstep-navigation-patch-script": QUICKSTEP_NAVIGATION_PATCH_SCRIPT_SHA256,
        "quickstep-navigation-patch": QUICKSTEP_NAVIGATION_PATCH_SHA256,
    }
    for role, field in (
        (
            "quickstep-navigation-patch-script",
            "quickstep_navigation_patch_script_sha256",
        ),
        ("quickstep-navigation-patch", "quickstep_navigation_patch_sha256"),
        (
            "quickstep-navigation-patch-report",
            "quickstep_navigation_patch_report_sha256",
        ),
        (
            "quickstep-navigation-patch-report-export",
            "quickstep_navigation_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field),
            f"guest provenance {field}",
        )
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed Quickstep source: "
                f"expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    value = load_json(receipt, "Quickstep navigation patch receipt")
    if set(value) != QUICKSTEP_NAVIGATION_RECEIPT_KEYS:
        fail("Quickstep navigation patch receipt has unexpected fields")
    if value.get("schema") != QUICKSTEP_NAVIGATION_PATCH_RECEIPT_SCHEMA:
        fail(
            "Quickstep navigation patch receipt has an unsupported schema: "
            f"{value.get('schema')!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        fail("Quickstep navigation patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Quickstep navigation patch receipt has an unexpected AOSP tag")

    patch = value.get("patch")
    if not isinstance(patch, dict):
        fail("Quickstep navigation patch receipt is missing its patch record")
    if patch.get("path") != QUICKSTEP_NAVIGATION_PATCH_RELATIVE:
        fail(
            "Quickstep navigation patch receipt has an unexpected patch path: "
            f"{patch.get('path')!r}"
        )
    patch_sha = required_hash(
        patch.get("sha256"),
        "Quickstep navigation patch receipt patch.sha256",
    )
    if patch_sha != QUICKSTEP_NAVIGATION_PATCH_SHA256:
        fail(
            "Quickstep navigation patch receipt patch.sha256 does not match the "
            f"reviewed patch: expected {QUICKSTEP_NAVIGATION_PATCH_SHA256}, got {patch_sha}"
        )
    source_patch_sha = required_hash(
        source_records.get("quickstep-navigation-patch"),
        "guest source hashes quickstep-navigation-patch",
    )
    if patch_sha != source_patch_sha:
        fail(
            "Quickstep navigation patch receipt patch hash does not match "
            f"the source inventory: expected {source_patch_sha}, got {patch_sha}"
        )

    # These identify the actual AOSP component that was patched.  They are
    # stable across the reviewed Android 16 r4 export and avoid treating a
    # receipt for an unrelated navigation implementation as equivalent.
    if value.get("source_project") != QUICKSTEP_NAVIGATION_SOURCE_PROJECT:
        fail("Quickstep navigation patch receipt has an unexpected source project")
    if value.get("source_file") != QUICKSTEP_NAVIGATION_SOURCE_FILE:
        fail("Quickstep navigation patch receipt has an unexpected source file")
    if required_string(
        value.get("source_project_revision"),
        "Quickstep navigation patch receipt source_project_revision",
    ) != QUICKSTEP_NAVIGATION_SOURCE_PROJECT_REVISION:
        fail(
            "Quickstep navigation patch receipt has an unexpected source project revision"
        )
    if required_string(
        value.get("source_project_tag_object"),
        "Quickstep navigation patch receipt source_project_tag_object",
    ) != QUICKSTEP_NAVIGATION_SOURCE_PROJECT_TAG_OBJECT:
        fail(
            "Quickstep navigation patch receipt has an unexpected source project tag object"
        )
    source_blob_sha1 = required_string(
        value.get("source_blob_sha1"),
        "Quickstep navigation patch receipt source_blob_sha1",
    ).lower()
    if re.fullmatch(r"[0-9a-f]{40}", source_blob_sha1) is None:
        fail("Quickstep navigation patch receipt source_blob_sha1 must be a SHA-1 digest")
    if source_blob_sha1 != QUICKSTEP_NAVIGATION_SOURCE_BLOB_SHA1:
        fail(
            "Quickstep navigation patch receipt has an unexpected source blob: "
            f"expected {QUICKSTEP_NAVIGATION_SOURCE_BLOB_SHA1}, got {source_blob_sha1}"
        )
    for field, expected in (
        ("source_before_sha256", QUICKSTEP_NAVIGATION_SOURCE_BEFORE_SHA256),
        ("source_after_sha256", QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256),
    ):
        observed = required_hash(
            value.get(field),
            f"Quickstep navigation patch receipt {field}",
        )
        if observed != expected:
            fail(
                f"Quickstep navigation patch receipt {field} does not match the reviewed "
                f"source: expected {expected}, got {observed}"
            )
    if value.get("runtime_verified") is not False:
        fail(
            "Quickstep navigation patch receipt runtime_verified must be false for "
            "the not-boot-verified guest export"
        )
    # The exported receipt is also the v4 composition input.  Bind its bytes
    # to the checkout report role so a package cannot carry a valid-looking
    # export alongside a different hidden-navigation checkout decision.
    checkout_report_sha = required_hash(
        source_records.get("quickstep-navigation-patch-report"),
        "guest source hashes quickstep-navigation-patch-report",
    )
    if actual_receipt_sha != checkout_report_sha:
        fail(
            "Quickstep navigation patch receipt does not match the checkout report: "
            f"expected {checkout_report_sha}, got {actual_receipt_sha}"
        )
    return value


def validate_quickstep_modern_recents_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional pinned Quickstep modern Recents receipt.

    This is a source-only contract.  It binds the helper, current and V12
    legacy patches, checkout receipt, exported receipt, shared MeoMeoUI source,
    and the complete ten-file Launcher3
    post-image files.  It does not turn a successful source apply into a
    booted or visual/runtime acceptance claim.
    """
    receipt = named_guest_input(
        path,
        QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME,
        "Quickstep modern Recents patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("quickstep_modern_recents_patch_report_export_sha256"),
        "guest provenance quickstep_modern_recents_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "Quickstep modern Recents patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("quickstep-modern-recents-patch-report-export"),
        "guest source hashes quickstep-modern-recents-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "Quickstep modern Recents patch receipt does not match the source "
            f"inventory: expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(
        QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME
    )
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "Quickstep modern Recents patch receipt does not match the artifact "
            f"inventory: expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    expected_source_hashes = {
        "quickstep-modern-recents-patch-script": QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256,
        "quickstep-modern-recents-patch": QUICKSTEP_MODERN_RECENTS_PATCH_SHA256,
        "quickstep-modern-recents-v12-legacy-patch": QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
    }
    for role, field in (
        (
            "quickstep-modern-recents-patch-script",
            "quickstep_modern_recents_patch_script_sha256",
        ),
        ("quickstep-modern-recents-patch", "quickstep_modern_recents_patch_sha256"),
        (
            "quickstep-modern-recents-v12-legacy-patch",
            "quickstep_modern_recents_v12_legacy_patch_sha256",
        ),
        (
            "quickstep-modern-recents-patch-report",
            "quickstep_modern_recents_patch_report_sha256",
        ),
        (
            "quickstep-modern-recents-patch-report-export",
            "quickstep_modern_recents_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed Quickstep "
                f"modern Recents source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    value = load_json(receipt, "Quickstep modern Recents patch receipt")
    if value.get("schema") != QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_SCHEMA:
        fail(
            "Quickstep modern Recents patch receipt has an unsupported schema: "
            f"{value.get('schema')!r}"
        )
    status = value.get("status")
    if status not in {"applied", "already_applied", "migrated_from_v12"}:
        fail(
            "Quickstep modern Recents patch receipt does not report an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Quickstep modern Recents patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT:
        fail(
            "Quickstep modern Recents patch receipt has an unexpected source project"
        )
    if (
        value.get("source_project_revision")
        != QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION
    ):
        fail(
            "Quickstep modern Recents patch receipt has an unexpected source "
            "project revision"
        )
    if (
        value.get("source_project_tag_object")
        != QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_TAG_OBJECT
    ):
        fail(
            "Quickstep modern Recents patch receipt has an unexpected source "
            "project tag object"
        )
    if value.get("patch") != {
        "path": QUICKSTEP_MODERN_RECENTS_PATCH_RELATIVE,
        "sha256": QUICKSTEP_MODERN_RECENTS_PATCH_SHA256,
    }:
        fail("Quickstep modern Recents patch receipt patch record changed")
    if value.get("shared_ui_sources") != list(QUICKSTEP_MODERN_RECENTS_SHARED_UI_SOURCES):
        fail(
            "Quickstep modern Recents patch receipt shared_ui_sources do not "
            "match the reviewed contract"
        )
    if value.get("scope") != QUICKSTEP_MODERN_RECENTS_SCOPE:
        fail(
            "Quickstep modern Recents patch receipt scope does not match the "
            "reviewed contract"
        )
    # The top-level status describes the operation performed by the helper:
    # repeat runs report ``already_applied``.  Each source row describes the
    # resulting file state, which remains ``patched`` after either an initial
    # apply or a repeat.  Do not copy the operation status into these rows;
    # doing so rejects a truthful repeat receipt and obscures mixed/unknown
    # row states behind a misleading top-level value.
    expected_source_files = [
        {
            "path": item["path"],
            "status": "patched",
            "blob_sha1": item["blob_sha1"],
            "before_sha256": item["before_sha256"],
            "after_sha256": item["after_sha256"],
            "v12_after_sha256": item["v12_after_sha256"],
        }
        for item in QUICKSTEP_MODERN_RECENTS_SOURCE_FILES
    ]
    if value.get("source_files") != expected_source_files:
        fail(
            "Quickstep modern Recents patch receipt source_files do not match "
            "the reviewed ten-file contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "Quickstep modern Recents patch receipt runtime_verified must be false"
        )
    if (
        guest_fields.get("quickstep_modern_recents_patch_status")
        not in {"applied", "already_applied", "migrated_from_v12"}
    ):
        fail(
            "guest provenance quickstep_modern_recents_patch_status is not an "
            "applied status"
        )
    if (
        guest_fields.get("quickstep_modern_recents_source_revision")
        != QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION
    ):
        fail(
            "guest provenance quickstep_modern_recents_source_revision does not "
            "match the reviewed revision"
        )
    if guest_fields.get("quickstep_modern_recents_runtime_verified") != "false":
        fail(
            "guest provenance quickstep_modern_recents_runtime_verified must be false"
        )
    return value


def validate_quickstep_landscape_recents_balance_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional bounded landscape tablet Recents source receipt.

    The balance helper changes the reviewed RecentsView.java, TaskView.kt, and
    ClearAllButton.kt source files. This gate binds the helper, patch,
    provenance, checkout receipt, exported receipt, and all three actual
    postimage source rows. It
    deliberately keeps the build/runtime claims false: a source receipt cannot
    stand in for guest boot or visual acceptance.
    """
    receipt = named_guest_input(
        path,
        QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME,
        "Quickstep landscape Recents balance patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get(
            "quickstep_landscape_recents_balance_patch_report_export_sha256"
        ),
        "guest provenance quickstep_landscape_recents_balance_patch_report_export_sha256",
    )
    inventory_export_sha = required_hash(
        source_records.get(
            "quickstep-landscape-recents-balance-patch-report-export"
        ),
        "guest source hashes quickstep-landscape-recents-balance-patch-report-export",
    )
    artifact_export_sha = required_hash(
        artifact_hashes.get(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME),
        f"guest artifact hashes {QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME}",
    )
    if len({actual_receipt_sha, expected_export_sha, inventory_export_sha, artifact_export_sha}) != 1:
        fail(
            "Quickstep landscape Recents balance patch receipt export digests disagree"
        )

    checkout_report_sha = required_hash(
        source_records.get("quickstep-landscape-recents-balance-patch-report"),
        "guest source hashes quickstep-landscape-recents-balance-patch-report",
    )
    recorded_report_sha = required_hash(
        guest_fields.get("quickstep_landscape_recents_balance_patch_report_sha256"),
        "guest provenance quickstep_landscape_recents_balance_patch_report_sha256",
    )
    if len({checkout_report_sha, recorded_report_sha, actual_receipt_sha}) != 1:
        fail(
            "Quickstep landscape Recents balance checkout receipt is not bound to "
            "the exported receipt"
        )

    value = load_json(receipt, "Quickstep landscape Recents balance patch receipt")
    legacy = value.get("schema") == "meomeoplayer.quickstep-landscape-recents-balance.v2"
    if value.get("schema") not in {
        QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_SCHEMA,
        "meomeoplayer.quickstep-landscape-recents-balance.v2",
    }:
        fail(
            "Quickstep landscape Recents balance patch receipt has an unsupported schema"
        )
    if legacy:
        expected_patch_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256
        expected_helper_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SCRIPT_SHA256
        expected_provenance_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PROVENANCE_SHA256
        expected_recents_preimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_PREIMAGE_SHA256
        expected_recents_postimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256
    else:
        expected_patch_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256
        expected_helper_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256
        expected_provenance_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256
        expected_recents_preimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256
        expected_recents_postimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256

    expected_source_hashes = {
        "quickstep-landscape-recents-balance-patch-script": expected_helper_sha256,
        "quickstep-landscape-recents-balance-patch": expected_patch_sha256,
        "quickstep-landscape-recents-balance-provenance": expected_provenance_sha256,
        "quickstep-landscape-recents-balance-source": expected_recents_postimage_sha256,
        "quickstep-landscape-recents-balance-task-view-source": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        "quickstep-landscape-recents-balance-clear-all-source": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
    }
    field_by_role = {
        "quickstep-landscape-recents-balance-patch-script": "quickstep_landscape_recents_balance_patch_script_sha256",
        "quickstep-landscape-recents-balance-patch": "quickstep_landscape_recents_balance_patch_sha256",
        "quickstep-landscape-recents-balance-provenance": "quickstep_landscape_recents_balance_provenance_sha256",
        "quickstep-landscape-recents-balance-source": "quickstep_landscape_recents_balance_source_sha256",
        "quickstep-landscape-recents-balance-task-view-source": "quickstep_landscape_recents_balance_task_view_source_sha256",
        "quickstep-landscape-recents-balance-clear-all-source": "quickstep_landscape_recents_balance_clear_all_source_sha256",
        "quickstep-landscape-recents-balance-patch-report": "quickstep_landscape_recents_balance_patch_report_sha256",
        "quickstep-landscape-recents-balance-patch-report-export": "quickstep_landscape_recents_balance_patch_report_export_sha256",
    }
    for role, field in field_by_role.items():
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed Quickstep "
                f"landscape Recents balance source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    expected_keys = {
        "aosp_tag",
        "build_claim",
        "patch_relative",
        "patch_sha256",
        "policy",
        "runtime_claim",
        "schema",
        "source_after_sha256",
        "source_before_sha256",
        "source_postimage_sha256",
        "source_preimage_sha256",
        "source_relative",
        "source_files",
        "status",
    }
    if not legacy:
        expected_keys.add("lineage")
    if set(value) != expected_keys:
        fail(
            "Quickstep landscape Recents balance patch receipt has unexpected fields"
        )
    status = value.get("status")
    if status not in {"applied", "already_applied"}:
        fail(
            "Quickstep landscape Recents balance patch receipt does not report an applied source patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Quickstep landscape Recents balance patch receipt has an unexpected AOSP tag")
    if value.get("source_relative") != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE:
        fail("Quickstep landscape Recents balance source path changed")
    if value.get("source_preimage_sha256") != expected_recents_preimage_sha256:
        fail("Quickstep landscape Recents balance source preimage changed")
    if value.get("source_postimage_sha256") != expected_recents_postimage_sha256:
        fail("Quickstep landscape Recents balance source postimage changed")
    if value.get("source_after_sha256") != expected_recents_postimage_sha256:
        fail("Quickstep landscape Recents balance receipt does not report the reviewed postimage")
    if value.get("source_before_sha256") not in {
        expected_recents_preimage_sha256,
        expected_recents_postimage_sha256,
    }:
        fail("Quickstep landscape Recents balance receipt has an unknown source preimage state")
    source_files = value.get("source_files")
    if not isinstance(source_files, dict) or set(source_files) != {
        "recents_view", "task_view", "clear_all_button"
    }:
        fail("Quickstep landscape Recents balance receipt source_files do not match the three-file contract")
    expected_source_files = {
        "recents_view": {
            "relative": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE,
            "preimage_sha256": expected_recents_preimage_sha256,
            "postimage_sha256": expected_recents_postimage_sha256,
            "before_sha256": value.get("source_before_sha256"),
            "after_sha256": value.get("source_after_sha256"),
        },
        "task_view": {
            "relative": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE,
            "preimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        },
        "clear_all_button": {
            "relative": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE,
            "preimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
        },
    }
    for name, expected in expected_source_files.items():
        row = source_files.get(name)
        if not isinstance(row, dict):
            fail(f"Quickstep landscape Recents balance receipt {name} source row is malformed")
        expected_keys = set(expected) | {"before_sha256", "after_sha256"}
        if set(row) != expected_keys:
            fail(f"Quickstep landscape Recents balance receipt {name} source row fields changed")
        for key, expected_value in expected.items():
            if row.get(key) != expected_value:
                fail(f"Quickstep landscape Recents balance receipt {name} source row changed: {key}")
        if row.get("after_sha256") != expected.get("postimage_sha256"):
            fail(f"Quickstep landscape Recents balance receipt {name} source row does not report the reviewed postimage")
        if row.get("before_sha256") not in {
            expected.get("preimage_sha256"),
            expected.get("postimage_sha256"),
        }:
            fail(f"Quickstep landscape Recents balance receipt {name} source row has an unknown preimage state")
    if value.get("patch_relative") != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE:
        fail("Quickstep landscape Recents balance patch path changed")
    if value.get("patch_sha256") != expected_patch_sha256:
        fail("Quickstep landscape Recents balance patch hash changed")
    if value.get("policy") != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_POLICY:
        fail("Quickstep landscape Recents balance policy changed")
    if value.get("runtime_claim") is not False or value.get("build_claim") is not False:
        fail(
            "Quickstep landscape Recents balance receipt cannot claim build or runtime verification"
        )
    if not legacy and value.get("lineage") != {
        "migration_required": True,
        "predecessor_patch_relative": "GuestOS/navigation/quickstep-landscape-recents-balance-v2.patch",
        "predecessor_patch_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_PATCH_SHA256,
        "predecessor_source_postimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256,
    }:
        fail("Quickstep landscape Recents balance receipt lineage changed")
    if guest_fields.get("quickstep_landscape_recents_balance_patch_status") != status:
        fail("guest provenance Quickstep landscape Recents balance status does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_source_before_sha256") != value.get(
        "source_before_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance source preimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_source_after_sha256") != value.get(
        "source_after_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance source postimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_task_view_source_before_sha256") != source_files["task_view"].get(
        "before_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance TaskView source preimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_task_view_source_after_sha256") != source_files["task_view"].get(
        "after_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance TaskView source postimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_clear_all_source_before_sha256") != source_files["clear_all_button"].get(
        "before_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance ClearAllButton source preimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_clear_all_source_after_sha256") != source_files["clear_all_button"].get(
        "after_sha256"
    ):
        fail("guest provenance Quickstep landscape Recents balance ClearAllButton source postimage does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_balance_runtime_verified") != "false":
        fail(
            "guest provenance quickstep_landscape_recents_balance_runtime_verified must be false"
        )
    return value


def validate_quickstep_landscape_recents_diagnostics_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional on-demand Recents diagnostics source receipt.

    This receipt only proves that the reviewed dump instrumentation was applied
    to the exact two Quickstep files. It intentionally requires the helper's
    diagnostic-only policy and rejects any build or runtime claim.
    """
    receipt = named_guest_input(
        path,
        QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME,
        "Quickstep landscape Recents diagnostics patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get(
            "quickstep_landscape_recents_diagnostics_patch_report_export_sha256"
        ),
        "guest provenance quickstep_landscape_recents_diagnostics_patch_report_export_sha256",
    )
    inventory_export_sha = required_hash(
        source_records.get(
            "quickstep-landscape-recents-diagnostics-patch-report-export"
        ),
        "guest source hashes quickstep-landscape-recents-diagnostics-patch-report-export",
    )
    artifact_export_sha = required_hash(
        artifact_hashes.get(
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME
        ),
        f"guest artifact hashes {QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME}",
    )
    if len({actual_receipt_sha, expected_export_sha, inventory_export_sha, artifact_export_sha}) != 1:
        fail("Quickstep landscape Recents diagnostics receipt export digests disagree")

    report_sha = required_hash(
        source_records.get("quickstep-landscape-recents-diagnostics-patch-report"),
        "guest source hashes quickstep-landscape-recents-diagnostics-patch-report",
    )
    recorded_report_sha = required_hash(
        guest_fields.get("quickstep_landscape_recents_diagnostics_patch_report_sha256"),
        "guest provenance quickstep_landscape_recents_diagnostics_patch_report_sha256",
    )
    if len({report_sha, recorded_report_sha, actual_receipt_sha}) != 1:
        fail("Quickstep landscape Recents diagnostics checkout receipt is not bound to the exported receipt")

    value = load_json(receipt, "Quickstep landscape Recents diagnostics patch receipt")
    legacy = value.get("patch_sha256") == QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256
    if value.get("patch_sha256") not in {
        QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256,
        QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256,
    }:
        fail("Quickstep landscape Recents diagnostics patch hash changed")
    if legacy:
        expected_patch_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256
        expected_helper_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SCRIPT_SHA256
        expected_provenance_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PROVENANCE_SHA256
        expected_recents_preimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256
        expected_recents_postimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_POSTIMAGE_SHA256
    else:
        expected_patch_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256
        expected_helper_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256
        expected_provenance_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256
        expected_recents_preimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256
        expected_recents_postimage_sha256 = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256

    expected_source_hashes = {
        "quickstep-landscape-recents-diagnostics-patch-script": expected_helper_sha256,
        "quickstep-landscape-recents-diagnostics-patch": expected_patch_sha256,
        "quickstep-landscape-recents-diagnostics-provenance": expected_provenance_sha256,
        "quickstep-landscape-recents-diagnostics-recents-source": expected_recents_postimage_sha256,
        "quickstep-landscape-recents-diagnostics-touch-service-source": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
    }
    field_by_role = {
        "quickstep-landscape-recents-diagnostics-patch-script": "quickstep_landscape_recents_diagnostics_patch_script_sha256",
        "quickstep-landscape-recents-diagnostics-patch": "quickstep_landscape_recents_diagnostics_patch_sha256",
        "quickstep-landscape-recents-diagnostics-provenance": "quickstep_landscape_recents_diagnostics_provenance_sha256",
        "quickstep-landscape-recents-diagnostics-recents-source": "quickstep_landscape_recents_diagnostics_recents_source_sha256",
        "quickstep-landscape-recents-diagnostics-touch-service-source": "quickstep_landscape_recents_diagnostics_touch_service_source_sha256",
        "quickstep-landscape-recents-diagnostics-patch-report": "quickstep_landscape_recents_diagnostics_patch_report_sha256",
        "quickstep-landscape-recents-diagnostics-patch-report-export": "quickstep_landscape_recents_diagnostics_patch_report_export_sha256",
    }
    for role, field in field_by_role.items():
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed Quickstep "
                f"landscape Recents diagnostics source: expected {expected_source_hash}, got {source_hash}"
            )
        if role.endswith("patch-report") or role.endswith("patch-report-export"):
            expected_provenance_hash = actual_receipt_sha
        else:
            expected_provenance_hash = source_hash
        if provenance_hash != expected_provenance_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {expected_provenance_hash}, got {provenance_hash}"
            )

    expected_keys = {
        "aosp_tag",
        "build_claim",
        "diagnostic_only",
        "patch_relative",
        "patch_sha256",
        "policy",
        "runtime_claim",
        "schema",
        "source_after_sha256",
        "source_before_sha256",
        "source_files",
        "status",
    }
    if set(value) != expected_keys:
        fail("Quickstep landscape Recents diagnostics receipt has unexpected fields")
    if value.get("schema") != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_SCHEMA:
        fail("Quickstep landscape Recents diagnostics receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("Quickstep landscape Recents diagnostics receipt does not report an applied source patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Quickstep landscape Recents diagnostics receipt has an unexpected AOSP tag")
    if value.get("patch_relative") != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE:
        fail("Quickstep landscape Recents diagnostics patch path changed")
    if value.get("patch_sha256") != expected_patch_sha256:
        fail("Quickstep landscape Recents diagnostics patch hash changed")
    if value.get("policy") != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_POLICY:
        fail("Quickstep landscape Recents diagnostics policy changed")
    if value.get("diagnostic_only") is not True or value.get("runtime_claim") is not False or value.get("build_claim") is not False:
        fail("Quickstep landscape Recents diagnostics receipt cannot claim build or runtime verification")

    source_files = value.get("source_files")
    expected_source_files = {
        "recents_view": {
            "relative": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE,
            "preimage_sha256": expected_recents_preimage_sha256,
            "postimage_sha256": expected_recents_postimage_sha256,
        },
        "touch_interaction_service": {
            "relative": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE,
            "preimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_PREIMAGE_SHA256,
            "postimage_sha256": QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256,
        },
    }
    if not isinstance(source_files, dict) or set(source_files) != set(expected_source_files):
        fail("Quickstep landscape Recents diagnostics receipt source_files do not match the two-file contract")
    for name, expected in expected_source_files.items():
        row = source_files.get(name)
        if not isinstance(row, dict):
            fail(f"Quickstep landscape Recents diagnostics receipt {name} source row is malformed")
        expected_keys = set(expected) | {"before_sha256", "after_sha256"}
        if set(row) != expected_keys:
            fail(f"Quickstep landscape Recents diagnostics receipt {name} source row fields changed")
        for key, expected_value in expected.items():
            if row.get(key) != expected_value:
                fail(f"Quickstep landscape Recents diagnostics receipt {name} source row changed: {key}")
        if row.get("after_sha256") != expected["postimage_sha256"]:
            fail(f"Quickstep landscape Recents diagnostics receipt {name} source row does not report the reviewed postimage")
        if row.get("before_sha256") not in {expected["preimage_sha256"], expected["postimage_sha256"]}:
            fail(f"Quickstep landscape Recents diagnostics receipt {name} source row has an unknown preimage state")
    if value.get("source_before_sha256") != source_files["recents_view"].get("before_sha256"):
        fail(
            "Quickstep landscape Recents diagnostics receipt top-level source_before_sha256 "
            "does not match the Recents source row"
        )
    if value.get("source_after_sha256") != source_files["recents_view"].get("after_sha256"):
        fail(
            "Quickstep landscape Recents diagnostics receipt top-level source_after_sha256 "
            "does not match the Recents source row"
        )
    if value.get("source_before_sha256") not in {
        expected_recents_preimage_sha256,
        expected_recents_postimage_sha256,
    }:
        fail("Quickstep landscape Recents diagnostics receipt has an unknown Recents preimage state")
    if value.get("source_after_sha256") != expected_recents_postimage_sha256:
        fail("Quickstep landscape Recents diagnostics receipt does not report the reviewed Recents postimage")
    if guest_fields.get("quickstep_landscape_recents_diagnostics_patch_status") != value.get("status"):
        fail("guest provenance Quickstep landscape Recents diagnostics status does not match the receipt")
    if guest_fields.get("quickstep_landscape_recents_diagnostics_runtime_verified") != "false":
        fail("guest provenance quickstep_landscape_recents_diagnostics_runtime_verified must be false")
    return value


def validate_quickstep_landscape_recents_layer_parity(
    balance_receipt: dict[str, Any],
    diagnostics_receipt: dict[str, Any],
) -> None:
    """Require the optional balance and diagnostics receipts to form one lineage.

    The two receipts are independently validated before this check.  This
    additional gate prevents the package flow from joining a current balance
    postimage with a legacy diagnostics preimage (or the reverse), and binds
    the diagnostics probe to the exact Recents source produced by the balance
    step.  A complete archived legacy pair remains valid for old exports.
    """
    balance_schema = balance_receipt.get("schema")
    if balance_schema == QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_SCHEMA:
        balance_family = "current"
        expected_balance_after = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256
        expected_diagnostics_before = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256
    elif balance_schema == "meomeoplayer.quickstep-landscape-recents-balance.v2":
        balance_family = "legacy"
        expected_balance_after = QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_LEGACY_SOURCE_POSTIMAGE_SHA256
        expected_diagnostics_before = QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_RECENTS_SOURCE_PREIMAGE_SHA256
    else:
        fail(
            "Quickstep landscape Recents layer parity has an unsupported "
            f"balance lineage family: {balance_schema!r}"
        )

    diagnostics_patch = diagnostics_receipt.get("patch_sha256")
    if diagnostics_patch == QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256:
        diagnostics_family = "current"
    elif diagnostics_patch == QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_LEGACY_PATCH_SHA256:
        diagnostics_family = "legacy"
    else:
        fail(
            "Quickstep landscape Recents layer parity has an unsupported "
            f"diagnostics lineage family: {diagnostics_patch!r}"
        )

    if balance_family != diagnostics_family:
        fail(
            "Quickstep landscape Recents layer lineage family mismatch: "
            f"balance={balance_family}, diagnostics={diagnostics_family}"
        )

    balance_after = balance_receipt.get("source_after_sha256")
    diagnostics_before = diagnostics_receipt.get("source_before_sha256")
    if balance_after != expected_balance_after:
        fail(
            "Quickstep landscape Recents layer parity balance postimage changed: "
            f"expected {expected_balance_after}, got {balance_after}"
        )
    if diagnostics_before != expected_diagnostics_before:
        fail(
            "Quickstep landscape Recents layer parity diagnostics preimage changed: "
            f"expected {expected_diagnostics_before}, got {diagnostics_before}"
        )
    if diagnostics_before != balance_after:
        fail(
            "Quickstep landscape Recents layer boundary mismatch: diagnostics "
            f"source_before_sha256 {diagnostics_before} does not equal balance "
            f"source_after_sha256 {balance_after}"
        )

    balance_sources = balance_receipt.get("source_files")
    diagnostics_sources = diagnostics_receipt.get("source_files")
    if not isinstance(balance_sources, dict) or not isinstance(diagnostics_sources, dict):
        fail("Quickstep landscape Recents layer parity source_files are malformed")
    balance_recents = balance_sources.get("recents_view")
    diagnostics_recents = diagnostics_sources.get("recents_view")
    if not isinstance(balance_recents, dict) or not isinstance(diagnostics_recents, dict):
        fail("Quickstep landscape Recents layer parity Recents source rows are malformed")
    if balance_recents.get("after_sha256") != balance_after:
        fail(
            "Quickstep landscape Recents layer parity balance Recents row does not "
            "match its top-level postimage"
        )
    if diagnostics_recents.get("before_sha256") != diagnostics_before:
        fail(
            "Quickstep landscape Recents layer parity diagnostics Recents row does "
            "not match its top-level preimage"
        )


def validate_quickstep_config_preload_readiness_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
    previous_receipt: Path,
) -> dict[str, Any]:
    """Validate the optional pinned Quickstep v8 source receipt.

    The worker receipt is the authoritative result of applying the exact
    four-file source patch.  Its composition record binds the hidden-
    navigation postimage used as the TouchInteractionService preimage, while
    its source rows bind each file's AOSP blob and before/after hashes.  The
    top-level ``previous_receipt`` additionally binds the exact hidden-
    navigation receipt bytes to both its checkout and exported source roles.
    Keep the helper, patch, provenance, checkout receipt, and exported receipt
    as five typed source roles so a package cannot promote a mixed or
    self-consistent but unrelated source contract.
    """
    receipt = named_guest_input(
        path,
        QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME,
        "Quickstep config preload readiness patch receipt",
    )
    hidden_receipt = named_guest_input(
        previous_receipt,
        QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
        "required Quickstep hidden-navigation patch receipt",
    )
    hidden_value = validate_quickstep_navigation_patch_receipt(
        hidden_receipt,
        source_records,
        artifact_hashes,
        guest_fields,
    )
    hidden_receipt_sha = sha256_file(hidden_receipt)
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get(
            "quickstep_config_preload_readiness_patch_report_export_sha256"
        ),
        "guest provenance quickstep_config_preload_readiness_patch_report_export_sha256",
    )
    inventory_export_sha = required_hash(
        source_records.get(
            "quickstep-config-preload-readiness-patch-report-export"
        ),
        "guest source hashes quickstep-config-preload-readiness-patch-report-export",
    )
    artifact_export_sha = required_hash(
        artifact_hashes.get(QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME),
        f"guest artifact hashes {QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME}",
    )
    if len({actual_receipt_sha, expected_export_sha, inventory_export_sha, artifact_export_sha}) != 1:
        fail(
            "Quickstep config preload readiness patch receipt export digests disagree"
        )
    checkout_report_sha = required_hash(
        source_records.get("quickstep-config-preload-readiness-patch-report"),
        "guest source hashes quickstep-config-preload-readiness-patch-report",
    )
    recorded_report_sha = required_hash(
        guest_fields.get("quickstep_config_preload_readiness_patch_report_sha256"),
        "guest provenance quickstep_config_preload_readiness_patch_report_sha256",
    )
    if checkout_report_sha != recorded_report_sha:
        fail(
            "guest provenance quickstep config preload readiness checkout report hash "
            "does not match the source inventory"
        )
    expected_source_hashes = {
        "quickstep-config-preload-readiness-patch": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256,
        "quickstep-config-preload-readiness-patch-script": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256,
        "quickstep-config-preload-readiness-provenance": QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256,
    }
    for role, field in (
        (
            "quickstep-config-preload-readiness-patch-script",
            "quickstep_config_preload_readiness_patch_script_sha256",
        ),
        (
            "quickstep-config-preload-readiness-patch",
            "quickstep_config_preload_readiness_patch_sha256",
        ),
        (
            "quickstep-config-preload-readiness-provenance",
            "quickstep_config_preload_readiness_provenance_sha256",
        ),
        (
            "quickstep-config-preload-readiness-patch-report",
            "quickstep_config_preload_readiness_patch_report_sha256",
        ),
        (
            "quickstep-config-preload-readiness-patch-report-export",
            "quickstep_config_preload_readiness_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed Quickstep "
                f"config preload readiness source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    value = load_json(receipt, "Quickstep config preload readiness patch receipt")
    expected_keys = {
        "aosp_tag",
        "composition",
        "patch",
        "provenance",
        "previous_receipt",
        "runtime_verified",
        "schema",
        "scope",
        "source_after_sha256",
        "source_before_sha256",
        "source_blob_sha1",
        "source_file",
        "source_files",
        "source_project",
        "source_project_revision",
        "source_project_tag_object",
        "status",
    }
    if set(value) != expected_keys:
        fail("Quickstep config preload readiness patch receipt has unexpected fields")
    if value.get("schema") != QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_SCHEMA:
        fail("Quickstep config preload readiness patch receipt has an unsupported schema")
    status = value.get("status")
    if status not in {"applied", "already_applied"}:
        fail(
            "Quickstep config preload readiness patch receipt does not report an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("Quickstep config preload readiness patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT:
        fail(
            "Quickstep config preload readiness patch receipt has an unexpected source project"
        )
    if (
        value.get("source_project_revision")
        != QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_REVISION
    ):
        fail(
            "Quickstep config preload readiness patch receipt has an unexpected source revision"
        )
    if (
        value.get("source_project_tag_object")
        != QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_TAG_OBJECT
    ):
        fail(
            "Quickstep config preload readiness patch receipt has an unexpected source tag object"
        )
    if value.get("source_file") != QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILE:
        fail(
            "Quickstep config preload readiness patch receipt source_file does not match "
            "the reviewed manifest"
        )
    for field, expected in (
        (
            "source_blob_sha1",
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_BLOB_SHA1,
        ),
        (
            "source_before_sha256",
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_BEFORE_SHA256,
        ),
        (
            "source_after_sha256",
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_AFTER_SHA256,
        ),
    ):
        observed = required_string(
            value.get(field), f"Quickstep config preload readiness patch receipt {field}"
        ).lower()
        expected_pattern = r"[0-9a-f]{40}" if field == "source_blob_sha1" else r"[0-9a-f]{64}"
        if re.fullmatch(expected_pattern, observed) is None or observed != expected:
            fail(
                f"Quickstep config preload readiness patch receipt {field} does not match "
                f"the reviewed source: expected {expected}, got {observed}"
            )
    if value.get("source_files") != list(QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_FILES):
        fail(
            "Quickstep config preload readiness patch receipt source_files do not match "
            "the reviewed four-file before/after contract"
        )
    if value.get("patch") != {
        "path": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE,
        "sha256": QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256,
    }:
        fail("Quickstep config preload readiness patch receipt patch record changed")
    if value.get("provenance") != {
        "path": QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE,
        "sha256": QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256,
    }:
        fail(
            "Quickstep config preload readiness patch receipt provenance record changed"
        )
    if value.get("composition") != QUICKSTEP_CONFIG_PRELOAD_READINESS_COMPOSITION:
        fail(
            "Quickstep config preload readiness patch receipt composition does not "
            "match the reviewed hidden-navigation composition contract"
        )
    previous = value.get("previous_receipt")
    if not isinstance(previous, dict) or set(previous) != (
        QUICKSTEP_CONFIG_PRELOAD_READINESS_PREVIOUS_RECEIPT_KEYS
    ):
        fail(
            "Quickstep config preload readiness patch receipt previous_receipt "
            "has unexpected fields"
        )
    expected_previous = {
        "schema": QUICKSTEP_NAVIGATION_PATCH_RECEIPT_SCHEMA,
        "status": hidden_value.get("status"),
        "source_after_sha256": QUICKSTEP_NAVIGATION_SOURCE_AFTER_SHA256,
        "sha256": hidden_receipt_sha,
    }
    if previous != expected_previous:
        fail(
            "Quickstep config preload readiness patch receipt previous_receipt "
            "does not match the actual hidden-navigation receipt"
        )
    checkout_report_sha = required_hash(
        source_records.get("quickstep-navigation-patch-report"),
        "guest source hashes quickstep-navigation-patch-report",
    )
    if previous["sha256"] != checkout_report_sha:
        fail(
            "Quickstep config preload readiness previous_receipt does not match "
            "the hidden-navigation checkout report"
        )
    if hidden_value.get("source_after_sha256") != (
        QUICKSTEP_CONFIG_PRELOAD_READINESS_COMPOSITION["required_previous_receipt"][
            "source_after_sha256"
        ]
    ):
        fail(
            "Quickstep config preload readiness previous hidden-navigation "
            "postimage does not match the composition contract"
        )
    if value.get("scope") != QUICKSTEP_CONFIG_PRELOAD_READINESS_SCOPE:
        fail(
            "Quickstep config preload readiness patch receipt scope does not match the "
            "reviewed configuration-preload/readiness contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "Quickstep config preload readiness patch receipt runtime_verified must be false"
        )
    if guest_fields.get("quickstep_config_preload_readiness_patch_status") not in {
        "applied",
        "already_applied",
    }:
        fail(
            "guest provenance quickstep_config_preload_readiness_patch_status is not applied"
        )
    if guest_fields.get("quickstep_config_preload_readiness_source_revision") != (
        QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_REVISION
    ):
        fail(
            "guest provenance quickstep_config_preload_readiness_source_revision does not "
            "match the reviewed revision"
        )
    if guest_fields.get("quickstep_config_preload_readiness_runtime_verified") != "false":
        fail(
            "guest provenance quickstep_config_preload_readiness_runtime_verified must be false"
        )
    return value


def validate_systemui_compact_qs_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional pinned SystemUI compact-QS patch receipt.

    The receipt is source-application evidence from the Android 16 r4
    ``frameworks/base`` checkout.  Its patch/helper hashes, source revision,
    per-file before/after contract, layout contract, and producer role map are
    all reviewed inputs.  The package boundary repeats those checks so a
    self-consistent but modified SystemUI export cannot be promoted.
    """
    receipt = named_guest_input(
        path,
        SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME,
        "SystemUI compact QS patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    recorded_export_sha = required_hash(
        guest_fields.get("systemui_compact_qs_patch_report_export_sha256"),
        "guest provenance systemui_compact_qs_patch_report_export_sha256",
    )
    if actual_receipt_sha != recorded_export_sha:
        fail(
            "SystemUI compact QS patch receipt export SHA-256 mismatch: "
            f"expected {recorded_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("systemui-compact-qs-patch-report-export"),
        "guest source hashes systemui-compact-qs-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "SystemUI compact QS patch receipt does not match the source inventory: "
            f"expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME)
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "SystemUI compact QS patch receipt does not match the artifact inventory: "
            f"expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    expected_source_hashes = {
        "systemui-compact-qs-patch": SYSTEMUI_COMPACT_QS_PATCH_SHA256,
        "systemui-compact-qs-patch-script": SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
    }
    for role, field in (
        ("systemui-compact-qs-patch", "systemui_compact_qs_patch_sha256"),
        ("systemui-compact-qs-patch-script", "systemui_compact_qs_patch_script_sha256"),
        ("systemui-compact-qs-patch-report", "systemui_compact_qs_patch_report_sha256"),
        (
            "systemui-compact-qs-patch-report-export",
            "systemui_compact_qs_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field),
            f"guest provenance {field}",
        )
        source_hash = required_hash(
            source_records.get(role),
            f"guest source hashes {role}",
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI source: "
                f"expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    compact_predecessor_records = (
        SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES & set(source_records)
    )
    if compact_predecessor_records != SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES:
        missing_predecessor = sorted(
            SYSTEMUI_COMPACT_QS_PREDECESSOR_SOURCE_ROLES - compact_predecessor_records
        )
        fail(
            "guest source hashes SystemUI compact QS predecessor records must be "
            f"complete for a current receipt; missing {missing_predecessor[0]}"
        )
    expected_predecessor_hashes = {
        "systemui-compact-qs-legacy-patch": SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256,
        "systemui-compact-qs-alpha2-patch": SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256,
        "systemui-compact-qs-alpha2-provenance": SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256,
    }
    for role, expected_hash in expected_predecessor_hashes.items():
        actual_hash = required_hash(
            source_records.get(role),
            f"guest source hashes {role}",
        )
        if actual_hash != expected_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"predecessor: expected {expected_hash}, got {actual_hash}"
            )
    v18_predecessor_hash = required_hash(
        source_records.get(SYSTEMUI_COMPACT_QS_V18_PREDECESSOR_SOURCE_ROLE),
        f"guest source hashes {SYSTEMUI_COMPACT_QS_V18_PREDECESSOR_SOURCE_ROLE}",
    )
    if v18_predecessor_hash != SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256:
        fail(
            "guest source hashes SystemUI compact QS V18 predecessor does not "
            "match the reviewed patch: "
            f"expected {SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256}, "
            f"got {v18_predecessor_hash}"
        )
    v19_predecessor_hash = required_hash(
        source_records.get(SYSTEMUI_COMPACT_QS_V19_PREDECESSOR_SOURCE_ROLE),
        f"guest source hashes {SYSTEMUI_COMPACT_QS_V19_PREDECESSOR_SOURCE_ROLE}",
    )
    if v19_predecessor_hash != SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256:
        fail(
            "guest source hashes SystemUI compact QS V19 predecessor does not "
            "match the reviewed patch: "
            f"expected {SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256}, "
            f"got {v19_predecessor_hash}"
        )
    overlay_validator_hash = required_hash(
        source_records.get(SYSTEMUI_OVERLAY_VALIDATOR_SOURCE_ROLE),
        f"guest source hashes {SYSTEMUI_OVERLAY_VALIDATOR_SOURCE_ROLE}",
    )
    if overlay_validator_hash != SYSTEMUI_OVERLAY_VALIDATOR_SHA256:
        fail(
            "guest source hashes systemui-overlay-validator does not match the "
            f"reviewed validator: expected {SYSTEMUI_OVERLAY_VALIDATOR_SHA256}, "
            f"got {overlay_validator_hash}"
        )

    compact_qs_provenance_hash = source_records.get(
        SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE
    )
    compact_qs_provenance_field = guest_fields.get(
        "systemui_compact_qs_provenance_sha256"
    )
    if compact_qs_provenance_hash is None or compact_qs_provenance_field is None:
        fail(
            "guest SystemUI compact QS provenance source and guest fields are "
            "required for a current compact QS receipt"
        )
    if compact_qs_provenance_hash != SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256:
        fail(
            "guest source hashes systemui-compact-qs-provenance does not match "
            "the reviewed SystemUI provenance"
        )
    if required_hash(
        compact_qs_provenance_field,
        "guest provenance systemui_compact_qs_provenance_sha256",
    ) != compact_qs_provenance_hash:
        fail(
            "guest provenance systemui_compact_qs_provenance_sha256 does not "
            "match the source inventory"
        )

    value = load_json(receipt, "SystemUI compact QS patch receipt")
    if value.get("schema") != SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_SCHEMA:
        fail(
            "SystemUI compact QS patch receipt has an unsupported schema: "
            f"{value.get('schema')!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        fail("SystemUI compact QS patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI compact QS patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_COMPACT_QS_SOURCE_PROJECT:
        fail("SystemUI compact QS patch receipt has an unexpected source project")
    if value.get("source_project_revision") != SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION:
        fail(
            "SystemUI compact QS patch receipt has an unexpected source project revision: "
            f"{value.get('source_project_revision')!r}"
        )
    if guest_fields.get("systemui_compact_qs_source_revision") != SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION:
        fail(
            "guest provenance systemui_compact_qs_source_revision does not match the "
            "reviewed SystemUI revision"
        )
    if guest_fields.get("systemui_compact_qs_patch_status") not in {"applied", "already_applied"}:
        fail("guest provenance systemui_compact_qs_patch_status is not an applied status")
    if guest_fields.get("systemui_compact_qs_runtime_verified") != "false":
        fail(
            "guest provenance systemui_compact_qs_runtime_verified must be false for "
            "the not-boot-verified guest export"
        )

    source_files = value.get("source_files")
    expected_source_files = [dict(record) for record in SYSTEMUI_COMPACT_QS_SOURCE_FILES]
    if source_files != expected_source_files:
        fail(
            "SystemUI compact QS patch receipt source_files do not match the reviewed "
            "before/after source contract"
        )

    patch = value.get("patch")
    if not isinstance(patch, dict):
        fail("SystemUI compact QS patch receipt is missing its patch record")
    if patch.get("path") != SYSTEMUI_COMPACT_QS_PATCH_RELATIVE:
        fail(
            "SystemUI compact QS patch receipt has an unexpected patch path: "
            f"{patch.get('path')!r}"
        )
    patch_sha = required_hash(
        patch.get("sha256"),
        "SystemUI compact QS patch receipt patch.sha256",
    )
    if patch_sha != SYSTEMUI_COMPACT_QS_PATCH_SHA256:
        fail(
            "SystemUI compact QS patch receipt patch.sha256 does not match the "
            f"reviewed patch: expected {SYSTEMUI_COMPACT_QS_PATCH_SHA256}, got {patch_sha}"
        )
    source_patch_sha = required_hash(
        source_records.get("systemui-compact-qs-patch"),
        "guest source hashes systemui-compact-qs-patch",
    )
    if patch_sha != source_patch_sha:
        fail(
            "SystemUI compact QS patch receipt patch hash does not match the source "
            "inventory"
        )

    if value.get("layout_contract") != SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT:
        fail(
            "SystemUI compact QS patch receipt layout_contract does not match the "
            "reviewed compact-height contract"
        )
    if value.get("composition") != SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT:
        fail(
            "SystemUI compact QS patch receipt composition does not match the "
            "reviewed SystemUI composition contract"
        )
    if value.get("source_inventory_roles") != SYSTEMUI_COMPACT_QS_SOURCE_INVENTORY_ROLES:
        fail(
            "SystemUI compact QS patch receipt source_inventory_roles does not match "
            "the reviewed producer contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "SystemUI compact QS patch receipt runtime_verified must be false for "
            "the not-boot-verified guest export"
        )
    return value


def validate_systemui_compact_qs_footer_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional post-continuous-corners QS footer receipt.

    The footer helper is a source-only successor stage.  The package gate
    binds its patch, helper, canonical provenance, validator, checkout report,
    and exported report to the exact source inventory rows emitted by the
    guest build.  The receipt's before/after source contract is checked again
    here so a self-consistent but unreviewed footer correction cannot cross
    the managed-package boundary.
    """
    receipt = named_guest_input(
        path,
        SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME,
        "SystemUI compact QS footer patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_compact_qs_footer_patch_report_export_sha256"),
        "guest provenance systemui_compact_qs_footer_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI compact QS footer patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("systemui-compact-qs-footer-patch-report-export"),
        "guest source hashes systemui-compact-qs-footer-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "SystemUI compact QS footer patch receipt does not match the source "
            f"inventory: expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(
        SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME
    )
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "SystemUI compact QS footer patch receipt does not match the artifact "
            f"inventory: expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    expected_source_hashes = {
        "systemui-compact-qs-footer-patch": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256,
        "systemui-compact-qs-footer-patch-script": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256,
        "systemui-compact-qs-footer-provenance": SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256,
        "systemui-compact-qs-footer-validator": SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256,
    }
    for role, field in (
        (
            "systemui-compact-qs-footer-patch",
            "systemui_compact_qs_footer_patch_sha256",
        ),
        (
            "systemui-compact-qs-footer-patch-script",
            "systemui_compact_qs_footer_patch_script_sha256",
        ),
        (
            "systemui-compact-qs-footer-provenance",
            "systemui_compact_qs_footer_provenance_sha256",
        ),
        (
            "systemui-compact-qs-footer-validator",
            "systemui_compact_qs_footer_validator_sha256",
        ),
        (
            "systemui-compact-qs-footer-patch-report",
            "systemui_compact_qs_footer_patch_report_sha256",
        ),
        (
            "systemui-compact-qs-footer-patch-report-export",
            "systemui_compact_qs_footer_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"footer source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    value = load_json(receipt, "SystemUI compact QS footer patch receipt")
    expected_keys = {
        "aosp_tag",
        "application_order",
        "layout_contract",
        "patch",
        "runtime_verified",
        "schema",
        "source_files",
        "source_project",
        "source_project_revision",
        "status",
    }
    if set(value) != expected_keys:
        fail("SystemUI compact QS footer patch receipt has unexpected fields")
    if value.get("schema") != SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_SCHEMA:
        fail("SystemUI compact QS footer patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("SystemUI compact QS footer patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI compact QS footer patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_PROJECT:
        fail("SystemUI compact QS footer patch receipt has an unexpected source project")
    if value.get("source_project_revision") != SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_PROJECT_REVISION:
        fail("SystemUI compact QS footer patch receipt has an unexpected source revision")
    if value.get("application_order") != list(SYSTEMUI_COMPACT_QS_FOOTER_APPLICATION_ORDER):
        fail("SystemUI compact QS footer patch receipt application order changed")
    if value.get("patch") != {
        "path": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE,
        "sha256": SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256,
    }:
        fail("SystemUI compact QS footer patch record does not match the reviewed patch")
    if value.get("source_files") != [dict(record) for record in SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_FILES]:
        fail("SystemUI compact QS footer patch source_files changed")
    if value.get("layout_contract") != SYSTEMUI_COMPACT_QS_FOOTER_LAYOUT_CONTRACT:
        fail("SystemUI compact QS footer patch layout contract changed")
    if value.get("runtime_verified") is not False:
        fail(
            "SystemUI compact QS footer patch receipt runtime_verified must be false "
            "for the not-boot-verified guest export"
        )
    return value


def validate_systemui_statusbar_battery_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional high-DPI status-bar battery source receipt."""
    receipt = named_guest_input(
        path,
        SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
        "SystemUI status-bar battery patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_statusbar_battery_patch_report_export_sha256"),
        "guest provenance systemui_statusbar_battery_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI status-bar battery patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    for role, field in (
        ("systemui-statusbar-battery-patch", "systemui_statusbar_battery_patch_sha256"),
        ("systemui-statusbar-battery-patch-script", "systemui_statusbar_battery_patch_script_sha256"),
        ("systemui-statusbar-battery-patch-report", "systemui_statusbar_battery_patch_report_sha256"),
        (
            "systemui-statusbar-battery-patch-report-export",
            "systemui_statusbar_battery_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        expected = {
            "systemui-statusbar-battery-patch": SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256,
            "systemui-statusbar-battery-patch-script": SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256,
        }.get(role)
        if expected is not None and source_hash != expected:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI battery source: "
                f"expected {expected}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    artifact_sha = artifact_hashes.get(SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail(
            "SystemUI status-bar battery patch receipt does not match the artifact inventory"
        )
    if actual_receipt_sha != required_hash(
        source_records.get("systemui-statusbar-battery-patch-report-export"),
        "guest source hashes systemui-statusbar-battery-patch-report-export",
    ):
        fail("SystemUI status-bar battery patch receipt does not match the source inventory")
    value = load_json(receipt, "SystemUI status-bar battery patch receipt")
    if value.get("schema") != SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_SCHEMA:
        fail("SystemUI status-bar battery patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("SystemUI status-bar battery patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI status-bar battery patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT:
        fail("SystemUI status-bar battery patch receipt has an unexpected source project")
    if value.get("source_project_revision") != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION:
        fail("SystemUI status-bar battery patch receipt has an unexpected source revision")
    if guest_fields.get("systemui_statusbar_battery_source_revision") != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION:
        fail("guest provenance SystemUI status-bar battery source revision does not match the reviewed revision")
    if guest_fields.get("systemui_statusbar_battery_patch_status") not in {"applied", "already_applied"}:
        fail("guest provenance SystemUI status-bar battery patch status is not applied")
    if guest_fields.get("systemui_statusbar_battery_runtime_verified") != "false":
        fail("guest provenance SystemUI status-bar battery runtime_verified must be false")
    source_file = value.get("source_file")
    expected_source_file = {
        "path": SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT + "/" + SYSTEMUI_STATUSBAR_BATTERY_SOURCE_FILE.removeprefix("frameworks/base/"),
        "blob_sha1": SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BLOB_SHA1,
        "before_sha256": SYSTEMUI_STATUSBAR_BATTERY_SOURCE_BEFORE_SHA256,
        "after_sha256": SYSTEMUI_STATUSBAR_BATTERY_SOURCE_AFTER_SHA256,
    }
    if source_file != expected_source_file:
        fail("SystemUI status-bar battery patch receipt source_file does not match the reviewed contract")
    patch = value.get("patch")
    if not isinstance(patch, dict) or patch.get("path") != SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE:
        fail("SystemUI status-bar battery patch receipt has an unexpected patch path")
    if required_hash(patch.get("sha256"), "SystemUI status-bar battery patch receipt patch.sha256") != SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256:
        fail("SystemUI status-bar battery patch receipt patch hash does not match the reviewed patch")
    if value.get("contract") != {
        "consumer": "BatteryViewModel.getStatusBarBatteryHeight",
        "resource": "status_bar_battery_unified_icon_height",
        "phone_path": "fixed_dp_slot_independent_of_fontScale",
        "connected_displays_path": "fixed_dp_slot_independent_of_fontScale",
        "renderer_changed": False,
    }:
        fail("SystemUI status-bar battery patch receipt contract does not match the reviewed contract")
    if value.get("source_inventory_roles") != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_INVENTORY_ROLES:
        fail("SystemUI status-bar battery patch receipt source_inventory_roles does not match the reviewed producer contract")
    if value.get("runtime_verified") is not False:
        fail("SystemUI status-bar battery patch receipt runtime_verified must be false")
    return value


def validate_systemui_compact_notification_width_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional compact-landscape notification-width receipt."""
    receipt = named_guest_input(
        path,
        SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
        "SystemUI compact notification-width patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_compact_notification_width_patch_report_export_sha256"),
        "guest provenance systemui_compact_notification_width_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI compact notification-width patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    for role, field in (
        (
            "systemui-compact-notification-width-patch",
            "systemui_compact_notification_width_patch_sha256",
        ),
        (
            "systemui-compact-notification-width-patch-script",
            "systemui_compact_notification_width_patch_script_sha256",
        ),
        (
            "systemui-compact-notification-width-patch-report",
            "systemui_compact_notification_width_patch_report_sha256",
        ),
        (
            "systemui-compact-notification-width-patch-report-export",
            "systemui_compact_notification_width_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        expected = {
            "systemui-compact-notification-width-patch": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256,
            "systemui-compact-notification-width-patch-script": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256,
        }.get(role)
        if expected is not None and source_hash != expected:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"compact notification-width source: expected {expected}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    artifact_sha = artifact_hashes.get(SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail(
            "SystemUI compact notification-width patch receipt does not match "
            "the artifact inventory"
        )
    if actual_receipt_sha != required_hash(
        source_records.get("systemui-compact-notification-width-patch-report-export"),
        "guest source hashes systemui-compact-notification-width-patch-report-export",
    ):
        fail(
            "SystemUI compact notification-width patch receipt does not match "
            "the source inventory"
        )
    value = load_json(receipt, "SystemUI compact notification-width patch receipt")
    if value.get("schema") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_SCHEMA:
        fail("SystemUI compact notification-width patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail(
            "SystemUI compact notification-width patch receipt does not report "
            "an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI compact notification-width patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT:
        fail(
            "SystemUI compact notification-width patch receipt has an unexpected "
            "source project"
        )
    if value.get("source_project_revision") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION:
        fail(
            "SystemUI compact notification-width patch receipt has an unexpected "
            "source revision"
        )
    if guest_fields.get("systemui_compact_notification_width_source_revision") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION:
        fail(
            "guest provenance SystemUI compact notification-width source revision "
            "does not match the reviewed revision"
        )
    if guest_fields.get("systemui_compact_notification_width_patch_status") not in {
        "applied",
        "already_applied",
    }:
        fail(
            "guest provenance SystemUI compact notification-width patch status "
            "is not applied"
        )
    if guest_fields.get("systemui_compact_notification_width_runtime_verified") != "false":
        fail(
            "guest provenance SystemUI compact notification-width runtime_verified "
            "must be false"
        )
    expected_source_file = {
        "path": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_FILE,
        "blob_sha1": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BLOB_SHA1,
        "before_sha256": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_BEFORE_SHA256,
        "after_sha256": SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_AFTER_SHA256,
    }
    if value.get("source_file") != expected_source_file:
        fail(
            "SystemUI compact notification-width patch receipt source_file does not "
            "match the reviewed contract"
        )
    patch = value.get("patch")
    if not isinstance(patch, dict) or patch.get("path") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE:
        fail("SystemUI compact notification-width patch receipt has an unexpected patch path")
    if required_hash(
        patch.get("sha256"),
        "SystemUI compact notification-width patch receipt patch.sha256",
    ) != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256:
        fail(
            "SystemUI compact notification-width patch receipt patch hash does not "
            "match the reviewed patch"
        )
    if value.get("contract") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_CONTRACT:
        fail(
            "SystemUI compact notification-width patch receipt contract does not "
            "match the reviewed contract"
        )
    if value.get("source_inventory_roles") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_INVENTORY_ROLES:
        fail(
            "SystemUI compact notification-width patch receipt source_inventory_roles "
            "does not match the reviewed producer contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "SystemUI compact notification-width patch receipt runtime_verified must "
            "be false"
        )
    legacy_record = value.get("v12_legacy_patch")
    if legacy_record is not None and legacy_record != {
        "path": QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE,
        "sha256": QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256,
        "reverse_applied_before_current_patch": True,
    }:
        fail(
            "Quickstep modern Recents patch receipt V12 legacy record changed"
        )
    return value


def validate_systemui_finite_qs_expansion_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the reviewed finite-QS successor or immutable V25 receipt.

    The current receipt is a v2 state-transition contract.  The old V25
    receipt remains accepted only as the exact legacy tuple; mixed patch,
    helper, provenance, or source hashes fail closed before the JSON body is
    trusted.
    """
    receipt = named_guest_input(
        path,
        SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
        "SystemUI finite QS expansion patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_finite_qs_expansion_patch_report_export_sha256"),
        "guest provenance systemui_finite_qs_expansion_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI finite QS expansion patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )

    lineages = {
        "successor": {
            "schema": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA,
            "patch": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256,
            "helper": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256,
            "provenance": SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256,
            "before": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BEFORE_SHA256,
            "after": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_AFTER_SHA256,
            "contract": SYSTEMUI_FINITE_QS_EXPANSION_CONTRACT,
            "statuses": {
                "applied",
                "already_applied",
                "migrated_legacy_after",
                "migrated_v26_after",
            },
            "migration": SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION,
        },
        "v26_legacy": {
            "schema": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_SCHEMA,
            "patch": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SHA256,
            "helper": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SCRIPT_SHA256,
            "provenance": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PROVENANCE_SHA256,
            "before": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BEFORE_SHA256,
            "after": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_SOURCE_AFTER_SHA256,
            "contract": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_CONTRACT,
            "statuses": {"applied", "already_applied", "migrated_legacy_after"},
            "migration": {
                "legacy_source_after_sha256": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256,
                "patch_sha256": SYSTEMUI_FINITE_QS_EXPANSION_MIGRATION_PATCH_SHA256,
                "strict": True,
            },
        },
        "v25_legacy": {
            "schema": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_RECEIPT_SCHEMA,
            "patch": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SHA256,
            "helper": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SCRIPT_SHA256,
            "provenance": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PROVENANCE_SHA256,
            "before": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BEFORE_SHA256,
            "after": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_SOURCE_AFTER_SHA256,
            "contract": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_CONTRACT,
            "statuses": {"applied", "already_applied"},
        },
    }
    matched_lineages = []
    for name, lineage in lineages.items():
        if (
            source_records.get("systemui-finite-qs-expansion-patch") == lineage["patch"]
            and source_records.get("systemui-finite-qs-expansion-patch-script")
            == lineage["helper"]
            and source_records.get("systemui-finite-qs-expansion-provenance")
            == lineage["provenance"]
            and guest_fields.get("systemui_finite_qs_expansion_patch_sha256")
            == lineage["patch"]
            and guest_fields.get("systemui_finite_qs_expansion_patch_script_sha256")
            == lineage["helper"]
            and guest_fields.get("systemui_finite_qs_expansion_provenance_sha256")
            == lineage["provenance"]
        ):
            matched_lineages.append((name, lineage))
    if len(matched_lineages) != 1:
        fail(
            "guest SystemUI finite QS expansion records contain a source that does "
            "not match the reviewed SystemUI finite QS expansion source (expected "
            "one successor or immutable V25 legacy lineage)"
        )
    lineage_name, lineage = matched_lineages[0]

    expected_source_hashes = {
        "systemui-finite-qs-expansion-patch": lineage["patch"],
        "systemui-finite-qs-expansion-patch-script": lineage["helper"],
        "systemui-finite-qs-expansion-provenance": lineage["provenance"],
    }
    for role, field in (
        (
            "systemui-finite-qs-expansion-patch",
            "systemui_finite_qs_expansion_patch_sha256",
        ),
        (
            "systemui-finite-qs-expansion-patch-script",
            "systemui_finite_qs_expansion_patch_script_sha256",
        ),
        (
            "systemui-finite-qs-expansion-provenance",
            "systemui_finite_qs_expansion_provenance_sha256",
        ),
        (
            "systemui-finite-qs-expansion-patch-report",
            "systemui_finite_qs_expansion_patch_report_sha256",
        ),
        (
            "systemui-finite-qs-expansion-patch-report-export",
            "systemui_finite_qs_expansion_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field),
            f"guest provenance {field}",
        )
        source_hash = required_hash(
            source_records.get(role),
            f"guest source hashes {role}",
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"finite QS expansion source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    artifact_sha = artifact_hashes.get(
        SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME
    )
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail(
            "SystemUI finite QS expansion patch receipt does not match the artifact "
            "inventory"
        )
    if actual_receipt_sha != required_hash(
        source_records.get("systemui-finite-qs-expansion-patch-report-export"),
        "guest source hashes systemui-finite-qs-expansion-patch-report-export",
    ):
        fail(
            "SystemUI finite QS expansion patch receipt does not match the source "
            "inventory"
        )

    value = load_json(receipt, "SystemUI finite QS expansion patch receipt")
    expected_keys = {
        "schema",
        "status",
        "aosp_tag",
        "source_project",
        "source_project_revision",
        "source_file",
        "patch",
        "contract",
        "source_inventory_roles",
        "runtime_verified",
    }
    if lineage_name in {"successor", "v26_legacy"}:
        expected_keys.add("migration")
    if set(value) != expected_keys:
        fail("SystemUI finite QS expansion patch receipt has unexpected fields")
    if value.get("schema") != lineage["schema"]:
        fail("SystemUI finite QS expansion patch receipt has an unsupported schema")
    if value.get("status") not in lineage["statuses"]:
        fail(
            "SystemUI finite QS expansion patch receipt does not report an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI finite QS expansion patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT:
        fail("SystemUI finite QS expansion patch receipt has an unexpected source project")
    if value.get("source_project_revision") != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION:
        fail("SystemUI finite QS expansion patch receipt has an unexpected source revision")
    if guest_fields.get("systemui_finite_qs_expansion_source_revision") != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION:
        fail(
            "guest provenance systemui_finite_qs_expansion_source_revision does not "
            "match the reviewed revision"
        )
    if guest_fields.get("systemui_finite_qs_expansion_patch_status") not in lineage["statuses"]:
        fail("guest provenance systemui_finite_qs_expansion_patch_status is not applied")
    if guest_fields.get("systemui_finite_qs_expansion_runtime_verified") != "false":
        fail("guest provenance systemui_finite_qs_expansion_runtime_verified must be false")

    expected_source_file = {
        "path": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_FILE,
        "blob_sha1": SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_BLOB_SHA1,
        "before_sha256": lineage["before"],
        "after_sha256": lineage["after"],
    }
    if value.get("source_file") != expected_source_file:
        fail(
            "SystemUI finite QS expansion patch receipt source_file does not match "
            "the reviewed before/after contract"
        )
    expected_patch = {
        "path": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE,
        "sha256": lineage["patch"],
    }
    if value.get("patch") != expected_patch:
        fail(
            "SystemUI finite QS expansion patch receipt patch does not match the "
            "reviewed patch"
        )
    if value.get("contract") != lineage["contract"]:
        fail("SystemUI finite QS expansion patch receipt contract does not match the reviewed layout contract")
    if lineage_name in {"successor", "v26_legacy"} and value.get("migration") != lineage["migration"]:
        fail("SystemUI finite QS expansion patch receipt migration contract does not match the reviewed lineage")
    if value.get("source_inventory_roles") != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_INVENTORY_ROLES:
        fail(
            "SystemUI finite QS expansion patch receipt source_inventory_roles does "
            "not match the reviewed producer contract"
        )
    if value.get("runtime_verified") is not False:
        fail("SystemUI finite QS expansion patch receipt runtime_verified must be false")
    return value

def validate_wms_boot_lock_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the pinned framework WMS boot-lock source receipt."""
    receipt = named_guest_input(
        path,
        WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME,
        "WMS boot-lock patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("wms_boot_lock_patch_report_export_sha256"),
        "guest provenance wms_boot_lock_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "WMS boot-lock patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    expected_source_hashes = {
        "wms-boot-lock-patch": WMS_BOOT_LOCK_PATCH_SHA256,
        "wms-boot-lock-patch-script": WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256,
        "wms-boot-lock-provenance": WMS_BOOT_LOCK_PROVENANCE_SHA256,
        "wms-boot-lock-source": WMS_BOOT_LOCK_SOURCE_AFTER_SHA256,
    }
    for role, field in (
        ("wms-boot-lock-patch", "wms_boot_lock_patch_sha256"),
        ("wms-boot-lock-patch-script", "wms_boot_lock_patch_script_sha256"),
        ("wms-boot-lock-provenance", "wms_boot_lock_provenance_sha256"),
        ("wms-boot-lock-patch-report", "wms_boot_lock_patch_report_sha256"),
        ("wms-boot-lock-patch-report-export", "wms_boot_lock_patch_report_export_sha256"),
        ("wms-boot-lock-source", "wms_boot_lock_source_sha256"),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed WMS "
                f"boot-lock source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    artifact_sha = artifact_hashes.get(WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail("WMS boot-lock patch receipt does not match the artifact inventory")
    if actual_receipt_sha != required_hash(
        source_records.get("wms-boot-lock-patch-report-export"),
        "guest source hashes wms-boot-lock-patch-report-export",
    ):
        fail("WMS boot-lock patch receipt does not match the source inventory")
    if required_hash(
        source_records.get("wms-boot-lock-patch-report"),
        "guest source hashes wms-boot-lock-patch-report",
    ) != required_hash(
        guest_fields.get("wms_boot_lock_patch_report_sha256"),
        "guest provenance wms_boot_lock_patch_report_sha256",
    ):
        fail("WMS boot-lock checkout receipt does not match the guest provenance")

    value = load_json(receipt, "WMS boot-lock patch receipt")
    expected_keys = {
        "schema", "status", "aosp_tag", "source_project",
        "source_project_revision", "source_file", "source_blob_sha1",
        "source_before_sha256", "source_after_sha256", "patch",
        "runtime_verified", "observed_source_sha256", "patch_input", "design",
    }
    if set(value) != expected_keys:
        fail("WMS boot-lock patch receipt has unexpected fields")
    if value.get("schema") != WMS_BOOT_LOCK_PATCH_RECEIPT_SCHEMA:
        fail("WMS boot-lock patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("WMS boot-lock patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("WMS boot-lock patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != WMS_BOOT_LOCK_SOURCE_PROJECT:
        fail("WMS boot-lock patch receipt has an unexpected source project")
    if value.get("source_project_revision") != WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION:
        fail("WMS boot-lock patch receipt has an unexpected source revision")
    if value.get("source_file") != WMS_BOOT_LOCK_SOURCE_FILE:
        fail("WMS boot-lock patch receipt source file changed")
    if value.get("source_blob_sha1") != WMS_BOOT_LOCK_SOURCE_BLOB_SHA1:
        fail("WMS boot-lock patch receipt source blob changed")
    if value.get("source_before_sha256") != WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256:
        fail("WMS boot-lock patch receipt source preimage changed")
    if value.get("source_after_sha256") != WMS_BOOT_LOCK_SOURCE_AFTER_SHA256:
        fail("WMS boot-lock patch receipt source postimage changed")
    if value.get("observed_source_sha256") != WMS_BOOT_LOCK_SOURCE_AFTER_SHA256:
        fail("WMS boot-lock patch receipt does not contain the reviewed source postimage")
    if value.get("patch") != {
        "path": WMS_BOOT_LOCK_PATCH_RELATIVE,
        "sha256": WMS_BOOT_LOCK_PATCH_SHA256,
    }:
        fail("WMS boot-lock patch receipt patch record changed")
    if value.get("runtime_verified") is not False:
        fail("WMS boot-lock patch receipt runtime_verified must be false")
    patch_input = value.get("patch_input")
    if not isinstance(patch_input, str) or not patch_input.startswith("/"):
        fail("WMS boot-lock patch receipt patch_input must be an absolute path")
    patch_input_path = PurePosixPath(patch_input)
    if ".." in patch_input_path.parts or patch_input_path.name != Path(WMS_BOOT_LOCK_PATCH_RELATIVE).name:
        fail("WMS boot-lock patch receipt patch_input is not a safe reviewed patch path")
    if value.get("design") != WMS_BOOT_LOCK_DESIGN:
        fail("WMS boot-lock patch receipt design contract changed")
    if guest_fields.get("wms_boot_lock_patch_status") != value.get("status"):
        fail("guest provenance WMS boot-lock status does not match the receipt")
    if guest_fields.get("wms_boot_lock_source_revision") != WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION:
        fail("guest provenance WMS boot-lock source revision does not match the receipt")
    if guest_fields.get("wms_boot_lock_source_blob_sha1") != WMS_BOOT_LOCK_SOURCE_BLOB_SHA1:
        fail("guest provenance WMS boot-lock source blob does not match the receipt")
    if guest_fields.get("wms_boot_lock_source_before_sha256") != WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256:
        fail("guest provenance WMS boot-lock source preimage does not match the receipt")
    if guest_fields.get("wms_boot_lock_source_after_sha256") != WMS_BOOT_LOCK_SOURCE_AFTER_SHA256:
        fail("guest provenance WMS boot-lock source postimage does not match the receipt")
    if guest_fields.get("wms_boot_lock_runtime_verified") != "false":
        fail("guest provenance wms_boot_lock_runtime_verified must be false")
    for field, expected_basename in (
        ("wms_boot_lock_patch_script", Path(WMS_BOOT_LOCK_PATCH_SCRIPT_RELATIVE).name),
        ("wms_boot_lock_patch", Path(WMS_BOOT_LOCK_PATCH_RELATIVE).name),
        ("wms_boot_lock_provenance", Path(WMS_BOOT_LOCK_PROVENANCE_RELATIVE).name),
        ("wms_boot_lock_patch_report", Path(WMS_BOOT_LOCK_PATCH_REPORT_RELATIVE).name),
        ("wms_boot_lock_patch_report_export", WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME),
        ("wms_boot_lock_source_file", Path(WMS_BOOT_LOCK_SOURCE_FILE).name),
    ):
        recorded_guest_path(
            guest_fields.get(field), field, expected_basename
        )
    return value


def validate_systemui_compact_notification_scroll_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional compact-landscape notification-scroll receipt."""
    receipt = named_guest_input(
        path,
        SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
        "SystemUI compact notification-scroll patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_compact_notification_scroll_patch_report_export_sha256"),
        "guest provenance systemui_compact_notification_scroll_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI compact notification-scroll patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    for role, field in (
        (
            "systemui-compact-notification-scroll-patch",
            "systemui_compact_notification_scroll_patch_sha256",
        ),
        (
            "systemui-compact-notification-scroll-patch-script",
            "systemui_compact_notification_scroll_patch_script_sha256",
        ),
        (
            "systemui-compact-notification-scroll-patch-report",
            "systemui_compact_notification_scroll_patch_report_sha256",
        ),
        (
            "systemui-compact-notification-scroll-patch-report-export",
            "systemui_compact_notification_scroll_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        expected = {
            "systemui-compact-notification-scroll-patch": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256,
            "systemui-compact-notification-scroll-patch-script": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256,
        }.get(role)
        if expected is not None and source_hash != expected:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"compact notification-scroll source: expected {expected}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    artifact_sha = artifact_hashes.get(SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail(
            "SystemUI compact notification-scroll patch receipt does not match "
            "the artifact inventory"
        )
    if actual_receipt_sha != required_hash(
        source_records.get("systemui-compact-notification-scroll-patch-report-export"),
        "guest source hashes systemui-compact-notification-scroll-patch-report-export",
    ):
        fail(
            "SystemUI compact notification-scroll patch receipt does not match "
            "the source inventory"
        )
    value = load_json(receipt, "SystemUI compact notification-scroll patch receipt")
    if value.get("schema") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_SCHEMA:
        fail("SystemUI compact notification-scroll patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail(
            "SystemUI compact notification-scroll patch receipt does not report "
            "an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI compact notification-scroll patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT:
        fail(
            "SystemUI compact notification-scroll patch receipt has an unexpected "
            "source project"
        )
    if value.get("source_project_revision") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION:
        fail(
            "SystemUI compact notification-scroll patch receipt has an unexpected "
            "source revision"
        )
    if guest_fields.get("systemui_compact_notification_scroll_source_revision") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION:
        fail(
            "guest provenance SystemUI compact notification-scroll source revision "
            "does not match the reviewed revision"
        )
    if guest_fields.get("systemui_compact_notification_scroll_patch_status") not in {
        "applied",
        "already_applied",
    }:
        fail(
            "guest provenance SystemUI compact notification-scroll patch status "
            "is not applied"
        )
    if guest_fields.get("systemui_compact_notification_scroll_runtime_verified") != "false":
        fail(
            "guest provenance SystemUI compact notification-scroll runtime_verified "
            "must be false"
        )
    expected_source_files = [
        {
            "path": source_file,
            "blob_sha1": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BLOB_SHA1[source_file],
            "before_sha256": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_BEFORE_SHA256[source_file],
            "after_sha256": SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_AFTER_SHA256[source_file],
        }
        for source_file in SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_FILES
    ]
    if value.get("source_files") != expected_source_files:
        fail(
            "SystemUI compact notification-scroll patch receipt source_files does not "
            "match the reviewed contract"
        )
    patch = value.get("patch")
    if not isinstance(patch, dict) or patch.get("path") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE:
        fail("SystemUI compact notification-scroll patch receipt has an unexpected patch path")
    if required_hash(
        patch.get("sha256"),
        "SystemUI compact notification-scroll patch receipt patch.sha256",
    ) != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256:
        fail(
            "SystemUI compact notification-scroll patch receipt patch hash does not "
            "match the reviewed patch"
        )
    if value.get("contract") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_CONTRACT:
        fail(
            "SystemUI compact notification-scroll patch receipt contract does not "
            "match the reviewed contract"
        )
    if value.get("source_inventory_roles") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_INVENTORY_ROLES:
        fail(
            "SystemUI compact notification-scroll patch receipt source_inventory_roles "
            "does not match the reviewed producer contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "SystemUI compact notification-scroll patch receipt runtime_verified must "
            "be false"
        )
    return value


def validate_systemui_continuous_corners_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional pinned SystemUI continuous-corners receipt.

    This contract is deliberately source-only.  It binds the helper, patch,
    provenance record, checkout receipt, exported receipt, and all eleven
    post-image SystemUI source hashes.  It does not turn a successful source
    apply into a booted or visual/runtime acceptance claim.
    """
    receipt = named_guest_input(
        path,
        SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME,
        "SystemUI continuous-corners patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    expected_export_sha = required_hash(
        guest_fields.get("systemui_continuous_corners_patch_report_export_sha256"),
        "guest provenance systemui_continuous_corners_patch_report_export_sha256",
    )
    if actual_receipt_sha != expected_export_sha:
        fail(
            "SystemUI continuous-corners patch receipt export SHA-256 mismatch: "
            f"expected {expected_export_sha}, got {actual_receipt_sha}"
        )
    inventory_export_sha = required_hash(
        source_records.get("systemui-continuous-corners-patch-report-export"),
        "guest source hashes systemui-continuous-corners-patch-report-export",
    )
    if actual_receipt_sha != inventory_export_sha:
        fail(
            "SystemUI continuous-corners patch receipt does not match the source "
            f"inventory: expected {inventory_export_sha}, got {actual_receipt_sha}"
        )
    artifact_export_sha = artifact_hashes.get(
        SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME
    )
    if artifact_export_sha is None:
        fail(
            "guest artifact hashes is missing "
            f"{SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME}"
        )
    if actual_receipt_sha != artifact_export_sha:
        fail(
            "SystemUI continuous-corners patch receipt does not match the artifact "
            f"inventory: expected {artifact_export_sha}, got {actual_receipt_sha}"
        )

    expected_source_hashes = {
        "systemui-continuous-corners-patch": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
        "systemui-continuous-corners-patch-script": SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256,
        "systemui-continuous-corners-provenance": SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256,
    }
    for role, field in (
        (
            "systemui-continuous-corners-patch",
            "systemui_continuous_corners_patch_sha256",
        ),
        (
            "systemui-continuous-corners-patch-script",
            "systemui_continuous_corners_patch_script_sha256",
        ),
        (
            "systemui-continuous-corners-provenance",
            "systemui_continuous_corners_provenance_sha256",
        ),
        (
            "systemui-continuous-corners-patch-report",
            "systemui_continuous_corners_patch_report_sha256",
        ),
        (
            "systemui-continuous-corners-patch-report-export",
            "systemui_continuous_corners_patch_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected_source_hash = expected_source_hashes.get(role)
        if expected_source_hash is not None and source_hash != expected_source_hash:
            fail(
                f"guest source hashes {role} does not match the reviewed SystemUI "
                f"continuous-corners source: expected {expected_source_hash}, got {source_hash}"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    value = load_json(receipt, "SystemUI continuous-corners patch receipt")
    if value.get("schema") != SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_SCHEMA:
        fail(
            "SystemUI continuous-corners patch receipt has an unsupported schema: "
            f"{value.get('schema')!r}"
        )
    if value.get("status") not in {"applied", "already_applied"}:
        fail(
            "SystemUI continuous-corners patch receipt does not report an applied patch"
        )
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI continuous-corners patch receipt has an unexpected AOSP tag")
    if value.get("source_project") != SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT:
        fail(
            "SystemUI continuous-corners patch receipt has an unexpected source project"
        )
    if value.get("source_project_revision") != SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION:
        fail(
            "SystemUI continuous-corners patch receipt has an unexpected source "
            "project revision"
        )
    if guest_fields.get("systemui_continuous_corners_source_revision") != SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION:
        fail(
            "guest provenance systemui_continuous_corners_source_revision does not "
            "match the reviewed SystemUI revision"
        )
    if guest_fields.get("systemui_continuous_corners_patch_status") not in {
        "applied",
        "already_applied",
    }:
        fail(
            "guest provenance systemui_continuous_corners_patch_status is not an "
            "applied status"
        )
    if guest_fields.get("systemui_continuous_corners_runtime_verified") != "false":
        fail(
            "guest provenance systemui_continuous_corners_runtime_verified must be "
            "false for the not-boot-verified guest export"
        )
    expected_source_file_variants = [
        [dict(record) for record in records]
        for records in SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILE_VARIANTS
    ]
    if value.get("source_files") not in expected_source_file_variants:
        fail(
            "SystemUI continuous-corners patch receipt source_files do not match "
            "the reviewed 11-file post-image or exact footer-successor contract"
        )
    patch = value.get("patch")
    if not isinstance(patch, dict):
        fail("SystemUI continuous-corners patch receipt is missing its patch record")
    if patch.get("path") != SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE:
        fail(
            "SystemUI continuous-corners patch receipt has an unexpected patch path: "
            f"{patch.get('path')!r}"
        )
    patch_sha = required_hash(
        patch.get("sha256"),
        "SystemUI continuous-corners patch receipt patch.sha256",
    )
    if patch_sha != SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256:
        fail(
            "SystemUI continuous-corners patch receipt patch.sha256 does not match "
            f"the reviewed patch: expected {SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256}, got {patch_sha}"
        )
    if value.get("provenance_path") != SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE:
        fail(
            "SystemUI continuous-corners patch receipt has an unexpected provenance path"
        )
    if value.get("scope") != SYSTEMUI_CONTINUOUS_CORNERS_SCOPE:
        fail(
            "SystemUI continuous-corners patch receipt scope does not match the "
            "reviewed consumer-only contract"
        )
    if value.get("runtime_verified") is not False:
        fail(
            "SystemUI continuous-corners patch receipt runtime_verified must be false"
        )
    return value


def validate_systemui_volume_panel_patch_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the optional high-font-scale Volume Panel receipt.

    The receipt is produced by the content-guarded patch helper.  The package
    boundary binds its exported bytes to all three guest records: the helper,
    the checkout report, and the exported report.  Older guest exports omit
    this complete group and remain valid; a partial group is rejected before
    any package staging starts.
    """
    receipt = named_guest_input(
        path,
        SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
        "SystemUI Volume Panel patch receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    for role, field in (
        ("volume-panel-patch-script", "volume_panel_patch_script_sha256"),
        ("volume-panel-patch-report", "volume_panel_patch_report_sha256"),
        ("volume-panel-patch-report-export", "volume_panel_patch_report_export_sha256"),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field),
            f"guest provenance {field}",
        )
        source_hash = required_hash(
            source_records.get(role),
            f"guest source hashes {role}",
        )
        if role == "volume-panel-patch-script" and source_hash != SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_SHA256:
            fail(
                "guest source hashes volume-panel-patch-script does not match the "
                "reviewed Volume Panel helper"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )

    if actual_receipt_sha != required_hash(
        source_records.get("volume-panel-patch-report-export"),
        "guest source hashes volume-panel-patch-report-export",
    ):
        fail("SystemUI Volume Panel patch receipt does not match the source inventory")
    if actual_receipt_sha != required_hash(
        guest_fields.get("volume_panel_patch_report_export_sha256"),
        "guest provenance volume_panel_patch_report_export_sha256",
    ):
        fail("SystemUI Volume Panel patch receipt does not match guest provenance")
    artifact_sha = artifact_hashes.get(SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail("SystemUI Volume Panel patch receipt does not match the artifact inventory")

    value = load_json(receipt, "SystemUI Volume Panel patch receipt")
    if value.get("schema") != SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_SCHEMA:
        fail("SystemUI Volume Panel patch receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("SystemUI Volume Panel patch receipt does not report an applied patch")
    if value.get("aosp_tag") != AOSP_TAG:
        fail("SystemUI Volume Panel patch receipt has an unexpected AOSP tag")
    if value.get("design") != SYSTEMUI_VOLUME_PANEL_CONTRACT:
        fail("SystemUI Volume Panel patch receipt design does not match the reviewed contract")

    source = value.get("source")
    if not isinstance(source, list) or len(source) != 2:
        fail("SystemUI Volume Panel patch receipt source must contain two source records")
    expected_source = (
        (
            SYSTEMUI_VOLUME_PANEL_ROOT_RELATIVE,
            SYSTEMUI_VOLUME_PANEL_ROOT_BASE_SHA256,
            SYSTEMUI_VOLUME_PANEL_ROOT_PATCHED_SHA256,
        ),
        (
            SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_RELATIVE,
            SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_BASE_SHA256,
            SYSTEMUI_VOLUME_PANEL_MEDIA_OUTPUT_PATCHED_SHA256,
        ),
    )
    for item, (expected_path, base_sha, patched_sha) in zip(source, expected_source):
        if not isinstance(item, dict):
            fail("SystemUI Volume Panel patch receipt source contains an invalid record")
        state = item.get("state")
        if state not in {"base", "patched"}:
            fail("SystemUI Volume Panel patch receipt source has an invalid state")
        expected = {
            "path": expected_path,
            "sha256_before": base_sha if state == "base" else patched_sha,
            "sha256_after": patched_sha,
            "state": state,
        }
        if item != expected:
            fail("SystemUI Volume Panel patch receipt source does not match the reviewed hashes")
    return value


def validate_gfxstream_process_metadata_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the exact gfxstream process metadata source boundary.

    The exported report is generated by the pinned helper.  Bind all four
    source roles, the raw/provenance hashes, and the report's source revision
    and before/after file hashes so a helper or patch drift cannot cross into a
    managed package as a merely self-consistent JSON file.
    """
    receipt = named_guest_input(
        path,
        GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
        "gfxstream process-metadata receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    for role, field in (
        (
            "gfxstream-process-metadata-patch-script",
            "gfxstream_process_metadata_patch_script_sha256",
        ),
        (
            "gfxstream-process-metadata-patch",
            "gfxstream_process_metadata_patch_sha256",
        ),
        (
            "gfxstream-process-metadata-report",
            "gfxstream_process_metadata_report_sha256",
        ),
        (
            "gfxstream-process-metadata-report-export",
            "gfxstream_process_metadata_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(guest_fields.get(field), f"guest provenance {field}")
        source_hash = required_hash(source_records.get(role), f"guest source hashes {role}")
        if role == "gfxstream-process-metadata-patch-script" and source_hash != GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_SHA256:
            fail("guest source hashes gfxstream process-metadata helper does not match the reviewed helper")
        if role == "gfxstream-process-metadata-patch" and source_hash != GFXSTREAM_PROCESS_METADATA_PATCH_SHA256:
            fail("guest source hashes gfxstream process-metadata patch does not match the reviewed patch")
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    if required_hash(
        guest_fields.get("gfxstream_process_metadata_report_export_sha256"),
        "guest provenance gfxstream_process_metadata_report_export_sha256",
    ) != actual_receipt_sha:
        fail("gfxstream process-metadata receipt does not match guest provenance")
    if required_hash(
        source_records.get("gfxstream-process-metadata-report-export"),
        "guest source hashes gfxstream-process-metadata-report-export",
    ) != actual_receipt_sha:
        fail("gfxstream process-metadata receipt does not match the source inventory")
    if required_hash(
        source_records.get("gfxstream-process-metadata-report"),
        "guest source hashes gfxstream-process-metadata-report",
    ) != actual_receipt_sha:
        fail("gfxstream process-metadata checkout report does not match the exported receipt")
    artifact_sha = artifact_hashes.get(GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail("gfxstream process-metadata receipt does not match the artifact inventory")

    value = load_json(receipt, "gfxstream process-metadata receipt")
    expected_keys = {
        "schema",
        "status",
        "patch",
        "source_project",
        "source_revision",
        "expected_source_revision",
        "source_revision_match",
        "changed_files",
        "metadata",
        "verification",
    }
    if set(value) != expected_keys:
        fail("gfxstream process-metadata receipt has unexpected fields")
    if value.get("schema") != GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_SCHEMA:
        fail("gfxstream process-metadata receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("gfxstream process-metadata receipt does not report an applied patch")
    patch = value.get("patch")
    if not isinstance(patch, dict) or set(patch) != {"path", "sha256"}:
        fail("gfxstream process-metadata receipt patch record is malformed")
    patch_path = patch.get("path")
    patch_posix = PurePosixPath(patch_path) if isinstance(patch_path, str) else None
    if (
        patch_posix is None
        or not patch_posix.is_absolute()
        or ".." in patch_posix.parts
        or "\\" in patch_path
        or "\x00" in patch_path
        or any(character.isspace() for character in patch_path)
        or patch_posix.name != Path(GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE).name
    ):
        fail("gfxstream process-metadata receipt patch path is invalid")
    if patch.get("sha256") != GFXSTREAM_PROCESS_METADATA_PATCH_SHA256:
        fail("gfxstream process-metadata receipt patch hash does not match the reviewed patch")
    if (
        value.get("source_project") != GFXSTREAM_PROCESS_METADATA_SOURCE_PROJECT
        or value.get("source_revision") != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION
        or value.get("expected_source_revision") != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION
        or value.get("source_revision_match") is not True
    ):
        fail("gfxstream process-metadata receipt source revision is not the reviewed revision")
    if value.get("changed_files") != [
        {
            "path": GFXSTREAM_PROCESS_METADATA_SOURCE_FILE,
            "before_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_BEFORE_SHA256,
            "after_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
        }
    ]:
        fail("gfxstream process-metadata receipt changed source does not match the reviewed boundary")
    if value.get("metadata") != GFXSTREAM_PROCESS_METADATA_RECEIPT_METADATA:
        fail("gfxstream process-metadata receipt metadata does not match the reviewed contract")
    if value.get("verification") != {
        "source_sha256": GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256,
        "structural_checks": "passed",
        "runtime_verified": False,
    }:
        fail("gfxstream process-metadata receipt verification is not the reviewed result")
    if guest_fields.get("gfxstream_process_metadata_status") != value.get("status"):
        fail("guest provenance gfxstream process-metadata status does not match the receipt")
    if guest_fields.get("gfxstream_process_metadata_source_revision") != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION:
        fail("guest provenance gfxstream process-metadata source revision does not match the receipt")
    if guest_fields.get("gfxstream_process_metadata_source_sha256") != GFXSTREAM_PROCESS_METADATA_SOURCE_AFTER_SHA256:
        fail("guest provenance gfxstream process-metadata source hash does not match the receipt")
    if guest_fields.get("gfxstream_process_metadata_runtime_verified") != "false":
        fail("guest provenance gfxstream process-metadata runtime verification must be false")
    return value


def validate_renderengine_context_priority_receipt(
    path: Path,
    source_records: dict[str, str],
    artifact_hashes: dict[str, str],
    guest_fields: dict[str, str],
) -> dict[str, Any]:
    """Validate the complete new0011 RenderEngine source/receipt boundary.

    The five typed source rows are deliberately checked against the reviewed
    patch, helper, provenance, and two receipt copies.  Receipt JSON is then
    bound to the same source revision, changed-file before/after hashes, and
    immutable cache design.  A self-consistent receipt for a different source
    image cannot cross the managed-package boundary.
    """
    receipt = named_guest_input(
        path,
        RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
        "RenderEngine context-priority receipt",
    )
    actual_receipt_sha = sha256_file(receipt)
    for role, field in (
        (
            "renderengine-context-priority-patch-script",
            "renderengine_context_priority_patch_script_sha256",
        ),
        (
            "renderengine-context-priority-patch",
            "renderengine_context_priority_patch_sha256",
        ),
        (
            "renderengine-context-priority-provenance",
            "renderengine_context_priority_provenance_sha256",
        ),
        (
            "renderengine-context-priority-report",
            "renderengine_context_priority_report_sha256",
        ),
        (
            "renderengine-context-priority-report-export",
            "renderengine_context_priority_report_export_sha256",
        ),
    ):
        provenance_hash = required_hash(
            guest_fields.get(field), f"guest provenance {field}"
        )
        source_hash = required_hash(
            source_records.get(role), f"guest source hashes {role}"
        )
        expected = {
            "renderengine-context-priority-patch-script": RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_SHA256,
            "renderengine-context-priority-patch": RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256,
            "renderengine-context-priority-provenance": RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_SHA256,
        }.get(role)
        if expected is not None and source_hash != expected:
            fail(
                f"guest source hashes {role} does not match the reviewed RenderEngine source"
            )
        if provenance_hash != source_hash:
            fail(
                f"guest provenance {field} does not match source role {role}: "
                f"expected {source_hash}, got {provenance_hash}"
            )
    if required_hash(
        guest_fields.get("renderengine_context_priority_report_export_sha256"),
        "guest provenance renderengine_context_priority_report_export_sha256",
    ) != actual_receipt_sha:
        fail("RenderEngine context-priority receipt does not match guest provenance")
    for role in (
        "renderengine-context-priority-report",
        "renderengine-context-priority-report-export",
    ):
        if required_hash(source_records.get(role), f"guest source hashes {role}") != actual_receipt_sha:
            fail("RenderEngine context-priority receipt does not match the source inventory")
    artifact_sha = artifact_hashes.get(RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME)
    if artifact_sha is None or artifact_sha != actual_receipt_sha:
        fail("RenderEngine context-priority receipt does not match the artifact inventory")

    value = load_json(receipt, "RenderEngine context-priority receipt")
    expected_keys = {
        "schema",
        "status",
        "patch",
        "source_project",
        "source_revision",
        "expected_source_revision",
        "source_revision_match",
        "changed_files",
        "design",
        "verification",
    }
    if set(value) != expected_keys:
        fail("RenderEngine context-priority receipt has unexpected fields")
    if value.get("schema") != RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_SCHEMA:
        fail("RenderEngine context-priority receipt has an unsupported schema")
    if value.get("status") not in {"applied", "already_applied"}:
        fail("RenderEngine context-priority receipt does not report an applied patch")
    patch_record = value.get("patch")
    if not isinstance(patch_record, dict) or set(patch_record) != {"path", "sha256"}:
        fail("RenderEngine context-priority receipt patch record is malformed")
    patch_path = patch_record.get("path")
    patch_posix = PurePosixPath(patch_path) if isinstance(patch_path, str) else None
    if (
        patch_posix is None
        or not patch_posix.is_absolute()
        or ".." in patch_posix.parts
        or "\\" in patch_path
        or "\x00" in patch_path
        or any(character.isspace() for character in patch_path)
        or patch_posix.name != Path(RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE).name
    ):
        fail("RenderEngine context-priority receipt patch path is invalid")
    if patch_record.get("sha256") != RENDERENGINE_CONTEXT_PRIORITY_PATCH_SHA256:
        fail("RenderEngine context-priority receipt patch hash does not match the reviewed patch")
    if (
        value.get("source_project") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_PROJECT
        or value.get("source_revision") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION
        or value.get("expected_source_revision") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION
        or value.get("source_revision_match") is not True
    ):
        fail("RenderEngine context-priority receipt source revision is not the reviewed revision")
    if value.get("changed_files") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES:
        fail("RenderEngine context-priority receipt changed source does not match the reviewed boundary")
    if value.get("design") != RENDERENGINE_CONTEXT_PRIORITY_DESIGN:
        fail("RenderEngine context-priority receipt design does not match the reviewed contract")
    expected_verification = {
        "source_sha256": {
            item["path"]: item["after_sha256"]
            for item in RENDERENGINE_CONTEXT_PRIORITY_SOURCE_FILES
        },
        "structural_checks": "passed",
        "runtime_verified": False,
    }
    if value.get("verification") != expected_verification:
        fail("RenderEngine context-priority receipt verification is not the reviewed result")
    if guest_fields.get("renderengine_context_priority_status") != value.get("status"):
        fail("guest provenance RenderEngine context-priority status does not match the receipt")
    if guest_fields.get("renderengine_context_priority_source_revision") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION:
        fail("guest provenance RenderEngine context-priority source revision does not match the receipt")
    if guest_fields.get("renderengine_context_priority_runtime_verified") != "false":
        fail("guest provenance RenderEngine context-priority runtime verification must be false")
    return value


def require_guest_provenance(
    product_out: Path,
    supplied: Path | None,
    google_input_sha256: str | None = None,
    aosp_only: bool = False,
) -> tuple[Path, dict[str, str], str]:
    path = named_guest_input(
        supplied or (product_out / GUEST_PROVENANCE_FILENAME),
        GUEST_PROVENANCE_FILENAME,
        "guest provenance",
    )
    fields = parse_key_value_file(path, "guest provenance")
    expected = {
        "status": "BUILT_NOT_BOOT_VERIFIED",
        "source_tag": AOSP_TAG,
        "manifest_commit": AOSP_MANIFEST_COMMIT,
        "goldfish_commit": AOSP_GOLDFISH_COMMIT,
        "product": PRODUCT_ID,
        "lunch": "meomeo_arm64 aosp_current userdebug",
        "play_integrity": "not verified",
    }
    for key, value in expected.items():
        if fields.get(key) != value:
            fail(f"guest provenance {key} must be {value!r}; got {fields.get(key)!r}")
    recorded_guest_path(fields.get("app_resources"), "app_resources", APP_RESOURCE_PROOF_FILENAME)
    required_hash(fields.get("app_resources_sha256"), "guest provenance app_resources_sha256")
    wallpaper_path_present = fields.get("wallpaper_resources") is not None
    wallpaper_hash_present = fields.get("wallpaper_resources_sha256") is not None
    if wallpaper_path_present != wallpaper_hash_present:
        fail(
            "guest provenance wallpaper_resources and "
            "wallpaper_resources_sha256 must be provided together"
        )
    if wallpaper_path_present:
        recorded_guest_path(
            fields.get("wallpaper_resources"),
            "wallpaper_resources",
            WALLPAPER_RESOURCE_PROOF_FILENAME,
        )
        required_hash(
            fields.get("wallpaper_resources_sha256"),
            "guest provenance wallpaper_resources_sha256",
        )
    recorded_guest_path(
        fields.get("safety_center_patch_report_export"),
        "safety_center_patch_report_export",
        SAFETY_CENTER_PATCH_RECEIPT_FILENAME,
    )
    required_hash(
        fields.get("safety_center_patch_report_export_sha256"),
        "guest provenance safety_center_patch_report_export_sha256",
    )
    quickstep_fields = (
        "quickstep_navigation_patch_script",
        "quickstep_navigation_patch_script_sha256",
        "quickstep_navigation_patch",
        "quickstep_navigation_patch_sha256",
        "quickstep_navigation_patch_report",
        "quickstep_navigation_patch_report_sha256",
        "quickstep_navigation_patch_report_export",
        "quickstep_navigation_patch_report_export_sha256",
    )
    quickstep_present = [fields.get(field) is not None for field in quickstep_fields]
    if any(quickstep_present) and not all(quickstep_present):
        fail(
            "guest provenance Quickstep navigation patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(quickstep_present):
        recorded_guest_path(
            fields.get("quickstep_navigation_patch_script"),
            "quickstep_navigation_patch_script",
            QUICKSTEP_NAVIGATION_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("quickstep_navigation_patch_script_sha256"),
            "guest provenance quickstep_navigation_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_navigation_patch"),
            "quickstep_navigation_patch",
            QUICKSTEP_NAVIGATION_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("quickstep_navigation_patch_sha256"),
            "guest provenance quickstep_navigation_patch_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_navigation_patch_report"),
            "quickstep_navigation_patch_report",
            QUICKSTEP_NAVIGATION_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("quickstep_navigation_patch_report_sha256"),
            "guest provenance quickstep_navigation_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_navigation_patch_report_export"),
            "quickstep_navigation_patch_report_export",
            QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("quickstep_navigation_patch_report_export_sha256"),
            "guest provenance quickstep_navigation_patch_report_export_sha256",
        )
    quickstep_modern_recents_fields = (
        "quickstep_modern_recents_patch_script",
        "quickstep_modern_recents_patch_script_sha256",
        "quickstep_modern_recents_patch",
        "quickstep_modern_recents_patch_sha256",
        "quickstep_modern_recents_v12_legacy_patch",
        "quickstep_modern_recents_v12_legacy_patch_sha256",
        "quickstep_modern_recents_patch_status",
        "quickstep_modern_recents_source_revision",
        "quickstep_modern_recents_patch_report",
        "quickstep_modern_recents_patch_report_sha256",
        "quickstep_modern_recents_patch_report_export",
        "quickstep_modern_recents_patch_report_export_sha256",
        "quickstep_modern_recents_runtime_verified",
    )
    quickstep_modern_recents_present = [
        fields.get(field) is not None for field in quickstep_modern_recents_fields
    ]
    if any(quickstep_modern_recents_present) and not all(
        quickstep_modern_recents_present
    ):
        fail(
            "guest provenance Quickstep modern Recents patch fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(quickstep_modern_recents_present):
        recorded_guest_path(
            fields.get("quickstep_modern_recents_patch_script"),
            "quickstep_modern_recents_patch_script",
            Path(QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_modern_recents_patch_script_sha256"),
            "guest provenance quickstep_modern_recents_patch_script_sha256",
        ) != QUICKSTEP_MODERN_RECENTS_PATCH_SCRIPT_SHA256:
            fail(
                "guest provenance Quickstep modern Recents helper hash does not "
                "match the reviewed helper"
            )
        recorded_guest_path(
            fields.get("quickstep_modern_recents_patch"),
            "quickstep_modern_recents_patch",
            Path(QUICKSTEP_MODERN_RECENTS_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_modern_recents_patch_sha256"),
            "guest provenance quickstep_modern_recents_patch_sha256",
        ) != QUICKSTEP_MODERN_RECENTS_PATCH_SHA256:
            fail(
                "guest provenance Quickstep modern Recents patch hash does not "
                "match the reviewed patch"
            )
        recorded_guest_path(
            fields.get("quickstep_modern_recents_v12_legacy_patch"),
            "quickstep_modern_recents_v12_legacy_patch",
            Path(QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_modern_recents_v12_legacy_patch_sha256"),
            "guest provenance quickstep_modern_recents_v12_legacy_patch_sha256",
        ) != QUICKSTEP_MODERN_RECENTS_V12_LEGACY_PATCH_SHA256:
            fail(
                "guest provenance Quickstep modern Recents V12 legacy patch hash "
                "does not match the reviewed legacy patch"
            )
        if fields.get("quickstep_modern_recents_patch_status") not in {
            "applied",
            "already_applied",
            "migrated_from_v12",
        }:
            fail(
                "guest provenance quickstep_modern_recents_patch_status must be "
                "applied, already_applied, or migrated_from_v12"
            )
        if (
            fields.get("quickstep_modern_recents_source_revision")
            != QUICKSTEP_MODERN_RECENTS_SOURCE_PROJECT_REVISION
        ):
            fail(
                "guest provenance quickstep_modern_recents_source_revision does "
                "not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("quickstep_modern_recents_patch_report"),
            "quickstep_modern_recents_patch_report",
            Path(QUICKSTEP_MODERN_RECENTS_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("quickstep_modern_recents_patch_report_sha256"),
            "guest provenance quickstep_modern_recents_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_modern_recents_patch_report_export"),
            "quickstep_modern_recents_patch_report_export",
            QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("quickstep_modern_recents_patch_report_export_sha256"),
            "guest provenance quickstep_modern_recents_patch_report_export_sha256",
        )
        if fields.get("quickstep_modern_recents_runtime_verified") != "false":
            fail(
                "guest provenance quickstep_modern_recents_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    quickstep_landscape_recents_balance_fields = (
        "quickstep_landscape_recents_balance_patch_script",
        "quickstep_landscape_recents_balance_patch_script_sha256",
        "quickstep_landscape_recents_balance_patch",
        "quickstep_landscape_recents_balance_patch_sha256",
        "quickstep_landscape_recents_balance_provenance",
        "quickstep_landscape_recents_balance_provenance_sha256",
        "quickstep_landscape_recents_balance_patch_status",
        "quickstep_landscape_recents_balance_source",
        "quickstep_landscape_recents_balance_source_sha256",
        "quickstep_landscape_recents_balance_source_before_sha256",
        "quickstep_landscape_recents_balance_source_after_sha256",
        "quickstep_landscape_recents_balance_task_view_source",
        "quickstep_landscape_recents_balance_task_view_source_sha256",
        "quickstep_landscape_recents_balance_task_view_source_before_sha256",
        "quickstep_landscape_recents_balance_task_view_source_after_sha256",
        "quickstep_landscape_recents_balance_patch_report",
        "quickstep_landscape_recents_balance_patch_report_sha256",
        "quickstep_landscape_recents_balance_patch_report_export",
        "quickstep_landscape_recents_balance_patch_report_export_sha256",
        "quickstep_landscape_recents_balance_runtime_verified",
    )
    quickstep_landscape_recents_balance_present = [
        fields.get(field) is not None
        for field in quickstep_landscape_recents_balance_fields
    ]
    if any(quickstep_landscape_recents_balance_present) and not all(
        quickstep_landscape_recents_balance_present
    ):
        fail(
            "guest provenance Quickstep landscape Recents balance fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(quickstep_landscape_recents_balance_present):
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_patch_script"),
            "quickstep_landscape_recents_balance_patch_script",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_patch_script_sha256"),
            "guest provenance quickstep_landscape_recents_balance_patch_script_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SCRIPT_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance helper hash does "
                "not match the reviewed helper"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_patch"),
            "quickstep_landscape_recents_balance_patch",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_patch_sha256"),
            "guest provenance quickstep_landscape_recents_balance_patch_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance patch hash does "
                "not match the reviewed patch"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_provenance"),
            "quickstep_landscape_recents_balance_provenance",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_provenance_sha256"),
            "guest provenance quickstep_landscape_recents_balance_provenance_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PROVENANCE_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance provenance hash "
                "does not match the reviewed record"
            )
        if fields.get("quickstep_landscape_recents_balance_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance quickstep_landscape_recents_balance_patch_status must "
                "be applied or already_applied"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_source"),
            "quickstep_landscape_recents_balance_source",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_source_sha256"),
            "guest provenance quickstep_landscape_recents_balance_source_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance source hash does "
                "not match the reviewed postimage"
            )
        if fields.get("quickstep_landscape_recents_balance_source_before_sha256") not in {
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_PREIMAGE_SHA256,
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256,
        }:
            fail(
                "guest provenance Quickstep landscape Recents balance source preimage "
                "is not a reviewed state"
            )
        if fields.get("quickstep_landscape_recents_balance_source_after_sha256") != (
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_POSTIMAGE_SHA256
        ):
            fail(
                "guest provenance Quickstep landscape Recents balance source postimage "
                "does not match the reviewed source"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_task_view_source"),
            "quickstep_landscape_recents_balance_task_view_source",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_task_view_source_sha256"),
            "guest provenance quickstep_landscape_recents_balance_task_view_source_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance TaskView source hash "
                "does not match the reviewed postimage"
            )
        if fields.get("quickstep_landscape_recents_balance_task_view_source_before_sha256") not in {
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_PREIMAGE_SHA256,
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256,
        }:
            fail(
                "guest provenance Quickstep landscape Recents balance TaskView source "
                "preimage is not a reviewed state"
            )
        if fields.get("quickstep_landscape_recents_balance_task_view_source_after_sha256") != (
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_TASK_VIEW_SOURCE_POSTIMAGE_SHA256
        ):
            fail(
                "guest provenance Quickstep landscape Recents balance TaskView source "
                "postimage does not match the reviewed source"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_clear_all_source"),
            "quickstep_landscape_recents_balance_clear_all_source",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_landscape_recents_balance_clear_all_source_sha256"),
            "guest provenance quickstep_landscape_recents_balance_clear_all_source_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256:
            fail(
                "guest provenance Quickstep landscape Recents balance ClearAllButton source hash "
                "does not match the reviewed postimage"
            )
        if fields.get("quickstep_landscape_recents_balance_clear_all_source_before_sha256") not in {
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_PREIMAGE_SHA256,
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256,
        }:
            fail(
                "guest provenance Quickstep landscape Recents balance ClearAllButton source "
                "preimage is not a reviewed state"
            )
        if fields.get("quickstep_landscape_recents_balance_clear_all_source_after_sha256") != (
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_CLEAR_ALL_SOURCE_POSTIMAGE_SHA256
        ):
            fail(
                "guest provenance Quickstep landscape Recents balance ClearAllButton source "
                "postimage does not match the reviewed source"
            )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_patch_report"),
            "quickstep_landscape_recents_balance_patch_report",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("quickstep_landscape_recents_balance_patch_report_sha256"),
            "guest provenance quickstep_landscape_recents_balance_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_balance_patch_report_export"),
            "quickstep_landscape_recents_balance_patch_report_export",
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("quickstep_landscape_recents_balance_patch_report_export_sha256"),
            "guest provenance quickstep_landscape_recents_balance_patch_report_export_sha256",
        )
        if fields.get("quickstep_landscape_recents_balance_runtime_verified") != "false":
            fail(
                "guest provenance quickstep_landscape_recents_balance_runtime_verified "
                "must be false for the not-boot-verified guest export"
            )
    quickstep_landscape_recents_diagnostics_fields = (
        "quickstep_landscape_recents_diagnostics_patch_script",
        "quickstep_landscape_recents_diagnostics_patch_script_sha256",
        "quickstep_landscape_recents_diagnostics_patch",
        "quickstep_landscape_recents_diagnostics_patch_sha256",
        "quickstep_landscape_recents_diagnostics_provenance",
        "quickstep_landscape_recents_diagnostics_provenance_sha256",
        "quickstep_landscape_recents_diagnostics_patch_status",
        "quickstep_landscape_recents_diagnostics_source_before_sha256",
        "quickstep_landscape_recents_diagnostics_source_after_sha256",
        "quickstep_landscape_recents_diagnostics_recents_source",
        "quickstep_landscape_recents_diagnostics_recents_source_sha256",
        "quickstep_landscape_recents_diagnostics_touch_service_source",
        "quickstep_landscape_recents_diagnostics_touch_service_source_sha256",
        "quickstep_landscape_recents_diagnostics_patch_report",
        "quickstep_landscape_recents_diagnostics_patch_report_sha256",
        "quickstep_landscape_recents_diagnostics_patch_report_export",
        "quickstep_landscape_recents_diagnostics_patch_report_export_sha256",
        "quickstep_landscape_recents_diagnostics_runtime_verified",
    )
    quickstep_landscape_recents_diagnostics_present = [
        fields.get(field) is not None
        for field in quickstep_landscape_recents_diagnostics_fields
    ]
    if any(quickstep_landscape_recents_diagnostics_present) and not all(
        quickstep_landscape_recents_diagnostics_present
    ):
        fail(
            "guest provenance Quickstep landscape Recents diagnostics fields must "
            "be provided as one complete path-and-digest set"
        )
    if all(quickstep_landscape_recents_diagnostics_present):
        for field, relative in (
            (
                "quickstep_landscape_recents_diagnostics_patch_script",
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_RELATIVE,
            ),
            (
                "quickstep_landscape_recents_diagnostics_patch",
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RELATIVE,
            ),
            (
                "quickstep_landscape_recents_diagnostics_provenance",
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_RELATIVE,
            ),
            (
                "quickstep_landscape_recents_diagnostics_recents_source",
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_RELATIVE,
            ),
            (
                "quickstep_landscape_recents_diagnostics_touch_service_source",
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_RELATIVE,
            ),
        ):
            recorded_guest_path(fields.get(field), field, Path(relative).name)
        for field in (
            "quickstep_landscape_recents_diagnostics_patch_script_sha256",
            "quickstep_landscape_recents_diagnostics_patch_sha256",
            "quickstep_landscape_recents_diagnostics_provenance_sha256",
            "quickstep_landscape_recents_diagnostics_recents_source_sha256",
            "quickstep_landscape_recents_diagnostics_touch_service_source_sha256",
            "quickstep_landscape_recents_diagnostics_patch_report_sha256",
            "quickstep_landscape_recents_diagnostics_patch_report_export_sha256",
        ):
            required_hash(fields.get(field), f"guest provenance {field}")
        if required_hash(
            fields.get("quickstep_landscape_recents_diagnostics_patch_script_sha256"),
            "guest provenance quickstep_landscape_recents_diagnostics_patch_script_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SCRIPT_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics helper hash does not match the reviewed helper")
        if required_hash(
            fields.get("quickstep_landscape_recents_diagnostics_patch_sha256"),
            "guest provenance quickstep_landscape_recents_diagnostics_patch_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics patch hash does not match the reviewed patch")
        if required_hash(
            fields.get("quickstep_landscape_recents_diagnostics_provenance_sha256"),
            "guest provenance quickstep_landscape_recents_diagnostics_provenance_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PROVENANCE_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics provenance hash does not match the reviewed record")
        if fields.get("quickstep_landscape_recents_diagnostics_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail("guest provenance quickstep_landscape_recents_diagnostics_patch_status must be applied or already_applied")
        if required_hash(
            fields.get("quickstep_landscape_recents_diagnostics_recents_source_sha256"),
            "guest provenance quickstep_landscape_recents_diagnostics_recents_source_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics Recents source does not match the reviewed postimage")
        if required_hash(
            fields.get("quickstep_landscape_recents_diagnostics_touch_service_source_sha256"),
            "guest provenance quickstep_landscape_recents_diagnostics_touch_service_source_sha256",
        ) != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_TIS_SOURCE_POSTIMAGE_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics TouchInteractionService source does not match the reviewed postimage")
        if fields.get("quickstep_landscape_recents_diagnostics_source_before_sha256") not in {
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_PREIMAGE_SHA256,
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256,
        }:
            fail("guest provenance Quickstep landscape Recents diagnostics source preimage is not a reviewed state")
        if fields.get("quickstep_landscape_recents_diagnostics_source_after_sha256") != QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_RECENTS_SOURCE_POSTIMAGE_SHA256:
            fail("guest provenance Quickstep landscape Recents diagnostics source postimage does not match the reviewed source")
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_diagnostics_patch_report"),
            "quickstep_landscape_recents_diagnostics_patch_report",
            Path(QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_REPORT_RELATIVE).name,
        )
        recorded_guest_path(
            fields.get("quickstep_landscape_recents_diagnostics_patch_report_export"),
            "quickstep_landscape_recents_diagnostics_patch_report_export",
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME,
        )
        if fields.get("quickstep_landscape_recents_diagnostics_runtime_verified") != "false":
            fail("guest provenance quickstep_landscape_recents_diagnostics_runtime_verified must be false for the not-boot-verified guest export")
    quickstep_config_preload_readiness_fields = (
        "quickstep_config_preload_readiness_patch_script",
        "quickstep_config_preload_readiness_patch_script_sha256",
        "quickstep_config_preload_readiness_patch",
        "quickstep_config_preload_readiness_patch_sha256",
        "quickstep_config_preload_readiness_provenance",
        "quickstep_config_preload_readiness_provenance_sha256",
        "quickstep_config_preload_readiness_patch_status",
        "quickstep_config_preload_readiness_source_revision",
        "quickstep_config_preload_readiness_patch_report",
        "quickstep_config_preload_readiness_patch_report_sha256",
        "quickstep_config_preload_readiness_patch_report_export",
        "quickstep_config_preload_readiness_patch_report_export_sha256",
        "quickstep_config_preload_readiness_runtime_verified",
    )
    quickstep_config_preload_readiness_present = [
        fields.get(field) is not None
        for field in quickstep_config_preload_readiness_fields
    ]
    if any(quickstep_config_preload_readiness_present) and not all(
        quickstep_config_preload_readiness_present
    ):
        fail(
            "guest provenance Quickstep config preload readiness patch fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(quickstep_config_preload_readiness_present):
        recorded_guest_path(
            fields.get("quickstep_config_preload_readiness_patch_script"),
            "quickstep_config_preload_readiness_patch_script",
            Path(QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_config_preload_readiness_patch_script_sha256"),
            "guest provenance quickstep_config_preload_readiness_patch_script_sha256",
        ) != QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SCRIPT_SHA256:
            fail(
                "guest provenance Quickstep config preload readiness helper hash does not "
                "match the reviewed helper"
            )
        recorded_guest_path(
            fields.get("quickstep_config_preload_readiness_patch"),
            "quickstep_config_preload_readiness_patch",
            Path(QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_config_preload_readiness_patch_sha256"),
            "guest provenance quickstep_config_preload_readiness_patch_sha256",
        ) != QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_SHA256:
            fail(
                "guest provenance Quickstep config preload readiness patch hash does not "
                "match the reviewed patch"
            )
        recorded_guest_path(
            fields.get("quickstep_config_preload_readiness_provenance"),
            "quickstep_config_preload_readiness_provenance",
            Path(QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("quickstep_config_preload_readiness_provenance_sha256"),
            "guest provenance quickstep_config_preload_readiness_provenance_sha256",
        ) != QUICKSTEP_CONFIG_PRELOAD_READINESS_PROVENANCE_SHA256:
            fail(
                "guest provenance Quickstep config preload readiness provenance hash does "
                "not match the reviewed record"
            )
        if fields.get("quickstep_config_preload_readiness_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance quickstep_config_preload_readiness_patch_status must be "
                "applied or already_applied"
            )
        if fields.get("quickstep_config_preload_readiness_source_revision") != (
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_PROJECT_REVISION
        ):
            fail(
                "guest provenance quickstep_config_preload_readiness_source_revision does "
                "not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("quickstep_config_preload_readiness_patch_report"),
            "quickstep_config_preload_readiness_patch_report",
            Path(QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("quickstep_config_preload_readiness_patch_report_sha256"),
            "guest provenance quickstep_config_preload_readiness_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("quickstep_config_preload_readiness_patch_report_export"),
            "quickstep_config_preload_readiness_patch_report_export",
            QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("quickstep_config_preload_readiness_patch_report_export_sha256"),
            "guest provenance quickstep_config_preload_readiness_patch_report_export_sha256",
        )
        if fields.get("quickstep_config_preload_readiness_runtime_verified") != "false":
            fail(
                "guest provenance quickstep_config_preload_readiness_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    systemui_fields = (
        "systemui_compact_qs_patch_script",
        "systemui_compact_qs_patch_script_sha256",
        "systemui_compact_qs_patch",
        "systemui_compact_qs_patch_sha256",
        "systemui_compact_qs_patch_status",
        "systemui_compact_qs_source_revision",
        "systemui_compact_qs_patch_report",
        "systemui_compact_qs_patch_report_sha256",
        "systemui_compact_qs_patch_report_export",
        "systemui_compact_qs_patch_report_export_sha256",
        "systemui_compact_qs_runtime_verified",
    )
    systemui_present = [fields.get(field) is not None for field in systemui_fields]
    if any(systemui_present) and not all(systemui_present):
        fail(
            "guest provenance SystemUI compact QS patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(systemui_present):
        recorded_guest_path(
            fields.get("systemui_compact_qs_patch_script"),
            "systemui_compact_qs_patch_script",
            SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_qs_patch_script_sha256"),
            "guest provenance systemui_compact_qs_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_qs_patch"),
            "systemui_compact_qs_patch",
            SYSTEMUI_COMPACT_QS_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_qs_patch_sha256"),
            "guest provenance systemui_compact_qs_patch_sha256",
        )
        if fields.get("systemui_compact_qs_patch_status") not in {"applied", "already_applied"}:
            fail(
                "guest provenance systemui_compact_qs_patch_status must be applied "
                "or already_applied"
            )
        if fields.get("systemui_compact_qs_source_revision") != SYSTEMUI_COMPACT_QS_SOURCE_PROJECT_REVISION:
            fail(
                "guest provenance systemui_compact_qs_source_revision does not match "
                "the reviewed SystemUI revision"
            )
        recorded_guest_path(
            fields.get("systemui_compact_qs_patch_report"),
            "systemui_compact_qs_patch_report",
            SYSTEMUI_COMPACT_QS_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_qs_patch_report_sha256"),
            "guest provenance systemui_compact_qs_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_qs_patch_report_export"),
            "systemui_compact_qs_patch_report_export",
            SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_compact_qs_patch_report_export_sha256"),
            "guest provenance systemui_compact_qs_patch_report_export_sha256",
        )
        if fields.get("systemui_compact_qs_runtime_verified") != "false":
            fail(
                "guest provenance systemui_compact_qs_runtime_verified must be false "
                "for the not-boot-verified guest export"
            )
    compact_qs_provenance_fields = (
        "systemui_compact_qs_provenance",
        "systemui_compact_qs_provenance_sha256",
    )
    compact_qs_provenance_present = [
        fields.get(field) is not None for field in compact_qs_provenance_fields
    ]
    if any(compact_qs_provenance_present) and not all(compact_qs_provenance_present):
        fail(
            "guest provenance SystemUI compact QS provenance fields must be provided "
            "together"
        )
    if all(compact_qs_provenance_present):
        recorded_guest_path(
            fields.get("systemui_compact_qs_provenance"),
            "systemui_compact_qs_provenance",
            Path(SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_compact_qs_provenance_sha256"),
            "guest provenance systemui_compact_qs_provenance_sha256",
        ) != SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256:
            fail(
                "guest provenance SystemUI compact QS provenance hash does not "
                "match the reviewed record"
            )
    battery_fields = (
        "systemui_statusbar_battery_patch_script",
        "systemui_statusbar_battery_patch_script_sha256",
        "systemui_statusbar_battery_patch",
        "systemui_statusbar_battery_patch_sha256",
        "systemui_statusbar_battery_patch_status",
        "systemui_statusbar_battery_source_revision",
        "systemui_statusbar_battery_patch_report",
        "systemui_statusbar_battery_patch_report_sha256",
        "systemui_statusbar_battery_patch_report_export",
        "systemui_statusbar_battery_patch_report_export_sha256",
        "systemui_statusbar_battery_runtime_verified",
    )
    battery_present = [fields.get(field) is not None for field in battery_fields]
    if any(battery_present) and not all(battery_present):
        fail(
            "guest provenance SystemUI status-bar battery patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(battery_present):
        recorded_guest_path(
            fields.get("systemui_statusbar_battery_patch_script"),
            "systemui_statusbar_battery_patch_script",
            SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_statusbar_battery_patch_script_sha256"),
            "guest provenance systemui_statusbar_battery_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_statusbar_battery_patch"),
            "systemui_statusbar_battery_patch",
            SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_statusbar_battery_patch_sha256"),
            "guest provenance systemui_statusbar_battery_patch_sha256",
        )
        if fields.get("systemui_statusbar_battery_patch_status") not in {"applied", "already_applied"}:
            fail("guest provenance systemui_statusbar_battery_patch_status must be applied or already_applied")
        if fields.get("systemui_statusbar_battery_source_revision") != SYSTEMUI_STATUSBAR_BATTERY_SOURCE_PROJECT_REVISION:
            fail("guest provenance systemui_statusbar_battery_source_revision does not match the reviewed revision")
        recorded_guest_path(
            fields.get("systemui_statusbar_battery_patch_report"),
            "systemui_statusbar_battery_patch_report",
            SYSTEMUI_STATUSBAR_BATTERY_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_statusbar_battery_patch_report_sha256"),
            "guest provenance systemui_statusbar_battery_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_statusbar_battery_patch_report_export"),
            "systemui_statusbar_battery_patch_report_export",
            SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_statusbar_battery_patch_report_export_sha256"),
            "guest provenance systemui_statusbar_battery_patch_report_export_sha256",
        )
        if fields.get("systemui_statusbar_battery_runtime_verified") != "false":
            fail("guest provenance systemui_statusbar_battery_runtime_verified must be false for the not-boot-verified guest export")
    width_fields = (
        "systemui_compact_notification_width_patch_script",
        "systemui_compact_notification_width_patch_script_sha256",
        "systemui_compact_notification_width_patch",
        "systemui_compact_notification_width_patch_sha256",
        "systemui_compact_notification_width_patch_status",
        "systemui_compact_notification_width_source_revision",
        "systemui_compact_notification_width_patch_report",
        "systemui_compact_notification_width_patch_report_sha256",
        "systemui_compact_notification_width_patch_report_export",
        "systemui_compact_notification_width_patch_report_export_sha256",
        "systemui_compact_notification_width_runtime_verified",
    )
    width_present = [fields.get(field) is not None for field in width_fields]
    if any(width_present) and not all(width_present):
        fail(
            "guest provenance SystemUI compact notification-width patch fields must "
            "be provided as one complete path-and-digest set"
        )
    if all(width_present):
        recorded_guest_path(
            fields.get("systemui_compact_notification_width_patch_script"),
            "systemui_compact_notification_width_patch_script",
            SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_width_patch_script_sha256"),
            "guest provenance systemui_compact_notification_width_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_notification_width_patch"),
            "systemui_compact_notification_width_patch",
            SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_width_patch_sha256"),
            "guest provenance systemui_compact_notification_width_patch_sha256",
        )
        if fields.get("systemui_compact_notification_width_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance systemui_compact_notification_width_patch_status "
                "must be applied or already_applied"
            )
        if fields.get("systemui_compact_notification_width_source_revision") != SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_PROJECT_REVISION:
            fail(
                "guest provenance systemui_compact_notification_width_source_revision "
                "does not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("systemui_compact_notification_width_patch_report"),
            "systemui_compact_notification_width_patch_report",
            SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_width_patch_report_sha256"),
            "guest provenance systemui_compact_notification_width_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_notification_width_patch_report_export"),
            "systemui_compact_notification_width_patch_report_export",
            SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_compact_notification_width_patch_report_export_sha256"),
            "guest provenance systemui_compact_notification_width_patch_report_export_sha256",
        )
        if fields.get("systemui_compact_notification_width_runtime_verified") != "false":
            fail(
                "guest provenance systemui_compact_notification_width_runtime_verified "
                "must be false for the not-boot-verified guest export"
            )
    finite_qs_expansion_fields = (
        "systemui_finite_qs_expansion_patch_script",
        "systemui_finite_qs_expansion_patch_script_sha256",
        "systemui_finite_qs_expansion_patch",
        "systemui_finite_qs_expansion_patch_sha256",
        "systemui_finite_qs_expansion_provenance",
        "systemui_finite_qs_expansion_provenance_sha256",
        "systemui_finite_qs_expansion_patch_status",
        "systemui_finite_qs_expansion_source_revision",
        "systemui_finite_qs_expansion_patch_report",
        "systemui_finite_qs_expansion_patch_report_sha256",
        "systemui_finite_qs_expansion_patch_report_export",
        "systemui_finite_qs_expansion_patch_report_export_sha256",
        "systemui_finite_qs_expansion_runtime_verified",
    )
    finite_qs_expansion_present = [
        fields.get(field) is not None for field in finite_qs_expansion_fields
    ]
    if any(finite_qs_expansion_present) and not all(finite_qs_expansion_present):
        fail(
            "guest provenance SystemUI finite QS expansion patch fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(finite_qs_expansion_present):
        finite_qs_lineages = {
            "successor": {
                "patch": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SHA256,
                "helper": SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_SHA256,
                "provenance": SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_SHA256,
                "statuses": {
                    "applied",
                    "already_applied",
                    "migrated_legacy_after",
                    "migrated_v26_after",
                },
            },
            "v26_legacy": {
                "patch": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SHA256,
                "helper": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PATCH_SCRIPT_SHA256,
                "provenance": SYSTEMUI_FINITE_QS_EXPANSION_V26_LEGACY_PROVENANCE_SHA256,
                "statuses": {"applied", "already_applied", "migrated_legacy_after"},
            },
            "v25_legacy": {
                "patch": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SHA256,
                "helper": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PATCH_SCRIPT_SHA256,
                "provenance": SYSTEMUI_FINITE_QS_EXPANSION_LEGACY_PROVENANCE_SHA256,
                "statuses": {"applied", "already_applied"},
            },
        }
        observed_finite_tuple = (
            required_hash(
                fields.get("systemui_finite_qs_expansion_patch_sha256"),
                "guest provenance systemui_finite_qs_expansion_patch_sha256",
            ),
            required_hash(
                fields.get("systemui_finite_qs_expansion_patch_script_sha256"),
                "guest provenance systemui_finite_qs_expansion_patch_script_sha256",
            ),
            required_hash(
                fields.get("systemui_finite_qs_expansion_provenance_sha256"),
                "guest provenance systemui_finite_qs_expansion_provenance_sha256",
            ),
        )
        matching_finite_lineages = [
            (name, lineage)
            for name, lineage in finite_qs_lineages.items()
            if observed_finite_tuple
            == (lineage["patch"], lineage["helper"], lineage["provenance"])
        ]
        if len(matching_finite_lineages) != 1:
            fail(
                "guest provenance SystemUI finite QS expansion fields do not match "
                "one reviewed successor, immutable V26 predecessor, or immutable V25 legacy lineage"
            )
        _finite_lineage_name, finite_lineage = matching_finite_lineages[0]
        recorded_guest_path(
            fields.get("systemui_finite_qs_expansion_patch_script"),
            "systemui_finite_qs_expansion_patch_script",
            Path(SYSTEMUI_FINITE_QS_EXPANSION_PATCH_SCRIPT_RELATIVE).name,
        )
        if observed_finite_tuple[1] != finite_lineage["helper"]:
            fail(
                "guest provenance SystemUI finite QS expansion helper hash does not "
                "match one reviewed lineage"
            )
        recorded_guest_path(
            fields.get("systemui_finite_qs_expansion_patch"),
            "systemui_finite_qs_expansion_patch",
            Path(SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RELATIVE).name,
        )
        if observed_finite_tuple[0] != finite_lineage["patch"]:
            fail(
                "guest provenance SystemUI finite QS expansion patch hash does not "
                "match one reviewed lineage"
            )
        recorded_guest_path(
            fields.get("systemui_finite_qs_expansion_provenance"),
            "systemui_finite_qs_expansion_provenance",
            Path(SYSTEMUI_FINITE_QS_EXPANSION_PROVENANCE_RELATIVE).name,
        )
        if observed_finite_tuple[2] != finite_lineage["provenance"]:
            fail(
                "guest provenance SystemUI finite QS expansion provenance hash does "
                "not match one reviewed lineage"
            )
        if fields.get("systemui_finite_qs_expansion_patch_status") not in finite_lineage["statuses"]:
            fail(
                "guest provenance systemui_finite_qs_expansion_patch_status is not "
                "accepted for the reviewed lineage"
            )
        if (
            fields.get("systemui_finite_qs_expansion_source_revision")
            != SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_PROJECT_REVISION
        ):
            fail(
                "guest provenance systemui_finite_qs_expansion_source_revision does "
                "not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("systemui_finite_qs_expansion_patch_report"),
            "systemui_finite_qs_expansion_patch_report",
            Path(SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("systemui_finite_qs_expansion_patch_report_sha256"),
            "guest provenance systemui_finite_qs_expansion_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_finite_qs_expansion_patch_report_export"),
            "systemui_finite_qs_expansion_patch_report_export",
            SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_finite_qs_expansion_patch_report_export_sha256"),
            "guest provenance systemui_finite_qs_expansion_patch_report_export_sha256",
        )
        if fields.get("systemui_finite_qs_expansion_runtime_verified") != "false":
            fail(
                "guest provenance systemui_finite_qs_expansion_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    wms_boot_lock_fields = (
        "wms_boot_lock_patch_script",
        "wms_boot_lock_patch_script_sha256",
        "wms_boot_lock_patch",
        "wms_boot_lock_patch_sha256",
        "wms_boot_lock_provenance",
        "wms_boot_lock_provenance_sha256",
        "wms_boot_lock_patch_status",
        "wms_boot_lock_source_revision",
        "wms_boot_lock_source_file",
        "wms_boot_lock_source_blob_sha1",
        "wms_boot_lock_source_before_sha256",
        "wms_boot_lock_source_after_sha256",
        "wms_boot_lock_source_sha256",
        "wms_boot_lock_patch_report",
        "wms_boot_lock_patch_report_sha256",
        "wms_boot_lock_patch_report_export",
        "wms_boot_lock_patch_report_export_sha256",
        "wms_boot_lock_runtime_verified",
    )
    wms_boot_lock_present = [
        fields.get(field) is not None for field in wms_boot_lock_fields
    ]
    if any(wms_boot_lock_present) and not all(wms_boot_lock_present):
        fail(
            "guest provenance WMS boot-lock patch fields must be provided as one "
            "complete path-and-digest/source contract set"
        )
    if all(wms_boot_lock_present):
        for field, expected_basename in (
            ("wms_boot_lock_patch_script", Path(WMS_BOOT_LOCK_PATCH_SCRIPT_RELATIVE).name),
            ("wms_boot_lock_patch", Path(WMS_BOOT_LOCK_PATCH_RELATIVE).name),
            ("wms_boot_lock_provenance", Path(WMS_BOOT_LOCK_PROVENANCE_RELATIVE).name),
            ("wms_boot_lock_patch_report", Path(WMS_BOOT_LOCK_PATCH_REPORT_RELATIVE).name),
            ("wms_boot_lock_patch_report_export", WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME),
            ("wms_boot_lock_source_file", Path(WMS_BOOT_LOCK_SOURCE_FILE).name),
        ):
            recorded_guest_path(fields.get(field), field, expected_basename)
        if required_hash(
            fields.get("wms_boot_lock_patch_script_sha256"),
            "guest provenance wms_boot_lock_patch_script_sha256",
        ) != WMS_BOOT_LOCK_PATCH_SCRIPT_SHA256:
            fail("guest provenance WMS boot-lock helper hash does not match the reviewed helper")
        if required_hash(
            fields.get("wms_boot_lock_patch_sha256"),
            "guest provenance wms_boot_lock_patch_sha256",
        ) != WMS_BOOT_LOCK_PATCH_SHA256:
            fail("guest provenance WMS boot-lock patch hash does not match the reviewed patch")
        if required_hash(
            fields.get("wms_boot_lock_provenance_sha256"),
            "guest provenance wms_boot_lock_provenance_sha256",
        ) != WMS_BOOT_LOCK_PROVENANCE_SHA256:
            fail("guest provenance WMS boot-lock provenance hash does not match the reviewed record")
        if fields.get("wms_boot_lock_patch_status") not in {"applied", "already_applied"}:
            fail("guest provenance wms_boot_lock_patch_status must be applied or already_applied")
        if fields.get("wms_boot_lock_source_revision") != WMS_BOOT_LOCK_SOURCE_PROJECT_REVISION:
            fail("guest provenance wms_boot_lock_source_revision does not match the reviewed revision")
        if fields.get("wms_boot_lock_source_blob_sha1") != WMS_BOOT_LOCK_SOURCE_BLOB_SHA1:
            fail("guest provenance wms_boot_lock_source_blob_sha1 does not match the reviewed source")
        if fields.get("wms_boot_lock_source_before_sha256") != WMS_BOOT_LOCK_SOURCE_BEFORE_SHA256:
            fail("guest provenance wms_boot_lock_source_before_sha256 does not match the reviewed source")
        if fields.get("wms_boot_lock_source_after_sha256") != WMS_BOOT_LOCK_SOURCE_AFTER_SHA256:
            fail("guest provenance wms_boot_lock_source_after_sha256 does not match the reviewed source")
        if required_hash(
            fields.get("wms_boot_lock_source_sha256"),
            "guest provenance wms_boot_lock_source_sha256",
        ) != WMS_BOOT_LOCK_SOURCE_AFTER_SHA256:
            fail("guest provenance wms_boot_lock_source_sha256 does not match the patched WMS postimage")
        required_hash(
            fields.get("wms_boot_lock_patch_report_sha256"),
            "guest provenance wms_boot_lock_patch_report_sha256",
        )
        required_hash(
            fields.get("wms_boot_lock_patch_report_export_sha256"),
            "guest provenance wms_boot_lock_patch_report_export_sha256",
        )
        if fields.get("wms_boot_lock_runtime_verified") != "false":
            fail("guest provenance wms_boot_lock_runtime_verified must be false")
    scroll_fields = (
        "systemui_compact_notification_scroll_patch_script",
        "systemui_compact_notification_scroll_patch_script_sha256",
        "systemui_compact_notification_scroll_patch",
        "systemui_compact_notification_scroll_patch_sha256",
        "systemui_compact_notification_scroll_patch_status",
        "systemui_compact_notification_scroll_source_revision",
        "systemui_compact_notification_scroll_patch_report",
        "systemui_compact_notification_scroll_patch_report_sha256",
        "systemui_compact_notification_scroll_patch_report_export",
        "systemui_compact_notification_scroll_patch_report_export_sha256",
        "systemui_compact_notification_scroll_runtime_verified",
    )
    scroll_present = [fields.get(field) is not None for field in scroll_fields]
    if any(scroll_present) and not all(scroll_present):
        fail(
            "guest provenance SystemUI compact notification-scroll patch fields must "
            "be provided as one complete path-and-digest set"
        )
    if all(scroll_present):
        recorded_guest_path(
            fields.get("systemui_compact_notification_scroll_patch_script"),
            "systemui_compact_notification_scroll_patch_script",
            SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_scroll_patch_script_sha256"),
            "guest provenance systemui_compact_notification_scroll_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_notification_scroll_patch"),
            "systemui_compact_notification_scroll_patch",
            SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_scroll_patch_sha256"),
            "guest provenance systemui_compact_notification_scroll_patch_sha256",
        )
        if fields.get("systemui_compact_notification_scroll_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance systemui_compact_notification_scroll_patch_status "
                "must be applied or already_applied"
            )
        if fields.get("systemui_compact_notification_scroll_source_revision") != SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_PROJECT_REVISION:
            fail(
                "guest provenance systemui_compact_notification_scroll_source_revision "
                "does not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("systemui_compact_notification_scroll_patch_report"),
            "systemui_compact_notification_scroll_patch_report",
            SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("systemui_compact_notification_scroll_patch_report_sha256"),
            "guest provenance systemui_compact_notification_scroll_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_notification_scroll_patch_report_export"),
            "systemui_compact_notification_scroll_patch_report_export",
            SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_compact_notification_scroll_patch_report_export_sha256"),
            "guest provenance systemui_compact_notification_scroll_patch_report_export_sha256",
        )
        if fields.get("systemui_compact_notification_scroll_runtime_verified") != "false":
            fail(
                "guest provenance systemui_compact_notification_scroll_runtime_verified "
                "must be false for the not-boot-verified guest export"
            )
    continuous_corners_fields = (
        "systemui_continuous_corners_patch_script",
        "systemui_continuous_corners_patch_script_sha256",
        "systemui_continuous_corners_patch",
        "systemui_continuous_corners_patch_sha256",
        "systemui_continuous_corners_provenance",
        "systemui_continuous_corners_provenance_sha256",
        "systemui_continuous_corners_patch_status",
        "systemui_continuous_corners_source_revision",
        "systemui_continuous_corners_patch_report",
        "systemui_continuous_corners_patch_report_sha256",
        "systemui_continuous_corners_patch_report_export",
        "systemui_continuous_corners_patch_report_export_sha256",
        "systemui_continuous_corners_runtime_verified",
    )
    continuous_corners_present = [
        fields.get(field) is not None for field in continuous_corners_fields
    ]
    if any(continuous_corners_present) and not all(continuous_corners_present):
        fail(
            "guest provenance SystemUI continuous-corners patch fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(continuous_corners_present):
        recorded_guest_path(
            fields.get("systemui_continuous_corners_patch_script"),
            "systemui_continuous_corners_patch_script",
            Path(SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_continuous_corners_patch_script_sha256"),
            "guest provenance systemui_continuous_corners_patch_script_sha256",
        ) != SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256:
            fail(
                "guest provenance SystemUI continuous-corners helper hash does not "
                "match the reviewed helper"
            )
        recorded_guest_path(
            fields.get("systemui_continuous_corners_patch"),
            "systemui_continuous_corners_patch",
            Path(SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_continuous_corners_patch_sha256"),
            "guest provenance systemui_continuous_corners_patch_sha256",
        ) != SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256:
            fail(
                "guest provenance SystemUI continuous-corners patch hash does not "
                "match the reviewed patch"
            )
        recorded_guest_path(
            fields.get("systemui_continuous_corners_provenance"),
            "systemui_continuous_corners_provenance",
            Path(SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_continuous_corners_provenance_sha256"),
            "guest provenance systemui_continuous_corners_provenance_sha256",
        ) != SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256:
            fail(
                "guest provenance SystemUI continuous-corners provenance hash does "
                "not match the reviewed record"
            )
        if fields.get("systemui_continuous_corners_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance systemui_continuous_corners_patch_status must be "
                "applied or already_applied"
            )
        if fields.get("systemui_continuous_corners_source_revision") != SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION:
            fail(
                "guest provenance systemui_continuous_corners_source_revision does "
                "not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("systemui_continuous_corners_patch_report"),
            "systemui_continuous_corners_patch_report",
            Path(SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("systemui_continuous_corners_patch_report_sha256"),
            "guest provenance systemui_continuous_corners_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_continuous_corners_patch_report_export"),
            "systemui_continuous_corners_patch_report_export",
            SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_continuous_corners_patch_report_export_sha256"),
            "guest provenance systemui_continuous_corners_patch_report_export_sha256",
        )
        if fields.get("systemui_continuous_corners_runtime_verified") != "false":
            fail(
                "guest provenance systemui_continuous_corners_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    compact_qs_footer_fields = (
        "systemui_compact_qs_footer_patch_script",
        "systemui_compact_qs_footer_patch_script_sha256",
        "systemui_compact_qs_footer_patch",
        "systemui_compact_qs_footer_patch_sha256",
        "systemui_compact_qs_footer_provenance",
        "systemui_compact_qs_footer_provenance_sha256",
        "systemui_compact_qs_footer_validator",
        "systemui_compact_qs_footer_validator_sha256",
        "systemui_compact_qs_footer_patch_status",
        "systemui_compact_qs_footer_source_revision",
        "systemui_compact_qs_footer_patch_report",
        "systemui_compact_qs_footer_patch_report_sha256",
        "systemui_compact_qs_footer_patch_report_export",
        "systemui_compact_qs_footer_patch_report_export_sha256",
        "systemui_compact_qs_footer_runtime_verified",
    )
    compact_qs_footer_present = [
        fields.get(field) is not None for field in compact_qs_footer_fields
    ]
    if any(compact_qs_footer_present) and not all(compact_qs_footer_present):
        fail(
            "guest provenance SystemUI compact QS footer patch fields must be "
            "provided as one complete path-and-digest set"
        )
    if all(compact_qs_footer_present):
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_patch_script"),
            "systemui_compact_qs_footer_patch_script",
            Path(SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_compact_qs_footer_patch_script_sha256"),
            "guest provenance systemui_compact_qs_footer_patch_script_sha256",
        ) != SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256:
            fail(
                "guest provenance SystemUI compact QS footer helper hash does not "
                "match the reviewed helper"
            )
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_patch"),
            "systemui_compact_qs_footer_patch",
            Path(SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_compact_qs_footer_patch_sha256"),
            "guest provenance systemui_compact_qs_footer_patch_sha256",
        ) != SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256:
            fail(
                "guest provenance SystemUI compact QS footer patch hash does not "
                "match the reviewed patch"
            )
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_provenance"),
            "systemui_compact_qs_footer_provenance",
            Path(SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_compact_qs_footer_provenance_sha256"),
            "guest provenance systemui_compact_qs_footer_provenance_sha256",
        ) != SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256:
            fail(
                "guest provenance SystemUI compact QS footer provenance hash does "
                "not match the reviewed record"
            )
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_validator"),
            "systemui_compact_qs_footer_validator",
            Path(SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_RELATIVE).name,
        )
        if required_hash(
            fields.get("systemui_compact_qs_footer_validator_sha256"),
            "guest provenance systemui_compact_qs_footer_validator_sha256",
        ) != SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256:
            fail(
                "guest provenance SystemUI compact QS footer validator hash does "
                "not match the reviewed validator"
            )
        if fields.get("systemui_compact_qs_footer_patch_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance systemui_compact_qs_footer_patch_status must be "
                "applied or already_applied"
            )
        if fields.get("systemui_compact_qs_footer_source_revision") != (
            SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_PROJECT_REVISION
        ):
            fail(
                "guest provenance systemui_compact_qs_footer_source_revision does "
                "not match the reviewed SystemUI revision"
            )
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_patch_report"),
            "systemui_compact_qs_footer_patch_report",
            Path(SYSTEMUI_COMPACT_QS_FOOTER_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("systemui_compact_qs_footer_patch_report_sha256"),
            "guest provenance systemui_compact_qs_footer_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("systemui_compact_qs_footer_patch_report_export"),
            "systemui_compact_qs_footer_patch_report_export",
            SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("systemui_compact_qs_footer_patch_report_export_sha256"),
            "guest provenance systemui_compact_qs_footer_patch_report_export_sha256",
        )
        if fields.get("systemui_compact_qs_footer_runtime_verified") != "false":
            fail(
                "guest provenance systemui_compact_qs_footer_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    permission_fields = (
        "permission_dialog_patch_script",
        "permission_dialog_patch_script_sha256",
        "permission_dialog_patch_report",
        "permission_dialog_patch_report_sha256",
        "permission_dialog_patch_report_export",
        "permission_dialog_patch_report_export_sha256",
        "permission_dialog_styles_sha256",
    )
    permission_present = [fields.get(field) is not None for field in permission_fields]
    if any(permission_present) and not all(permission_present):
        fail(
            "guest provenance Permission dialog patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(permission_present):
        recorded_guest_path(
            fields.get("permission_dialog_patch_script"),
            "permission_dialog_patch_script",
            PERMISSION_DIALOG_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("permission_dialog_patch_script_sha256"),
            "guest provenance permission_dialog_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("permission_dialog_patch_report"),
            "permission_dialog_patch_report",
            ".meomeoplayer-permission-dialog-patch.json",
        )
        required_hash(
            fields.get("permission_dialog_patch_report_sha256"),
            "guest provenance permission_dialog_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("permission_dialog_patch_report_export"),
            "permission_dialog_patch_report_export",
            PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("permission_dialog_patch_report_export_sha256"),
            "guest provenance permission_dialog_patch_report_export_sha256",
        )
        required_hash(
            fields.get("permission_dialog_styles_sha256"),
            "guest provenance permission_dialog_styles_sha256",
        )
    volume_fields = (
        "volume_panel_patch_script",
        "volume_panel_patch_script_sha256",
        "volume_panel_patch_report",
        "volume_panel_patch_report_sha256",
        "volume_panel_patch_report_export",
        "volume_panel_patch_report_export_sha256",
    )
    volume_present = [fields.get(field) is not None for field in volume_fields]
    if any(volume_present) and not all(volume_present):
        fail(
            "guest provenance SystemUI Volume Panel patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(volume_present):
        recorded_guest_path(
            fields.get("volume_panel_patch_script"),
            "volume_panel_patch_script",
            SYSTEMUI_VOLUME_PANEL_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("volume_panel_patch_script_sha256"),
            "guest provenance volume_panel_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("volume_panel_patch_report"),
            "volume_panel_patch_report",
            SYSTEMUI_VOLUME_PANEL_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("volume_panel_patch_report_sha256"),
            "guest provenance volume_panel_patch_report_sha256",
        )
        recorded_guest_path(
            fields.get("volume_panel_patch_report_export"),
            "volume_panel_patch_report_export",
            SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("volume_panel_patch_report_export_sha256"),
            "guest provenance volume_panel_patch_report_export_sha256",
        )
    gfxstream_process_fields = (
        "gfxstream_process_metadata_patch_script",
        "gfxstream_process_metadata_patch_script_sha256",
        "gfxstream_process_metadata_patch",
        "gfxstream_process_metadata_patch_sha256",
        "gfxstream_process_metadata_status",
        "gfxstream_process_metadata_source_revision",
        "gfxstream_process_metadata_source_sha256",
        "gfxstream_process_metadata_report",
        "gfxstream_process_metadata_report_sha256",
        "gfxstream_process_metadata_report_export",
        "gfxstream_process_metadata_report_export_sha256",
        "gfxstream_process_metadata_runtime_verified",
    )
    gfxstream_process_present = [
        fields.get(field) is not None for field in gfxstream_process_fields
    ]
    if any(gfxstream_process_present) and not all(gfxstream_process_present):
        fail(
            "guest provenance gfxstream process-metadata fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(gfxstream_process_present):
        recorded_guest_path(
            fields.get("gfxstream_process_metadata_patch_script"),
            "gfxstream_process_metadata_patch_script",
            GFXSTREAM_PROCESS_METADATA_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("gfxstream_process_metadata_patch_script_sha256"),
            "guest provenance gfxstream_process_metadata_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("gfxstream_process_metadata_patch"),
            "gfxstream_process_metadata_patch",
            GFXSTREAM_PROCESS_METADATA_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("gfxstream_process_metadata_patch_sha256"),
            "guest provenance gfxstream_process_metadata_patch_sha256",
        )
        if fields.get("gfxstream_process_metadata_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance gfxstream_process_metadata_status must be applied "
                "or already_applied"
            )
        if fields.get("gfxstream_process_metadata_source_revision") != GFXSTREAM_PROCESS_METADATA_SOURCE_REVISION:
            fail(
                "guest provenance gfxstream_process_metadata_source_revision does not "
                "match the reviewed gfxstream revision"
            )
        required_hash(
            fields.get("gfxstream_process_metadata_source_sha256"),
            "guest provenance gfxstream_process_metadata_source_sha256",
        )
        recorded_guest_path(
            fields.get("gfxstream_process_metadata_report"),
            "gfxstream_process_metadata_report",
            GFXSTREAM_PROCESS_METADATA_PATCH_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("gfxstream_process_metadata_report_sha256"),
            "guest provenance gfxstream_process_metadata_report_sha256",
        )
        recorded_guest_path(
            fields.get("gfxstream_process_metadata_report_export"),
            "gfxstream_process_metadata_report_export",
            GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("gfxstream_process_metadata_report_export_sha256"),
            "guest provenance gfxstream_process_metadata_report_export_sha256",
        )
        if fields.get("gfxstream_process_metadata_runtime_verified") != "false":
            fail(
                "guest provenance gfxstream_process_metadata_runtime_verified must be "
                "false for the not-boot-verified guest export"
            )
    renderengine_context_priority_fields = (
        "renderengine_context_priority_patch_script",
        "renderengine_context_priority_patch_script_sha256",
        "renderengine_context_priority_patch",
        "renderengine_context_priority_patch_sha256",
        "renderengine_context_priority_provenance",
        "renderengine_context_priority_provenance_sha256",
        "renderengine_context_priority_status",
        "renderengine_context_priority_source_revision",
        "renderengine_context_priority_report",
        "renderengine_context_priority_report_sha256",
        "renderengine_context_priority_report_export",
        "renderengine_context_priority_report_export_sha256",
        "renderengine_context_priority_runtime_verified",
    )
    renderengine_context_priority_present = [
        fields.get(field) is not None for field in renderengine_context_priority_fields
    ]
    if any(renderengine_context_priority_present) and not all(
        renderengine_context_priority_present
    ):
        fail(
            "guest provenance RenderEngine context-priority fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(renderengine_context_priority_present):
        recorded_guest_path(
            fields.get("renderengine_context_priority_patch_script"),
            "renderengine_context_priority_patch_script",
            RENDERENGINE_CONTEXT_PRIORITY_PATCH_SCRIPT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("renderengine_context_priority_patch_script_sha256"),
            "guest provenance renderengine_context_priority_patch_script_sha256",
        )
        recorded_guest_path(
            fields.get("renderengine_context_priority_patch"),
            "renderengine_context_priority_patch",
            RENDERENGINE_CONTEXT_PRIORITY_PATCH_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("renderengine_context_priority_patch_sha256"),
            "guest provenance renderengine_context_priority_patch_sha256",
        )
        recorded_guest_path(
            fields.get("renderengine_context_priority_provenance"),
            "renderengine_context_priority_provenance",
            RENDERENGINE_CONTEXT_PRIORITY_PROVENANCE_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("renderengine_context_priority_provenance_sha256"),
            "guest provenance renderengine_context_priority_provenance_sha256",
        )
        if fields.get("renderengine_context_priority_status") not in {
            "applied",
            "already_applied",
        }:
            fail(
                "guest provenance renderengine_context_priority_status must be "
                "applied or already_applied"
            )
        if fields.get("renderengine_context_priority_source_revision") != RENDERENGINE_CONTEXT_PRIORITY_SOURCE_REVISION:
            fail(
                "guest provenance renderengine_context_priority_source_revision does "
                "not match the reviewed revision"
            )
        recorded_guest_path(
            fields.get("renderengine_context_priority_report"),
            "renderengine_context_priority_report",
            RENDERENGINE_CONTEXT_PRIORITY_REPORT_RELATIVE.rsplit("/", 1)[-1],
        )
        required_hash(
            fields.get("renderengine_context_priority_report_sha256"),
            "guest provenance renderengine_context_priority_report_sha256",
        )
        recorded_guest_path(
            fields.get("renderengine_context_priority_report_export"),
            "renderengine_context_priority_report_export",
            RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
        )
        required_hash(
            fields.get("renderengine_context_priority_report_export_sha256"),
            "guest provenance renderengine_context_priority_report_export_sha256",
        )
        if fields.get("renderengine_context_priority_runtime_verified") != "false":
            fail(
                "guest provenance renderengine_context_priority_runtime_verified must "
                "be false for the not-boot-verified guest export"
            )
    system_apps_fields = (
        "system_apps_modernization_script",
        "system_apps_modernization_script_sha256",
        "system_apps_modernization_provenance",
        "system_apps_modernization_provenance_sha256",
        "system_apps_modernization_preimage_manifest",
        "system_apps_modernization_preimage_manifest_sha256",
        "system_apps_modernization_status",
        "system_apps_modernization_report",
        "system_apps_modernization_report_sha256",
        "system_apps_modernization_report_export",
        "system_apps_modernization_report_export_sha256",
    )
    system_apps_present = [fields.get(field) is not None for field in system_apps_fields]
    if any(system_apps_present) and not all(system_apps_present):
        fail(
            "guest provenance stock app modernization fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(system_apps_present):
        recorded_guest_path(
            fields.get("system_apps_modernization_script"),
            "system_apps_modernization_script",
            Path(SYSTEM_APPS_MODERNIZATION_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("system_apps_modernization_script_sha256"),
            "guest provenance system_apps_modernization_script_sha256",
        ) != SYSTEM_APPS_MODERNIZATION_SCRIPT_SHA256:
            fail("guest provenance stock app modernization helper hash does not match the reviewed helper")
        recorded_guest_path(
            fields.get("system_apps_modernization_provenance"),
            "system_apps_modernization_provenance",
            Path(SYSTEM_APPS_MODERNIZATION_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("system_apps_modernization_provenance_sha256"),
            "guest provenance system_apps_modernization_provenance_sha256",
        ) != SYSTEM_APPS_MODERNIZATION_PROVENANCE_SHA256:
            fail("guest provenance stock app modernization provenance hash does not match the reviewed record")
        validate_system_apps_modernization_preimage_manifest(
            fields.get("system_apps_modernization_preimage_manifest"),
            fields.get("system_apps_modernization_preimage_manifest_sha256"),
        )
        if fields.get("system_apps_modernization_status") != "PASSED":
            fail("guest provenance system_apps_modernization_status must be PASSED")
        recorded_guest_path(
            fields.get("system_apps_modernization_report"),
            "system_apps_modernization_report",
            Path(SYSTEM_APPS_MODERNIZATION_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("system_apps_modernization_report_sha256"),
            "guest provenance system_apps_modernization_report_sha256",
        )
        recorded_guest_path(
            fields.get("system_apps_modernization_report_export"),
            "system_apps_modernization_report_export",
            SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
        )
        required_hash(
            fields.get("system_apps_modernization_report_export_sha256"),
            "guest provenance system_apps_modernization_report_export_sha256",
        )
    system_apps_ui_fields = (
        "system_apps_ui_patches_script",
        "system_apps_ui_patches_script_sha256",
        "system_apps_ui_patches_provenance",
        "system_apps_ui_patches_provenance_sha256",
        "system_apps_ui_patches_deskclock",
        "system_apps_ui_patches_deskclock_sha256",
        "system_apps_ui_patches_documentsui",
        "system_apps_ui_patches_documentsui_sha256",
        "system_apps_ui_patches_status",
        "system_apps_ui_patches_report",
        "system_apps_ui_patches_report_sha256",
        "system_apps_ui_patches_report_export",
        "system_apps_ui_patches_report_export_sha256",
        "system_apps_ui_patches_runtime_verified",
    )
    system_apps_ui_present = [fields.get(field) is not None for field in system_apps_ui_fields]
    if any(system_apps_ui_present) and not all(system_apps_ui_present):
        fail(
            "guest provenance stock app UI patch fields must be provided "
            "as one complete path-and-digest set"
        )
    if all(system_apps_ui_present):
        recorded_guest_path(
            fields.get("system_apps_ui_patches_script"),
            "system_apps_ui_patches_script",
            Path(SYSTEM_APPS_UI_PATCH_SCRIPT_RELATIVE).name,
        )
        if required_hash(
            fields.get("system_apps_ui_patches_script_sha256"),
            "guest provenance system_apps_ui_patches_script_sha256",
        ) != SYSTEM_APPS_UI_PATCH_SCRIPT_SHA256:
            fail("guest provenance stock app UI patch helper hash does not match the reviewed helper")
        recorded_guest_path(
            fields.get("system_apps_ui_patches_provenance"),
            "system_apps_ui_patches_provenance",
            Path(SYSTEM_APPS_UI_PATCH_PROVENANCE_RELATIVE).name,
        )
        if required_hash(
            fields.get("system_apps_ui_patches_provenance_sha256"),
            "guest provenance system_apps_ui_patches_provenance_sha256",
        ) != SYSTEM_APPS_UI_PATCH_PROVENANCE_SHA256:
            fail("guest provenance stock app UI patch provenance hash does not match the reviewed record")
        for field, relative in (
            (
                "system_apps_ui_patches_deskclock",
                SYSTEM_APPS_UI_PATCH_DESKCLOCK_RELATIVE,
            ),
            (
                "system_apps_ui_patches_documentsui",
                SYSTEM_APPS_UI_PATCH_DOCUMENTSUI_RELATIVE,
            ),
        ):
            recorded_guest_path(fields.get(field), field, Path(relative).name)
        for field in (
            "system_apps_ui_patches_deskclock_sha256",
            "system_apps_ui_patches_documentsui_sha256",
        ):
            required_hash(fields.get(field), f"guest provenance {field}")
        if fields.get("system_apps_ui_patches_status") != "PASSED":
            fail("guest provenance system_apps_ui_patches_status must be PASSED")
        recorded_guest_path(
            fields.get("system_apps_ui_patches_report"),
            "system_apps_ui_patches_report",
            Path(SYSTEM_APPS_UI_PATCH_REPORT_RELATIVE).name,
        )
        required_hash(
            fields.get("system_apps_ui_patches_report_sha256"),
            "guest provenance system_apps_ui_patches_report_sha256",
        )
        recorded_guest_path(
            fields.get("system_apps_ui_patches_report_export"),
            "system_apps_ui_patches_report_export",
            SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
        )
        required_hash(
            fields.get("system_apps_ui_patches_report_export_sha256"),
            "guest provenance system_apps_ui_patches_report_export_sha256",
        )
        if fields.get("system_apps_ui_patches_runtime_verified") != "false":
            fail("guest provenance system_apps_ui_patches_runtime_verified must be false")
    root_record = fields.get("root", "")
    # This is a source-build contract, not a label the packager may invent.
    # Keep the positive route at the beginning so text such as "not
    # meomeorootd" cannot satisfy the check merely by containing the token.
    if not root_record.startswith("meomeorootd plus app-facing su"):
        fail("guest provenance must identify meomeorootd plus the app-facing su root route")
    if aosp_only and google_input_sha256 is not None:
        fail("--aosp-only cannot be combined with --google-bundle")
    if aosp_only:
        if fields.get("google_bundle_status") != AOSP_ONLY_GOOGLE_BUNDLE_STATUS:
            fail(
                "--aosp-only requires guest provenance "
                f"google_bundle_status={AOSP_ONLY_GOOGLE_BUNDLE_STATUS}"
            )
        if fields.get("distribution_mode") != AOSP_ONLY_DISTRIBUTION_MODE:
            fail(
                "--aosp-only requires guest provenance "
                f"distribution_mode={AOSP_ONLY_DISTRIBUTION_MODE}"
            )
        if fields.get("google_bundle_sha256", "") not in {"", "null", "None"}:
            fail("--aosp-only requires guest provenance google_bundle_sha256 to be null or omitted")
    elif google_input_sha256 is not None:
        if fields.get("google_bundle_status") != "PREBAKED_IN_GUEST":
            fail("--google-bundle requires guest provenance google_bundle_status=PREBAKED_IN_GUEST; it cannot be sideloaded at package time")
        play_store = fields.get("play_store", "")
        if play_store not in {"prebaked in guest", "operator-provided bundle staged and lineage-validated", "included in guest"}:
            fail("Google package export requires guest provenance play_store to identify a prebaked guest component")
        recorded_google_hash = required_hash(fields.get("google_bundle_sha256"), "guest provenance google_bundle_sha256")
        if recorded_google_hash != google_input_sha256:
            fail("guest provenance Google bundle hash does not match --google-bundle")
    else:
        if fields.get("play_store") != "not included":
            fail("engineering export without Google requires guest provenance play_store=not included")
        if fields.get("google_bundle_status") == "PREBAKED_IN_GUEST":
            fail("guest provenance says Google is prebaked, but --google-bundle was not supplied for hash verification")
    return path, fields, sha256_file(path)


def require_aosp_only_distribution_audit(
    product_out: Path,
    supplied: Path | None,
    guest_fields: dict[str, str],
    raw_guest_provenance: Path,
    source_hashes: Path,
    artifact_hashes: Path,
    image_inputs_by_role: dict[str, tuple[Path, str, str]],
    boot_inputs_by_role: dict[str, tuple[Path, str, str, int | None]],
) -> tuple[Path, str]:
    """Validate the clean-source, no-Google release proof.

    The audit is an input from the Linux builder, never a report invented by
    this packager.  It binds the raw guest provenance and the source/artifact
    inventories to the exact export and asserts that no Google APKs or
    userdata accounts were present.  These checks establish a package
    contract; they do not grant a third-party license or authenticate the
    builder's source server.
    """
    path = named_guest_input(
        supplied or (product_out / AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME),
        AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME,
        "AOSP-only distribution audit",
    )
    audit = load_json(path, "AOSP-only distribution audit")
    if audit.get("schema") != AOSP_ONLY_DISTRIBUTION_AUDIT_SCHEMA:
        fail("AOSP-only distribution audit has an unsupported schema")
    if audit.get("status") != "PASSED":
        fail("AOSP-only distribution audit status must be PASSED")
    if audit.get("distribution_mode") != AOSP_ONLY_DISTRIBUTION_MODE:
        fail("AOSP-only distribution audit distribution_mode must be AOSP_ONLY")
    if audit.get("google_bundle_status") != AOSP_ONLY_GOOGLE_BUNDLE_STATUS:
        fail("AOSP-only distribution audit google_bundle_status must be EXCLUDED_FROM_BUILD")
    if audit.get("google_bundle_sha256") is not None:
        fail("AOSP-only distribution audit google_bundle_sha256 must be null")
    for field in (
        "clean_source_checkout",
        "no_google_apks",
        "no_google_userdata",
        "no_userdata_accounts",
    ):
        if audit.get(field) is not True:
            fail(f"AOSP-only distribution audit {field} must be true")
    for field in ("google_apk_count", "userdata_account_count"):
        value = audit.get(field)
        if isinstance(value, bool) or not isinstance(value, int) or value != 0:
            fail(f"AOSP-only distribution audit {field} must be zero")
    required_string(audit.get("source_revision"), "AOSP-only distribution audit source_revision")
    required_hash(audit.get("source_tree_sha256"), "AOSP-only distribution audit source_tree_sha256")
    expected_hashes = {
        "raw_build_provenance_sha256": sha256_file(raw_guest_provenance),
        "source_hashes_sha256": sha256_file(source_hashes),
        "artifact_hashes_sha256": sha256_file(artifact_hashes),
    }
    for field, expected in expected_hashes.items():
        if required_hash(audit.get(field), f"AOSP-only distribution audit {field}") != expected:
            fail(f"AOSP-only distribution audit {field} is not bound to the supplied guest input")
    # The source builder must enumerate the forbidden Google roles explicitly;
    # an empty list is the only acceptable value for a distributable AOSP-only
    # export.  This prevents a proof that merely asserts a boolean while
    # silently omitting its inspected package set.
    google_packages = audit.get("google_package_names")
    if not isinstance(google_packages, list) or google_packages:
        fail("AOSP-only distribution audit google_package_names must be an empty list")
    image_root = "system-images/android-36/meomeo/arm64-v8a/"
    source_properties = image_root + "source.properties"
    image_records = audit.get("guest_image_files")
    if not isinstance(image_records, list) or not image_records:
        fail("AOSP-only distribution audit guest_image_files must be a non-empty list")
    image_paths: set[str] = set()
    for record in image_records:
        if not isinstance(record, dict):
            fail("AOSP-only distribution audit guest_image_files has an invalid record")
        image_path = required_string(record.get("path"), "AOSP-only distribution audit guest_image_files.path")
        if not image_path.startswith(image_root) or image_path == source_properties:
            fail("AOSP-only distribution audit guest_image_files has an invalid image path")
        required_hash(record.get("sha256"), f"AOSP-only distribution audit guest_image_files[{image_path}].sha256")
        if image_path in image_paths:
            fail(f"AOSP-only distribution audit guest_image_files contains a duplicate path: {image_path}")
        image_paths.add(image_path)
    required_image_names = {
        "kernel-ranchu",
        "kernel_cmdline.txt",
        "ramdisk.img",
        "vendor.img",
        "system.img",
        "userdata.img",
        "VerifiedBootParams.textproto",
        "advancedFeatures.ini",
        "encryptionkey.img",
        "build.prop",
        "NOTICE.txt",
    }
    missing_image_names = sorted(
        image_root + name for name in required_image_names if image_root + name not in image_paths
    )
    if missing_image_names:
        fail(
            "AOSP-only distribution audit guest_image_files is missing: "
            + ", ".join(missing_image_names)
        )

    # The audit is produced from the Linux export, but this packager can
    # select a different source tree later (for example a canonical emulator
    # root versus the direct PRODUCT_OUT composite images).  Bind the audit
    # once more to the exact files selected for this invocation, including the
    # complete factory-data subtree.  This closes the gap where an old audit
    # could remain valid while a refreshed image inventory caused a different
    # image to be packaged.
    selected_image_records = _selected_guest_image_records(
        image_inputs_by_role,
        boot_inputs_by_role,
    )
    audited_image_records = {
        required_string(record.get("path"), "AOSP-only distribution audit guest_image_files.path"):
        required_hash(
            record.get("sha256"),
            "AOSP-only distribution audit guest_image_files.sha256",
        )
        for record in image_records
    }
    selected_paths = set(selected_image_records)
    audited_paths = set(audited_image_records)
    if selected_paths != audited_paths:
        missing = sorted(selected_paths - audited_paths)
        unexpected = sorted(audited_paths - selected_paths)
        details: list[str] = []
        if missing:
            details.append("missing selected files: " + ", ".join(missing[:4]))
        if unexpected:
            details.append("unexpected audited files: " + ", ".join(unexpected[:4]))
        fail(
            "AOSP-only distribution audit guest_image_files does not match "
            "the selected package image inputs (" + "; ".join(details) + ")"
        )
    for image_path, selected_hash in selected_image_records.items():
        if audited_image_records[image_path] != selected_hash:
            fail(
                "AOSP-only distribution audit guest_image_files hash does not "
                f"match the selected package input for {image_path}"
            )
    return path, sha256_file(path)


def _selected_guest_image_records(
    image_inputs_by_role: dict[str, tuple[Path, str, str]],
    boot_inputs_by_role: dict[str, tuple[Path, str, str, int | None]],
) -> dict[str, str]:
    """Return hashes for the exact guest image tree this invocation copies."""

    image_root = "system-images/android-36/meomeo/arm64-v8a/"
    records: dict[str, str] = {}

    for role, filename in (
        ("kernel", "kernel-ranchu"),
        ("ramdisk", "ramdisk.img"),
        ("system", "system.img"),
        ("vendor", "vendor.img"),
        ("userdata", "userdata.img"),
    ):
        selected = image_inputs_by_role.get(role)
        if selected is None:
            fail(f"AOSP-only selected image inputs are missing the {role} role")
        source, recorded_hash, _source_kind = selected
        regular_file(source, f"selected guest image {role}")
        actual_hash = sha256_file(source)
        if actual_hash != recorded_hash:
            fail(
                f"selected guest image {role} changed after input validation: "
                f"expected {recorded_hash}, got {actual_hash}"
            )
        records[image_root + filename] = actual_hash

    for role, _relative, destination in HARD_BOOT_FILE_SPECS:
        selected = boot_inputs_by_role.get(role)
        if selected is None:
            fail(f"AOSP-only selected boot inputs are missing the {role} role")
        source, recorded_hash, _source_kind, _entry_count = selected
        regular_file(source, f"selected guest hard boot input {role}")
        actual_hash = sha256_file(source)
        if actual_hash != recorded_hash:
            fail(
                f"selected guest hard boot input {role} changed after input validation: "
                f"expected {recorded_hash}, got {actual_hash}"
            )
        records[image_root + destination] = actual_hash

    data_selected = boot_inputs_by_role.get("data")
    if data_selected is None:
        fail("AOSP-only selected boot inputs are missing the data role")
    data_source, recorded_hash, _source_kind, _entry_count = data_selected
    directory(data_source, "selected guest hard boot data directory")
    data_digest, _data_entries, _ = external_input_digest(data_source)
    if data_digest != recorded_hash:
        fail(
            "selected guest hard boot data changed after input validation: "
            f"expected {recorded_hash}, got {data_digest}"
        )
    for current, directories, files in os.walk(data_source, topdown=True, followlinks=False):
        current_path = Path(current)
        directories[:] = sorted(directories)
        files[:] = sorted(files)
        for directory_name in directories:
            directory_path = current_path / directory_name
            if directory_path.is_symlink():
                fail(f"selected guest hard boot data contains a symlinked directory: {directory_path}")
        for file_name in files:
            file_path = current_path / file_name
            if file_path.is_symlink():
                fail(f"selected guest hard boot data contains a symlinked file: {file_path}")
            regular_file(file_path, "selected guest hard boot data member")
            relative = file_path.relative_to(data_source).as_posix()
            records[image_root + "data/" + relative] = sha256_file(file_path)
    return records


def require_guest_supporting_provenance(
    product_out: Path,
    args: argparse.Namespace,
    wallpaper_required: bool = False,
) -> tuple[Path, Path, Path, dict[str, str], Path, Path | None]:
    lock = named_guest_input(
        args.guest_manifest or (product_out / GUEST_MANIFEST_FILENAME),
        GUEST_MANIFEST_FILENAME,
        "guest locked manifest",
    )
    source = named_guest_input(
        args.guest_source_hashes or (product_out / GUEST_SOURCE_HASHES_FILENAME),
        GUEST_SOURCE_HASHES_FILENAME,
        "guest source hashes",
    )
    artifacts = named_guest_input(
        args.guest_artifact_hashes or (product_out / GUEST_ARTIFACT_HASHES_FILENAME),
        GUEST_ARTIFACT_HASHES_FILENAME,
        "guest artifact hashes",
    )
    app_resources = named_guest_input(
        args.guest_app_resources or (product_out / APP_RESOURCE_PROOF_FILENAME),
        APP_RESOURCE_PROOF_FILENAME,
        "guest APK resource proof",
    )
    wallpaper_resources: Path | None = None
    if wallpaper_required:
        wallpaper_resources = named_guest_input(
            args.guest_wallpaper_resources or (product_out / WALLPAPER_RESOURCE_PROOF_FILENAME),
            WALLPAPER_RESOURCE_PROOF_FILENAME,
            "guest default-wallpaper resource proof",
        )
    elif args.guest_wallpaper_resources is not None:
        fail(
            "--guest-wallpaper-resources requires guest provenance "
            "wallpaper_resources and wallpaper_resources_sha256"
        )
    if not lock.read_text(encoding="utf-8", errors="replace").lstrip().startswith("<?xml") and "<manifest" not in lock.read_text(encoding="utf-8", errors="replace"):
        fail("guest locked manifest is not a repo manifest XML file")
    lock_text = lock.read_text(encoding="utf-8", errors="replace")
    if AOSP_GOLDFISH_COMMIT not in lock_text:
        fail("guest locked manifest does not contain the pinned goldfish revision")
    parse_guest_source_inventory(source)
    artifact_hashes = parse_hash_inventory(artifacts, "guest artifact hashes")
    return lock, source, artifacts, artifact_hashes, app_resources, wallpaper_resources


def reject_sdk_like_input(path: Path, label: str) -> None:
    lower_parts = {part.lower() for part in path.parts}
    if "system-images" in lower_parts:
        fail(f"{label} looks like an official SDK system-image package; it cannot be relabeled as MeoMeo Android: {path}")
    package_xml = path / "package.xml"
    if package_xml.is_file() or package_xml.is_symlink():
        fail(f"{label} contains an SDK package.xml; it cannot be relabeled as MeoMeo Android: {path}")
    source_properties = path / "source.properties"
    if source_properties.is_file() and not source_properties.is_symlink():
        text = source_properties.read_text(encoding="utf-8", errors="replace")
        tag = next((line.split("=", 1)[1].strip() for line in text.splitlines() if line.startswith("SystemImage.TagId=") and "=" in line), None)
        if tag is not None and tag not in {"default", "meomeo"}:
            fail(f"{label} has an official SDK source.properties tag {tag!r}; it cannot be relabeled as MeoMeo Android")


def validate_guest_product(
    product_out: Path,
    fields: dict[str, str],
    effective_inputs: dict[str, Path],
) -> dict[str, dict[str, str]]:
    """Bind guest-recorded Linux paths to validated local files.

    The raw provenance is copied unchanged, so its absolute Linux paths remain
    useful build evidence.  They are never reopened on the Mac.  Each role is
    instead bound to the explicit local file (or the exact product-root
    basename default) that was validated by the supporting inventory checks.
    """
    reject_sdk_like_input(product_out, "guest product output")
    try:
        product_out.resolve(strict=True).relative_to((product_out.parent / "out" / "target" / "product").resolve(strict=False))
    except ValueError:
        # Linux builders may export the product output into a run-scoped
        # directory.  The provenance fields and image hash checks are the
        # authoritative identity; path spelling alone is not.
        pass
    bindings: dict[str, dict[str, str]] = {}
    recorded_specs = list(GUEST_RECORDED_PATHS)
    for optional_spec in GUEST_OPTIONAL_RECORDED_PATHS:
        _role, field, _expected_basename = optional_spec
        if fields.get(field) is not None:
            recorded_specs.append(optional_spec)
    for role, field, expected_basename in recorded_specs:
        recorded = recorded_guest_path(fields.get(field), field, expected_basename)
        effective = effective_inputs.get(role)
        if effective is None:
            fail(f"guest provenance {field} has no validated local relocation")
        local = named_guest_input(effective, expected_basename, f"effective guest {role}")
        bindings[role] = {
            "recorded_path": recorded,
            "effective_path": str(local),
            "sha256": sha256_file(local),
        }
    return bindings


def validate_image_hash(name: str, path: Path, artifact_hashes: dict[str, str]) -> str:
    regular_file(path, f"guest image {name}")
    expected = artifact_hashes.get(path.name)
    if expected is None:
        fail(f"guest artifact hash record does not contain {path.name}")
    actual = sha256_file(path)
    if actual != expected:
        fail(f"guest image {path.name} SHA-256 mismatch: expected {expected}, got {actual}")
    return actual


def image_inputs(
    product_out: Path,
    artifact_hashes: dict[str, str],
    format_root: Path | None,
    guest_sha: str,
    emulator_root: Path | None = None,
    emulator_hashes: dict[str, str] | None = None,
) -> dict[str, tuple[Path, str, str]]:
    """Return role -> (source path, hash, source label).

    The AOSP product output is accepted directly only when it contains the
    explicit QEMU composite images.  A raw ``system.img`` is never promoted
    to a complete emulator system by this script.
    """
    if format_root is None and emulator_root is not None:
        hashes = emulator_hashes or {}
        reject_sdk_like_input(emulator_root, "canonical emulator input root")
        source_properties = emulator_root / "source.properties"
        if not source_properties.is_file() or source_properties.is_symlink():
            fail("canonical emulator input root is missing source.properties")
        canonical = {
            "kernel": emulator_root / "kernel-ranchu",
            "ramdisk": emulator_root / "ramdisk.img",
            "system": emulator_root / "system.img",
            "vendor": emulator_root / "vendor.img",
        }
        result: dict[str, tuple[Path, str, str]] = {}
        for role, source in canonical.items():
            relative = source.relative_to(emulator_root).as_posix()
            expected = hashes.get(relative)
            if expected is None:
                fail(f"emulator input hash record does not contain {relative}")
            actual = sha256_file(source)
            if actual != expected:
                fail(f"canonical emulator image {relative} SHA-256 mismatch")
            result[role] = (source, actual, "aosp-emulator-export")
        userdata = product_out / "userdata.img"
        result["userdata"] = (userdata, validate_image_hash("userdata", userdata, artifact_hashes), "aosp-product-artifact")
        return result

    direct = {
        "kernel": product_out / "kernel-ranchu",
        "ramdisk": product_out / "ramdisk-qemu.img",
        "system": product_out / "system-qemu.img",
        "vendor": product_out / "vendor-qemu.img",
        "userdata": product_out / "userdata.img",
    }
    if all(path.is_file() and not path.is_symlink() for path in direct.values()):
        return {
            role: (path, validate_image_hash(role, path, artifact_hashes), "aosp-product-composite")
            for role, path in direct.items()
        }
    if format_root is None and ((product_out / "system.img").is_file() or (product_out / "ramdisk.img").is_file() or (product_out / "vendor.img").is_file()):
        fail("AOSP product output has only raw system.img/ramdisk.img/vendor.img; export system-qemu.img, ramdisk-qemu.img, and vendor-qemu.img or provide a prevalidated emulator-format root")
    if format_root is None:
        fail("guest product output lacks the required composite QEMU images and no --emulator-format-root was supplied")

    root = directory(absolute(format_root, "emulator-format root"), "emulator-format root")
    reject_sdk_like_input(root, "emulator-format root")
    provenance_path = root / "emulator-format-provenance.json"
    record = load_json(provenance_path, "emulator-format provenance")
    if record.get("schema") != GUEST_FORMAT_SCHEMA:
        fail(f"unsupported emulator-format provenance schema: {record.get('schema')!r}")
    if record.get("status") != "passed" or record.get("product") != PRODUCT:
        fail("emulator-format provenance is not a passed MeoMeoPlayer product record")
    if record.get("guest_provenance_sha256", "").lower() != guest_sha:
        fail("emulator-format provenance is for a different guest provenance file")
    if record.get("origin") != "aosp_meomeo_product":
        fail("emulator-format provenance does not identify the AOSP MeoMeo product")
    images = record.get("images")
    if not isinstance(images, dict):
        fail("emulator-format provenance must contain an images object")
    result: dict[str, tuple[Path, str, str]] = {}
    for role in ("kernel", "ramdisk", "system", "vendor", "userdata"):
        item = images.get(role)
        if not isinstance(item, dict):
            fail(f"emulator-format provenance is missing image role {role}")
        filename = required_string(item.get("path"), f"emulator-format images.{role}.path")
        if Path(filename).is_absolute() or "\\" in filename or ".." in Path(filename).parts:
            fail(f"emulator-format image path is unsafe for {role}: {filename}")
        source = root / Path(filename)
        if not is_within(source, root):
            fail(f"emulator-format image path escapes its root: {filename}")
        expected = required_hash(item.get("sha256"), f"emulator-format images.{role}.sha256")
        regular_file(source, f"emulator-format image {role}")
        actual = sha256_file(source)
        if actual != expected:
            fail(f"emulator-format image {role} SHA-256 mismatch")
        result[role] = (source, actual, "prevalidated-emulator-format")
    return result


def _boot_input_roots(product_out: Path, format_root: Path | None) -> list[tuple[Path, str]]:
    """Return candidate roots for the canonical emulator ZIP assets.

    A direct AOSP product normally places the files at PRODUCT_OUT.  A Linux
    export job may stage the same files under ``emulator/arm64-v8a`` or pass
    that staged directory as ``--emulator-format-root``.  A prevalidated root
    is self-contained: falling back to PRODUCT_OUT would silently combine its
    images with support files from a different export.  The paths are fixed
    relative names; no caller-controlled path is accepted here.
    """
    if format_root is not None:
        return [
            (format_root, "prevalidated-emulator-format"),
            (format_root / "emulator" / "arm64-v8a", "prevalidated-emulator-format-staging"),
        ]
    return [
        (product_out, "aosp-product-composite"),
        (product_out / "emulator" / "arm64-v8a", "aosp-product-staging"),
    ]


def _find_boot_input(relative: str, roots: list[tuple[Path, str]], label: str) -> tuple[Path, Path, str]:
    for root, source_kind in roots:
        candidate = root / PurePosixPath(relative)
        if lexists(candidate):
            return candidate, root, source_kind
    fail(f"guest export is missing required {label}: {relative}")


def _format_boot_input_hashes(format_root: Path | None) -> dict[str, tuple[str, str, int | None]]:
    """Read optional hard-boot hashes from a prevalidated export record.

    Direct product files are checked against the AOSP artifact inventory.  A
    separately exported emulator root has no AOSP artifact inventory beside
    it, so its provenance must carry the same per-asset hash records.  This
    keeps the format-root escape hatch tied to the exact staged files.
    """
    if format_root is None:
        return {}
    record_path = format_root / "emulator-format-provenance.json"
    if not record_path.is_file() or record_path.is_symlink():
        return {}
    record = load_json(record_path, "emulator-format provenance")
    raw = record.get("boot_inputs")
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        fail("emulator-format provenance boot_inputs must be an object")
    result: dict[str, tuple[str, str, int | None]] = {}
    for role, item in raw.items():
        if not isinstance(role, str) or not isinstance(item, dict):
            fail("emulator-format provenance boot_inputs has an invalid record")
        relative = required_string(item.get("path"), f"emulator-format boot_inputs.{role}.path")
        if Path(relative).is_absolute() or "\\" in relative or ".." in Path(relative).parts:
            fail(f"emulator-format boot input path is unsafe for {role}: {relative}")
        digest = required_hash(item.get("sha256"), f"emulator-format boot_inputs.{role}.sha256")
        count_value = item.get("entry_count")
        if count_value is not None and (not isinstance(count_value, int) or count_value < 0):
            fail(f"emulator-format boot_inputs.{role}.entry_count must be a non-negative integer")
        result[role] = (relative, digest, count_value)
    return result


def _boot_hash_for(
    role: str,
    source: Path,
    source_root: Path,
    product_out: Path,
    artifact_hashes: dict[str, str],
    format_root: Path | None,
    format_hashes: dict[str, tuple[str, str, int | None]],
) -> str:
    if format_root is not None and is_within(source, format_root):
        record = format_hashes.get(role)
        if record is None:
            fail(f"emulator-format provenance is missing hard boot input {role}")
        relative, expected, _ = record
        if source != format_root / PurePosixPath(relative):
            fail(f"emulator-format provenance path does not match hard boot input {role}")
        return expected
    expected = artifact_hashes.get(source.name)
    if expected is None:
        fail(f"guest artifact hash record does not contain required hard boot input {source.name}")
    return expected


def hard_boot_inputs(
    product_out: Path,
    artifact_hashes: dict[str, str],
    format_root: Path | None,
    emulator_root: Path | None = None,
    emulator_hashes: dict[str, str] | None = None,
) -> dict[str, tuple[Path, str, str, int | None]]:
    """Validate and return the canonical emulator ZIP support assets.

    The result maps a stable role to ``(source, sha256, source_kind,
    entry_count)``.  ``entry_count`` is used for the ``data/`` tree and is
    ``None`` for regular files.  Every regular input file is hash-checked
    before it is copied into the package.
    """
    if format_root is None and emulator_root is not None:
        hashes = emulator_hashes or {}
        result: dict[str, tuple[Path, str, str, int | None]] = {}
        for role, _legacy_relative, destination in HARD_BOOT_FILE_SPECS:
            source = emulator_root / PurePosixPath(destination)
            relative = source.relative_to(emulator_root).as_posix()
            expected = hashes.get(relative)
            if expected is None:
                fail(f"emulator input hash record does not contain {relative}")
            regular_file(source, f"canonical emulator hard boot input {role}")
            actual = sha256_file(source)
            if actual != expected:
                fail(f"canonical emulator hard boot input {relative} SHA-256 mismatch")
            result[role] = (source, actual, "aosp-emulator-export", None)

        data_source = emulator_root / "data"
        directory(data_source, "canonical emulator hard boot data directory")
        data_digest, data_entries, _ = external_input_digest(data_source)
        for member in sorted(data_source.rglob("*")):
            if member.is_dir():
                continue
            if member.is_symlink():
                fail(f"canonical emulator data tree contains a symlink: {member}")
            relative = member.relative_to(emulator_root).as_posix()
            expected = hashes.get(relative)
            if expected is None:
                fail(f"emulator input hash record does not contain {relative}")
            actual = sha256_file(member)
            if actual != expected:
                fail(f"canonical emulator data member {relative} SHA-256 mismatch")
        result["data"] = (data_source, data_digest, "aosp-emulator-export", data_entries)
        return result

    roots = _boot_input_roots(product_out, format_root)
    format_hashes = _format_boot_input_hashes(format_root)
    result: dict[str, tuple[Path, str, str, int | None]] = {}
    for role, relative, _destination in HARD_BOOT_FILE_SPECS:
        # The upstream product tree keeps build.prop under system/, while a
        # prevalidated emulator-format export already contains the flattened
        # ZIP layout consumed by the loader.
        if format_root is not None and role == "build_properties":
            relative = "build.prop"
        source, source_root, source_kind = _find_boot_input(relative, roots, role)
        expected = _boot_hash_for(role, source, source_root, product_out, artifact_hashes, format_root, format_hashes)
        regular_file(source, f"guest hard boot input {role}")
        actual = sha256_file(source)
        if actual != expected:
            fail(f"guest hard boot input {relative} SHA-256 mismatch: expected {expected}, got {actual}")
        result[role] = (source, actual, source_kind, None)

    data_source, data_root, data_kind = _find_boot_input(HARD_BOOT_DIRECTORY_SPEC[0], roots, "data directory")
    directory(data_source, "guest hard boot data directory")
    data_digest, data_entries, _ = external_input_digest(data_source)
    if format_root is None or not is_within(data_source, format_root):
        # AOSP's ordinary sha256 inventory records files rather than a tree
        # aggregate.  Verify every regular member against that inventory and
        # use the canonical tree digest in the managed wrapper.
        for member in sorted(data_source.rglob("*")):
            if member.is_symlink() or member.is_dir():
                continue
            regular_file(member, "guest hard boot data member")
            expected_member = artifact_hashes.get(member.name)
            if expected_member is None:
                fail(f"guest artifact hash record does not contain data member {member.relative_to(data_source)}")
            actual_member = sha256_file(member)
            if actual_member != expected_member:
                fail(f"guest hard boot data member {member} SHA-256 mismatch")
        expected_data = data_digest
    else:
        expected_data = _boot_hash_for("data", data_source, data_root, product_out, artifact_hashes, format_root, format_hashes)
    if expected_data != data_digest:
        fail(f"guest hard boot data tree SHA-256 mismatch: expected {expected_data}, got {data_digest}")
    if format_root is not None and is_within(data_source, format_root):
        record = format_hashes.get("data")
        if record is None:
            fail("emulator-format provenance is missing hard boot input data")
        _relative, _digest, expected_count = record
        if expected_count is not None and expected_count != data_entries:
            fail(f"emulator-format data entry count mismatch: expected {expected_count}, got {data_entries}")
    result["data"] = (data_source, data_digest, data_kind, data_entries)
    return result


def macho_magic(path: Path) -> bool:
    try:
        with path.open("rb") as handle:
            return handle.read(4) in {
                b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
                b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
                b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
            }
    except OSError:
        return False


def validate_host_receipt(receipt_path: Path) -> dict[str, Any]:
    receipt = load_json(receipt_path, "Android engine receipt")
    if receipt.get("schema") != HOST_RECEIPT_SCHEMA:
        fail(f"unsupported Android engine receipt schema: {receipt.get('schema')!r}")
    for key, expected in (("product", PRODUCT), ("component", "aosp-android-emulator-host-engine"), ("target", "darwin_aarch64"), ("configuration", "release")):
        if receipt.get(key) != expected:
            fail(f"Android engine receipt {key} must be {expected!r}")
    for key in ("sdk_binary_copy", "custom_guest_built", "game_compatibility", "play_store", "play_integrity"):
        if receipt.get(key) is True:
            fail(f"Android engine receipt contains a prohibited claim: {key}")
    archive_root = directory(absolute(required_string(receipt.get("archive_root"), "archive_root"), "archive_root"), "archive root")
    if under_documents(archive_root):
        fail("host engine archive root must be outside Documents")
    mode = stat.S_IMODE(archive_root.stat().st_mode)
    if mode & 0o077 or not mode & 0o700:
        fail("host engine archive root must be private (0700 or stricter)")
    engine_relative = required_string(receipt.get("engine_relative_path"), "engine_relative_path")
    if engine_relative != "emulator/emulator":
        fail("host engine receipt must point to emulator/emulator")
    engine_path = archive_root / PurePosixPath(engine_relative)
    regular_file(engine_path, "host engine")
    if not os.access(engine_path, os.X_OK) or not macho_magic(engine_path):
        fail("host engine is not an executable Mach-O")
    engine_hash = required_hash(receipt.get("engine_sha256"), "engine_sha256")
    if sha256_file(engine_path) != engine_hash:
        fail("host engine hash does not match its receipt")
    source_path, source_hash = recorded_file(receipt.get("source_provenance_path"), receipt.get("source_provenance_sha256"), "host source provenance")
    source_record = load_json(source_path, "host source provenance")
    if source_record.get("schema") != HOST_SOURCE_SCHEMA or source_record.get("product") != PRODUCT:
        fail("host source provenance is not the pinned MeoMeoPlayer engine record")
    pinned_path, pinned_hash = recorded_file(receipt.get("pinned_manifest_path"), receipt.get("pinned_manifest_sha256"), "host pinned manifest")
    if not pinned_path.read_bytes().strip():
        fail("host pinned manifest is empty")
    build_value = receipt.get("build_provenance_path")
    if not build_value:
        fail("host engine receipt must include build_provenance_path")
    build_path = absolute(build_value, "host build provenance")
    build_record = load_json(build_path, "host build provenance")
    if build_record.get("schema") != HOST_BUILD_SCHEMA or build_record.get("product") != PRODUCT:
        fail("host build provenance is not the pinned MeoMeoPlayer engine record")
    artifact = build_record.get("artifact")
    if not isinstance(artifact, dict):
        fail("host build provenance is missing its artifact record")
    artifact_path, artifact_hash = recorded_file(artifact.get("path"), artifact.get("sha256"), "host engine archive", build_path.parent)
    if receipt.get("zip_sha256", "").lower() != artifact_hash:
        fail("host engine ZIP hash differs between receipt and build provenance")
    source_recorded = build_record.get("source_provenance")
    pinned_recorded = build_record.get("pinned_manifest")
    if not isinstance(source_recorded, dict) or source_recorded.get("sha256", "").lower() != source_hash:
        fail("host build provenance source hash is inconsistent")
    if not isinstance(pinned_recorded, dict) or pinned_recorded.get("sha256", "").lower() != pinned_hash:
        fail("host build provenance pinned-manifest hash is inconsistent")
    receipt["_archive_root_path"] = str(archive_root)
    receipt["_source_path"] = str(source_path)
    receipt["_pinned_path"] = str(pinned_path)
    receipt["_build_path"] = str(build_path)
    receipt["_artifact_path"] = str(artifact_path)
    return receipt


def ensure_relative_target(source: Path, root: Path, label: str) -> str:
    target = os.readlink(source)
    if os.path.isabs(target):
        fail(f"{label} has an absolute symlink target: {source}")
    resolved_target = (source.parent / target).resolve(strict=False)
    if not is_within(resolved_target, root):
        fail(f"{label} symlink escapes its source root: {source} -> {target}")
    if not os.path.lexists(resolved_target):
        fail(f"{label} symlink target does not exist: {source} -> {target}")
    return target


def validate_copy_mode(value: str) -> str:
    if value not in COPY_MODES:
        fail(f"unsupported copy mode: {value!r}; choose one of {', '.join(COPY_MODES)}")
    return value


def new_copy_strategy_report(copy_mode: str) -> dict[str, Any]:
    """Create the package copy-strategy receipt without claiming disk savings."""

    copy_mode = validate_copy_mode(copy_mode)
    return {
        "schema": COPY_STRATEGY_SCHEMA,
        "requested": copy_mode,
        "regular_file_threshold_bytes": CLONE_THRESHOLD_BYTES,
        "regular_files": {
            "total": 0,
            "byte_copy": 0,
            "clonefile": 0,
        },
        "actual": {
            "large_regular_files": (
                "byte-copy"
                if copy_mode == COPY_MODE_BYTE_COPY
                else "clonefile(2)"
            ),
            "small_regular_files": "byte-copy",
            "fallback": "none",
        },
    }


def record_regular_copy(copy_report: dict[str, Any] | None, strategy: str) -> None:
    if copy_report is None:
        return
    if strategy not in {"byte_copy", "clonefile"}:
        fail(f"unsupported regular-file copy strategy: {strategy!r}")
    regular_files = copy_report["regular_files"]
    regular_files["total"] += 1
    regular_files[strategy] += 1


def ensure_same_filesystem(source: Path, destination: Path, label: str) -> None:
    """Require source and destination parent to be on one filesystem."""

    try:
        source_device = source.stat().st_dev
        destination_device = destination.parent.stat().st_dev
    except OSError as exc:
        fail(f"{label} could not inspect source/destination filesystems: {exc}")
    if source_device != destination_device:
        fail(
            f"{label} required-clone needs source and destination on the same "
            f"filesystem (source st_dev={source_device}, "
            f"destination st_dev={destination_device})"
        )


def invoke_clonefile(source: Path, destination: Path, label: str) -> None:
    """Invoke Darwin's clonefile(2) without cp's silent byte-copy fallback."""

    if sys.platform != "darwin":
        fail(f"{label} required-clone mode needs Darwin clonefile(2); current platform is {sys.platform}")
    try:
        library = ctypes.CDLL(None, use_errno=True)
        clonefile = library.clonefile
    except (AttributeError, OSError) as exc:
        fail(f"{label} could not load Darwin clonefile(2): {exc}")
    clonefile.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
    clonefile.restype = ctypes.c_int
    ctypes.set_errno(0)
    result = clonefile(os.fsencode(source), os.fsencode(destination), 0)
    if result != 0:
        error_number = ctypes.get_errno()
        detail = os.strerror(error_number) if error_number else "unknown clonefile(2) error"
        fail(
            f"{label} clonefile(2) failed for {source} -> {destination}: "
            f"errno={error_number or 'unknown'} ({detail}); required-clone "
            "does not fall back to byte-copy"
        )


def clone_regular_file(source: Path, destination: Path, label: str) -> None:
    """Create one COW clone and clean only an invocation-owned destination."""

    if lexists(destination):
        fail(f"{label} clone destination already exists: {destination}")
    ensure_same_filesystem(source, destination, label)
    try:
        invoke_clonefile(source, destination, label)
        if destination.is_symlink() or not destination.is_file():
            fail(f"{label} clonefile(2) did not create a regular destination: {destination}")
    except PackagingError:
        # clonefile(2) is atomic, but remove a partial target defensively if a
        # platform implementation ever leaves one.  The caller only passes
        # paths below this invocation's private staging tree.
        if lexists(destination):
            try:
                destination.unlink()
            except OSError as cleanup_error:
                fail(
                    f"{label} clone failed and its staging destination could not "
                    f"be removed: {destination}: {cleanup_error}"
                )
        raise


def copy_regular_file(
    source: Path,
    destination: Path,
    label: str,
    copy_mode: str,
    copy_report: dict[str, Any] | None,
) -> None:
    copy_mode = validate_copy_mode(copy_mode)
    source_stat = source.stat()
    destination.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    if copy_mode == COPY_MODE_REQUIRED_CLONE and source_stat.st_size >= CLONE_THRESHOLD_BYTES:
        clone_regular_file(source, destination, label)
        record_regular_copy(copy_report, "clonefile")
    else:
        shutil.copyfile(source, destination)
        record_regular_copy(copy_report, "byte_copy")
    os.chmod(destination, stat.S_IMODE(source_stat.st_mode) & 0o777 or 0o644)


def copy_entry(
    source: Path,
    target: Path,
    source_root: Path,
    label: str,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    copy_mode = validate_copy_mode(copy_mode)
    if source.is_symlink():
        target_text = ensure_relative_target(source, source_root, label)
        target.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        os.symlink(target_text, target)
        return
    mode = source.stat().st_mode
    if stat.S_ISDIR(mode):
        target.mkdir(mode=0o755, parents=False, exist_ok=False)
        for child in sorted(source.iterdir(), key=lambda item: item.name):
            copy_entry(child, target / child.name, source_root, label, copy_mode, copy_report)
        os.chmod(target, 0o755)
        return
    if not stat.S_ISREG(mode):
        fail(f"{label} contains an unsupported special file: {source}")
    copy_regular_file(source, target, label, copy_mode, copy_report)


def copy_tree_contents(
    source: Path,
    destination: Path,
    label: str,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    copy_mode = validate_copy_mode(copy_mode)
    source = directory(source, label)
    if lexists(destination):
        if destination.is_symlink() or not destination.is_dir():
            fail(f"{label} destination is not a directory: {destination}")
    else:
        destination.mkdir(mode=0o755, parents=True, exist_ok=False)
    for child in sorted(source.iterdir(), key=lambda item: item.name):
        copy_entry(child, destination / child.name, source, label, copy_mode, copy_report)


def copy_one(
    source: Path,
    destination: Path,
    label: str,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> None:
    copy_mode = validate_copy_mode(copy_mode)
    source = regular_file(source, label)
    copy_regular_file(source, destination, label, copy_mode, copy_report)


def add_provenance_file(
    source: Path,
    destination: Path,
    label: str,
    copy_mode: str = COPY_MODE_BYTE_COPY,
    copy_report: dict[str, Any] | None = None,
) -> str:
    copy_one(source, destination, label, copy_mode, copy_report)
    return sha256_file(destination)


def external_input_digest(source: Path) -> tuple[str, int, str]:
    """Hash an optional Google input without copying or installing it.

    A directory is represented by a canonical list of its regular files and
    internal relative symlinks.  The content is used only to bind guest build
    provenance to the input; no Google APK or image is copied into the
    managed runtime package.
    """
    source = absolute(source, "Google bundle")
    if not lexists(source) or source.is_symlink():
        fail(f"Google bundle must be an existing non-symlink file or directory: {source}")
    if source.is_file():
        return sha256_file(source), 1, "file"
    if not source.is_dir():
        fail(f"Google bundle is not a regular file or directory: {source}")

    records: list[dict[str, Any]] = []

    def visit(path: Path) -> None:
        if len(records) >= MAX_INVENTORY:
            fail(f"Google bundle inventory exceeds {MAX_INVENTORY} entries")
        if path.is_symlink():
            target = ensure_relative_target(path, source, "Google bundle")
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
                "sha256": sha256_file(path),
            })
            return
        fail(f"Google bundle contains an unsupported special file: {path}")

    visit(source)
    payload = json.dumps(sorted(records, key=lambda item: item["path"]), sort_keys=True, separators=(",", ":")).encode("utf-8")
    return sha256_bytes(payload), len(records), "directory"


def google_bundle_metadata(source: Path | None) -> dict[str, Any] | None:
    if source is None:
        return None
    digest, entries, kind = external_input_digest(source)
    return {
        "schema": "meomeoplayer.google-bundle-input-provenance.v1",
        "source_name": source.name,
        "source_kind": kind,
        "source_sha256": digest,
        "entry_count": entries,
        "status": "PREBAKED_IN_GUEST",
        "runtime_injected": False,
        "play_store_verified": False,
        "play_integrity_verified": False,
        "note": "Input hash only. Google components must already be prebaked by the Linux guest build.",
    }


def write_guest_wrapper(
    destination: Path,
    raw_path: str,
    raw_sha256: str,
    lock_path: str,
    lock_sha256: str,
    source_hash_path: str,
    source_hash_sha256: str,
    artifact_hash_path: str,
    artifact_hash_sha256: str,
    image_inputs_by_role: dict[str, tuple[Path, str, str]],
    boot_inputs_by_role: dict[str, tuple[Path, str, str, int | None]],
    emulator_inputs_path: str | None,
    emulator_inputs_sha256: str | None,
    app_resources_path: str,
    app_resources_sha256: str,
    wallpaper_resources_path: str | None,
    wallpaper_resources_sha256: str | None,
    safety_center_receipt_path: str,
    safety_center_receipt_sha256: str,
    safety_center_source_hashes: dict[str, str],
    quickstep_receipt_path: str | None,
    quickstep_receipt_sha256: str | None,
    quickstep_source_hashes: dict[str, str] | None,
    systemui_receipt_path: str | None,
    systemui_receipt_sha256: str | None,
    systemui_source_hashes: dict[str, str] | None,
    input_bindings: dict[str, dict[str, str]],
    google: dict[str, Any] | None,
    development_without_google: bool,
    distribution_audit_path: str | None = None,
    distribution_audit_sha256: str | None = None,
    statusbar_battery_receipt_path: str | None = None,
    statusbar_battery_receipt_sha256: str | None = None,
    statusbar_battery_source_hashes: dict[str, str] | None = None,
    compact_notification_width_receipt_path: str | None = None,
    compact_notification_width_receipt_sha256: str | None = None,
    compact_notification_width_source_hashes: dict[str, str] | None = None,
    compact_notification_scroll_receipt_path: str | None = None,
    compact_notification_scroll_receipt_sha256: str | None = None,
    compact_notification_scroll_source_hashes: dict[str, str] | None = None,
    permission_dialog_receipt_path: str | None = None,
    permission_dialog_receipt_sha256: str | None = None,
    permission_dialog_source_hashes: dict[str, str] | None = None,
    volume_panel_receipt_path: str | None = None,
    volume_panel_receipt_sha256: str | None = None,
    volume_panel_source_hashes: dict[str, str] | None = None,
    gfxstream_process_metadata_receipt_path: str | None = None,
    gfxstream_process_metadata_receipt_sha256: str | None = None,
    gfxstream_process_metadata_source_hashes: dict[str, str] | None = None,
    renderengine_context_priority_receipt_path: str | None = None,
    renderengine_context_priority_receipt_sha256: str | None = None,
    renderengine_context_priority_source_hashes: dict[str, str] | None = None,
    system_apps_modernization_receipt_path: str | None = None,
    system_apps_modernization_receipt_sha256: str | None = None,
    system_apps_modernization_source_hashes: dict[str, str] | None = None,
    system_apps_ui_patches_receipt_path: str | None = None,
    system_apps_ui_patches_receipt_sha256: str | None = None,
    system_apps_ui_patches_source_hashes: dict[str, str] | None = None,
    systemui_continuous_corners_receipt_path: str | None = None,
    systemui_continuous_corners_receipt_sha256: str | None = None,
    systemui_continuous_corners_source_hashes: dict[str, str] | None = None,
    quickstep_modern_recents_receipt_path: str | None = None,
    quickstep_modern_recents_receipt_sha256: str | None = None,
    quickstep_modern_recents_source_hashes: dict[str, str] | None = None,
    finite_qs_expansion_receipt_path: str | None = None,
    finite_qs_expansion_receipt_sha256: str | None = None,
    finite_qs_expansion_source_hashes: dict[str, str] | None = None,
    quickstep_config_preload_readiness_receipt_path: str | None = None,
    quickstep_config_preload_readiness_receipt_sha256: str | None = None,
    quickstep_config_preload_readiness_source_hashes: dict[str, str] | None = None,
    wms_boot_lock_receipt_path: str | None = None,
    wms_boot_lock_receipt_sha256: str | None = None,
    wms_boot_lock_source_hashes: dict[str, str] | None = None,
    systemui_compact_qs_footer_receipt_path: str | None = None,
    systemui_compact_qs_footer_receipt_sha256: str | None = None,
    systemui_compact_qs_footer_source_hashes: dict[str, str] | None = None,
    quickstep_landscape_recents_balance_receipt_path: str | None = None,
    quickstep_landscape_recents_balance_receipt_sha256: str | None = None,
    quickstep_landscape_recents_balance_source_hashes: dict[str, str] | None = None,
    quickstep_landscape_recents_diagnostics_receipt_path: str | None = None,
    quickstep_landscape_recents_diagnostics_receipt_sha256: str | None = None,
    quickstep_landscape_recents_diagnostics_source_hashes: dict[str, str] | None = None,
) -> None:
    images = {
        role: {
            "package_path": "system-images/android-36/meomeo/arm64-v8a/" + filename,
            "source_name": source.name,
            "sha256": digest,
            "format": source_kind,
        }
        for role, filename in (("kernel", "kernel-ranchu"), ("ramdisk", "ramdisk.img"), ("system", "system.img"), ("vendor", "vendor.img"), ("userdata", "userdata.img"))
        for source, digest, source_kind in [image_inputs_by_role[role]]
    }
    wrapper: dict[str, Any] = {
        "schema": GUEST_WRAPPER_SCHEMA,
        "product": PRODUCT,
        "product_id": PRODUCT_ID,
        "variant": VARIANT,
        "abi": ABI,
        "api_level": API_LEVEL,
        "source_tag": AOSP_TAG,
        "manifest_commit": AOSP_MANIFEST_COMMIT,
        "goldfish_commit": AOSP_GOLDFISH_COMMIT,
        "raw_build_provenance_path": raw_path,
        "raw_build_provenance_sha256": raw_sha256,
        "locked_manifest_path": lock_path,
        "locked_manifest_sha256": lock_sha256,
        "source_hashes_path": source_hash_path,
        "source_hashes_sha256": source_hash_sha256,
        "artifact_hashes_path": artifact_hash_path,
        "artifact_hashes_sha256": artifact_hash_sha256,
        "emulator_inputs_path": emulator_inputs_path,
        "emulator_inputs_sha256": emulator_inputs_sha256,
        "app_resources_path": app_resources_path,
        "app_resources_sha256": app_resources_sha256,
        "safety_center_patch": {
            "receipt_path": safety_center_receipt_path,
            "receipt_sha256": safety_center_receipt_sha256,
            "source_hashes": safety_center_source_hashes,
        },
        # Recorded Linux paths stay in the raw text provenance.  This
        # additional role map records the exact package-relative file each
        # validated input was relocated to without changing the v1 wrapper
        # schema or making the loader follow host paths.
        "input_bindings": input_bindings,
        # The system image role identifies the export format.  ``userdata``
        # intentionally comes from the product artifact inventory for the
        # canonical export, so deriving this from every role would mislabel a
        # valid AOSP emulator export as a prevalidated fallback.
        "image_format": image_inputs_by_role["system"][2],
        "images": images,
        "boot_inputs": {
            role: {
                "package_path": "system-images/android-36/meomeo/arm64-v8a/" + ("data" if role == "data" else next(destination for input_role, _source, destination in HARD_BOOT_FILE_SPECS if input_role == role)),
                "source_name": source.name,
                "sha256": digest,
                "format": source_kind,
                **({"entry_count": entry_count} if entry_count is not None else {}),
            }
            for role, (source, digest, source_kind, entry_count) in boot_inputs_by_role.items()
        },
        "root_route": "meomeorootd broker with su client; runtime root validation pending",
        "root_service": "meomeorootd",
        "root_client": "su",
        "google_bundle_status": "PREBAKED_IN_GUEST" if google is not None else "NOT_PROVIDED",
        "google_bundle_sha256": google["source_sha256"] if google is not None else None,
        "development_without_google": development_without_google,
        "play_store": False,
        "play_integrity": False,
    }
    if distribution_audit_path is not None or distribution_audit_sha256 is not None:
        if google is not None:
            fail("AOSP-only distribution audit is only valid for a Google-free package")
        if distribution_audit_path != f"provenance/guest/{AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME}":
            fail("AOSP-only distribution audit path is not package-relative")
        distribution_audit_sha256 = required_hash(
            distribution_audit_sha256,
            "AOSP-only distribution audit SHA-256",
        )
        wrapper["distribution_mode"] = AOSP_ONLY_DISTRIBUTION_MODE
        wrapper["google_bundle_status"] = AOSP_ONLY_GOOGLE_BUNDLE_STATUS
        wrapper["google_bundle_sha256"] = None
        wrapper["distribution_audit_path"] = distribution_audit_path
        wrapper["distribution_audit_sha256"] = distribution_audit_sha256
    if wallpaper_resources_path is not None:
        if wallpaper_resources_sha256 is None:
            fail("wallpaper resource proof path is present without its SHA-256")
        wrapper["wallpaper_resources_path"] = wallpaper_resources_path
        wrapper["wallpaper_resources_sha256"] = wallpaper_resources_sha256
    if quickstep_receipt_path is not None:
        if quickstep_receipt_sha256 is None or quickstep_source_hashes is None:
            fail("Quickstep navigation patch receipt is missing its hash bindings")
        wrapper["quickstep_navigation_patch"] = {
            "receipt_path": quickstep_receipt_path,
            "receipt_sha256": quickstep_receipt_sha256,
            "source_hashes": quickstep_source_hashes,
        }
    elif quickstep_receipt_sha256 is not None or quickstep_source_hashes is not None:
        fail("Quickstep navigation patch hash bindings require a receipt path")
    if systemui_receipt_path is not None:
        if systemui_receipt_sha256 is None or systemui_source_hashes is None:
            fail("SystemUI compact QS patch receipt is missing its hash bindings")
        wrapper["systemui_compact_qs_patch"] = {
            "receipt_path": systemui_receipt_path,
            "receipt_sha256": systemui_receipt_sha256,
            "source_hashes": systemui_source_hashes,
        }
    elif systemui_receipt_sha256 is not None or systemui_source_hashes is not None:
        fail("SystemUI compact QS patch hash bindings require a receipt path")
    if statusbar_battery_receipt_path is not None:
        if statusbar_battery_receipt_sha256 is None or statusbar_battery_source_hashes is None:
            fail("SystemUI status-bar battery patch receipt is missing its hash bindings")
        wrapper["systemui_statusbar_battery_patch"] = {
            "receipt_path": statusbar_battery_receipt_path,
            "receipt_sha256": statusbar_battery_receipt_sha256,
            "source_hashes": statusbar_battery_source_hashes,
        }
    elif statusbar_battery_receipt_sha256 is not None or statusbar_battery_source_hashes is not None:
        fail("SystemUI status-bar battery patch hash bindings require a receipt path")
    if compact_notification_width_receipt_path is not None:
        if (
            compact_notification_width_receipt_sha256 is None
            or compact_notification_width_source_hashes is None
        ):
            fail(
                "SystemUI compact notification-width patch receipt is missing its "
                "hash bindings"
            )
        wrapper["systemui_compact_notification_width_patch"] = {
            "receipt_path": compact_notification_width_receipt_path,
            "receipt_sha256": compact_notification_width_receipt_sha256,
            "source_hashes": compact_notification_width_source_hashes,
        }
    elif (
        compact_notification_width_receipt_sha256 is not None
        or compact_notification_width_source_hashes is not None
    ):
        fail(
            "SystemUI compact notification-width patch hash bindings require a "
            "receipt path"
        )
    if compact_notification_scroll_receipt_path is not None:
        if (
            compact_notification_scroll_receipt_sha256 is None
            or compact_notification_scroll_source_hashes is None
        ):
            fail(
                "SystemUI compact notification-scroll patch receipt is missing its "
                "hash bindings"
            )
        wrapper["systemui_compact_notification_scroll_patch"] = {
            "receipt_path": compact_notification_scroll_receipt_path,
            "receipt_sha256": compact_notification_scroll_receipt_sha256,
            "source_hashes": compact_notification_scroll_source_hashes,
        }
    elif (
        compact_notification_scroll_receipt_sha256 is not None
        or compact_notification_scroll_source_hashes is not None
    ):
        fail(
            "SystemUI compact notification-scroll patch hash bindings require a "
            "receipt path"
        )
    if permission_dialog_receipt_path is not None:
        if permission_dialog_receipt_sha256 is None or permission_dialog_source_hashes is None:
            fail("Permission dialog patch receipt is missing its hash bindings")
        wrapper["permission_dialog_patch"] = {
            "receipt_path": permission_dialog_receipt_path,
            "receipt_sha256": permission_dialog_receipt_sha256,
            "source_hashes": permission_dialog_source_hashes,
        }
    elif permission_dialog_receipt_sha256 is not None or permission_dialog_source_hashes is not None:
        fail("Permission dialog patch hash bindings require a receipt path")
    if volume_panel_receipt_path is not None:
        if volume_panel_receipt_sha256 is None or volume_panel_source_hashes is None:
            fail("SystemUI Volume Panel patch receipt is missing its hash bindings")
        wrapper["systemui_volume_panel_patch"] = {
            "receipt_path": volume_panel_receipt_path,
            "receipt_sha256": volume_panel_receipt_sha256,
            "source_hashes": volume_panel_source_hashes,
        }
    elif volume_panel_receipt_sha256 is not None or volume_panel_source_hashes is not None:
        fail("SystemUI Volume Panel patch hash bindings require a receipt path")
    if gfxstream_process_metadata_receipt_path is not None:
        if (
            gfxstream_process_metadata_receipt_sha256 is None
            or gfxstream_process_metadata_source_hashes is None
        ):
            fail("gfxstream process-metadata receipt is missing its hash bindings")
        wrapper["gfxstream_process_metadata_patch"] = {
            "receipt_path": gfxstream_process_metadata_receipt_path,
            "receipt_sha256": gfxstream_process_metadata_receipt_sha256,
            "source_hashes": gfxstream_process_metadata_source_hashes,
        }
    elif (
        gfxstream_process_metadata_receipt_sha256 is not None
        or gfxstream_process_metadata_source_hashes is not None
    ):
        fail("gfxstream process-metadata hash bindings require a receipt path")
    if renderengine_context_priority_receipt_path is not None:
        if (
            renderengine_context_priority_receipt_sha256 is None
            or renderengine_context_priority_source_hashes is None
        ):
            fail("RenderEngine context-priority receipt is missing its hash bindings")
        wrapper["renderengine_context_priority_patch"] = {
            "receipt_path": renderengine_context_priority_receipt_path,
            "receipt_sha256": renderengine_context_priority_receipt_sha256,
            "source_hashes": renderengine_context_priority_source_hashes,
        }
    elif (
        renderengine_context_priority_receipt_sha256 is not None
        or renderengine_context_priority_source_hashes is not None
    ):
        fail("RenderEngine context-priority hash bindings require a receipt path")
    if system_apps_modernization_receipt_path is not None:
        if (
            system_apps_modernization_receipt_sha256 is None
            or system_apps_modernization_source_hashes is None
        ):
            fail("stock app modernization receipt is missing its hash bindings")
        wrapper["system_apps_modernization"] = {
            "receipt_path": system_apps_modernization_receipt_path,
            "receipt_sha256": system_apps_modernization_receipt_sha256,
            "source_hashes": system_apps_modernization_source_hashes,
        }
    elif (
        system_apps_modernization_receipt_sha256 is not None
        or system_apps_modernization_source_hashes is not None
    ):
        fail("stock app modernization hash bindings require a receipt path")
    if system_apps_ui_patches_receipt_path is not None:
        if (
            system_apps_ui_patches_receipt_sha256 is None
            or system_apps_ui_patches_source_hashes is None
        ):
            fail("stock app UI patch receipt is missing its hash bindings")
        wrapper["system_apps_ui_patches"] = {
            "receipt_path": system_apps_ui_patches_receipt_path,
            "receipt_sha256": system_apps_ui_patches_receipt_sha256,
            "source_hashes": system_apps_ui_patches_source_hashes,
        }
    elif (
        system_apps_ui_patches_receipt_sha256 is not None
        or system_apps_ui_patches_source_hashes is not None
    ):
        fail("stock app UI patch hash bindings require a receipt path")
    if systemui_continuous_corners_receipt_path is not None:
        if (
            systemui_continuous_corners_receipt_sha256 is None
            or systemui_continuous_corners_source_hashes is None
        ):
            fail(
                "SystemUI continuous-corners patch receipt is missing its hash "
                "bindings"
            )
        wrapper["systemui_continuous_corners_patch"] = {
            "receipt_path": systemui_continuous_corners_receipt_path,
            "receipt_sha256": systemui_continuous_corners_receipt_sha256,
            "source_hashes": systemui_continuous_corners_source_hashes,
        }
    elif (
        systemui_continuous_corners_receipt_sha256 is not None
        or systemui_continuous_corners_source_hashes is not None
    ):
        fail(
            "SystemUI continuous-corners patch hash bindings require a receipt path"
        )
    if systemui_compact_qs_footer_receipt_path is not None:
        if (
            systemui_compact_qs_footer_receipt_sha256 is None
            or systemui_compact_qs_footer_source_hashes is None
        ):
            fail(
                "SystemUI compact QS footer patch receipt is missing its hash "
                "bindings"
            )
        wrapper["systemui_compact_qs_footer_patch"] = {
            "receipt_path": systemui_compact_qs_footer_receipt_path,
            "receipt_sha256": systemui_compact_qs_footer_receipt_sha256,
            "source_hashes": systemui_compact_qs_footer_source_hashes,
        }
    elif (
        systemui_compact_qs_footer_receipt_sha256 is not None
        or systemui_compact_qs_footer_source_hashes is not None
    ):
        fail(
            "SystemUI compact QS footer patch hash bindings require a receipt path"
        )
    if quickstep_modern_recents_receipt_path is not None:
        if (
            quickstep_modern_recents_receipt_sha256 is None
            or quickstep_modern_recents_source_hashes is None
        ):
            fail(
                "Quickstep modern Recents patch receipt is missing its hash "
                "bindings"
            )
        wrapper["quickstep_modern_recents_patch"] = {
            "receipt_path": quickstep_modern_recents_receipt_path,
            "receipt_sha256": quickstep_modern_recents_receipt_sha256,
            "source_hashes": quickstep_modern_recents_source_hashes,
        }
    elif (
        quickstep_modern_recents_receipt_sha256 is not None
        or quickstep_modern_recents_source_hashes is not None
    ):
        fail(
            "Quickstep modern Recents patch hash bindings require a receipt path"
        )
    if quickstep_landscape_recents_balance_receipt_path is not None:
        if (
            quickstep_landscape_recents_balance_receipt_sha256 is None
            or quickstep_landscape_recents_balance_source_hashes is None
        ):
            fail(
                "Quickstep landscape Recents balance patch receipt is missing its "
                "hash bindings"
            )
        wrapper["quickstep_landscape_recents_balance_patch"] = {
            "receipt_path": quickstep_landscape_recents_balance_receipt_path,
            "receipt_sha256": quickstep_landscape_recents_balance_receipt_sha256,
            "source_hashes": quickstep_landscape_recents_balance_source_hashes,
        }
    elif (
        quickstep_landscape_recents_balance_receipt_sha256 is not None
        or quickstep_landscape_recents_balance_source_hashes is not None
    ):
        fail(
            "Quickstep landscape Recents balance patch hash bindings require a receipt path"
        )
    if quickstep_landscape_recents_diagnostics_receipt_path is not None:
        if (
            quickstep_landscape_recents_diagnostics_receipt_sha256 is None
            or quickstep_landscape_recents_diagnostics_source_hashes is None
        ):
            fail(
                "Quickstep landscape Recents diagnostics patch receipt is missing its "
                "hash bindings"
            )
        wrapper["quickstep_landscape_recents_diagnostics_patch"] = {
            "receipt_path": quickstep_landscape_recents_diagnostics_receipt_path,
            "receipt_sha256": quickstep_landscape_recents_diagnostics_receipt_sha256,
            "source_hashes": quickstep_landscape_recents_diagnostics_source_hashes,
        }
    elif (
        quickstep_landscape_recents_diagnostics_receipt_sha256 is not None
        or quickstep_landscape_recents_diagnostics_source_hashes is not None
    ):
        fail(
            "Quickstep landscape Recents diagnostics patch hash bindings require a receipt path"
        )
    if finite_qs_expansion_receipt_path is not None:
        if (
            finite_qs_expansion_receipt_sha256 is None
            or finite_qs_expansion_source_hashes is None
        ):
            fail(
                "SystemUI finite QS expansion patch receipt is missing its hash "
                "bindings"
            )
        wrapper["systemui_finite_qs_expansion_patch"] = {
            "receipt_path": finite_qs_expansion_receipt_path,
            "receipt_sha256": finite_qs_expansion_receipt_sha256,
            "source_hashes": finite_qs_expansion_source_hashes,
        }
    elif (
        finite_qs_expansion_receipt_sha256 is not None
        or finite_qs_expansion_source_hashes is not None
    ):
        fail(
            "SystemUI finite QS expansion patch hash bindings require a receipt path"
        )
    if quickstep_config_preload_readiness_receipt_path is not None:
        if (
            quickstep_config_preload_readiness_receipt_sha256 is None
            or quickstep_config_preload_readiness_source_hashes is None
        ):
            fail(
                "Quickstep config preload readiness patch receipt is missing its hash "
                "bindings"
            )
        wrapper["quickstep_config_preload_readiness_patch"] = {
            "receipt_path": quickstep_config_preload_readiness_receipt_path,
            "receipt_sha256": quickstep_config_preload_readiness_receipt_sha256,
            "source_hashes": quickstep_config_preload_readiness_source_hashes,
        }
    elif (
        quickstep_config_preload_readiness_receipt_sha256 is not None
        or quickstep_config_preload_readiness_source_hashes is not None
    ):
        fail(
            "Quickstep config preload readiness patch hash bindings require a receipt path"
        )
    if wms_boot_lock_receipt_path is not None:
        if wms_boot_lock_receipt_sha256 is None or wms_boot_lock_source_hashes is None:
            fail("WMS boot-lock patch receipt is missing its hash bindings")
        wrapper["wms_boot_lock_patch"] = {
            "receipt_path": wms_boot_lock_receipt_path,
            "receipt_sha256": wms_boot_lock_receipt_sha256,
            "source_hashes": wms_boot_lock_source_hashes,
        }
    elif wms_boot_lock_receipt_sha256 is not None or wms_boot_lock_source_hashes is not None:
        fail("WMS boot-lock patch hash bindings require a receipt path")
    if google is not None:
        wrapper["google_bundle_input"] = google
    write_json_atomic(destination, wrapper)


def write_host_wrapper(
    destination: Path,
    source_path: str,
    source_sha256: str,
    pinned_path: str,
    pinned_sha256: str,
    build_path: str,
    build_sha256: str,
    receipt_path: str,
    engine_sha256: str,
    archive_sha256: str,
) -> None:
    write_json_atomic(destination, {
        "schema": HOST_WRAPPER_SCHEMA,
        "product": PRODUCT,
        "source_schema": HOST_SOURCE_SCHEMA,
        "source_path": source_path,
        "source_sha256": source_sha256,
        "pinned_manifest_path": pinned_path,
        "pinned_manifest_sha256": pinned_sha256,
        "build_provenance_path": build_path,
        "build_provenance_sha256": build_sha256,
        "engine_receipt_path": receipt_path,
        "engine_path": "emulator/emulator",
        "engine_sha256": engine_sha256,
        "archive_sha256": archive_sha256,
        "target": "darwin_aarch64",
        "configuration": "release",
        "sdk_binary_copy": False,
        "custom_guest_built": False,
        "play_store": False,
        "play_integrity": False,
    })


def inventory(root: Path) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    for current, dirs, files in os.walk(root, topdown=True, followlinks=False):
        current_path = Path(current)
        dirs[:] = sorted(dirs)
        files[:] = sorted(files)
        for name in list(dirs) + list(files):
            path = current_path / name
            relative = path.relative_to(root).as_posix()
            if relative == "system.json":
                continue
            if path.is_symlink():
                target = os.readlink(path)
                ensure_relative_target(path, root, "package")
                target_bytes = target.encode("utf-8")
                entries.append({"path": relative, "kind": "symlink", "size": len(target_bytes), "sha256": sha256_bytes(target_bytes), "target": target})
            elif path.is_file():
                entries.append({"path": relative, "kind": "regular", "size": path.stat().st_size, "sha256": sha256_file(path)})
            elif path.is_dir():
                continue
            else:
                fail(f"package contains an unsupported special file: {path}")
            if len(entries) > MAX_INVENTORY:
                fail(f"package inventory exceeds {MAX_INVENTORY} entries")
    return sorted(entries, key=lambda item: item["path"])


def write_json_atomic(path: Path, value: dict[str, Any]) -> None:
    payload = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode("utf-8")
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(payload)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        os.chmod(path, 0o600)
    except Exception:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def default_output(release_id: str) -> Path:
    return Path.home() / "Library" / "Developer" / "MeoMeoPlayer" / "ManagedAndroid" / f"meomeo-system-{release_id}"


def acquire_output_lock(output: Path) -> Path:
    parent = output.parent
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(parent, 0o700)
    lock = parent / f".{output.name}.packaging.lock"
    try:
        descriptor = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.write(descriptor, f"pid={os.getpid()}\n".encode("utf-8"))
        os.close(descriptor)
    except FileExistsError:
        fail(f"another package operation owns the output lock: {lock}")
    except OSError as exc:
        fail(f"could not create package lock {lock}: {exc}")
    return lock


def release_lock(lock: Path) -> None:
    try:
        lock.unlink()
    except FileNotFoundError:
        pass


def make_release_id(value: str | None) -> str:
    if value:
        if not SAFE_RELEASE_RE.fullmatch(value):
            fail(f"release ID contains unsafe characters: {value!r}")
        return value
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    return f"{stamp}-{uuid.uuid4().hex[:12]}"


def load_managed_package_validator() -> Any:
    """Load the full managed-package validator used by guest composition."""

    validator_path = Path(__file__).resolve().with_name(
        "validate-managed-guest-upgrade-clone.py"
    )
    spec = importlib.util.spec_from_file_location(
        "meomeo_managed_package_validator", validator_path
    )
    if spec is None or spec.loader is None:
        fail(f"could not load managed package validator: {validator_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    try:
        spec.loader.exec_module(module)
    except Exception as error:
        sys.modules.pop(spec.name, None)
        fail(f"could not initialize managed package validator: {error}")
    return module


def non_guest_inventory(entries: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Return package inventory entries owned by the reusable host layer."""

    guest_prefixes = ("system-images/", "provenance/guest/")
    return [
        dict(entry)
        for entry in entries
        if isinstance(entry.get("path"), str)
        and not entry["path"].startswith(guest_prefixes)
    ]


def managed_host_snapshot(info: dict[str, Any]) -> dict[str, Any]:
    return {
        "path": info["path"],
        "manifest_sha256": info["manifest_sha256"],
        "non_guest_inventory": non_guest_inventory(info["inventory"]),
    }


def validate_managed_host_system(path: Path) -> tuple[Any, dict[str, Any]]:
    """Require a complete, validated managed package as the reusable host."""

    validator = load_managed_package_validator()
    try:
        info = validator.validate_package(path, "managed host system")
    except Exception as error:
        fail(f"host system failed managed-package validation: {error}")
    expected = {
        "product": PRODUCT,
        "product_id": PRODUCT_ID,
        "variant": VARIANT,
        "abi": ABI,
        "api_level": API_LEVEL,
    }
    for field, value in expected.items():
        if info["identity"].get(field) != value:
            fail(
                f"host system {field} must be {value!r}; "
                f"got {info['identity'].get(field)!r}"
            )
    adb = regular_file(path / "platform-tools" / "adb", "host system platform-tools/adb")
    if not os.access(adb, os.X_OK):
        fail("host system platform-tools/adb is not executable")
    return validator, info


def validate_guest_host_family(
    host_info: dict[str, Any], guest_fields: dict[str, str]
) -> None:
    """Keep the fresh guest on the validated host package's Android lineage."""

    host_guest = host_info["guest_provenance"]
    for field in ("source_tag", "manifest_commit", "goldfish_commit"):
        host_value = host_guest.get(field)
        guest_value = guest_fields.get(field)
        if not isinstance(host_value, str) or not isinstance(guest_value, str):
            fail(f"host/guest family is missing {field}")
        if host_value != guest_value:
            fail(
                f"host/guest Android family mismatch for {field}: "
                f"{host_value!r} != {guest_value!r}"
            )


def copy_managed_host_layer(
    source_root: Path,
    destination_root: Path,
    copy_mode: str,
    copy_report: dict[str, Any],
) -> None:
    """Copy all validated non-guest package entries without rewriting them."""

    source_root = directory(source_root, "managed host system")
    if destination_root.is_symlink() or not destination_root.is_dir():
        fail("managed host destination must be an existing staging directory")
    guest_prefixes = ("system-images/", "provenance/guest/")

    def copy_entry_without_guest(source: Path) -> None:
        relative = source.relative_to(source_root).as_posix()
        if relative == "system.json" or relative.startswith(guest_prefixes):
            return
        destination = destination_root / relative
        if source.is_symlink() or not source.is_dir():
            copy_entry(
                source,
                destination,
                source_root,
                "managed host system",
                copy_mode,
                copy_report,
            )
            return
        mode = stat.S_IMODE(source.stat().st_mode) & 0o777 or 0o755
        destination.mkdir(mode=mode, parents=True, exist_ok=False)
        for child in sorted(source.iterdir(), key=lambda item: item.name):
            copy_entry_without_guest(child)
        os.chmod(destination, mode)

    for child in sorted(source_root.iterdir(), key=lambda item: item.name):
        copy_entry_without_guest(child)


def package(args: argparse.Namespace) -> Path:
    release_id = make_release_id(args.release_id)
    copy_mode = validate_copy_mode(getattr(args, "copy_mode", COPY_MODE_BYTE_COPY))
    output = absolute(args.output or default_output(release_id), "package output")
    if under_documents(output):
        fail(f"package output must be outside Documents: {output}")
    if lexists(output):
        fail(f"package output already exists; creation is create-only: {output}")
    lock = acquire_output_lock(output)
    staging: Path | None = None
    copy_report = new_copy_strategy_report(copy_mode)
    try:
        guest_product = directory(absolute(args.guest_product_out, "guest product output"), "guest product output")
        engine_receipt_path: Path | None = None
        host_receipt: dict[str, Any] | None = None
        host_package_path: Path | None = None
        host_validator: Any | None = None
        host_package_info: dict[str, Any] | None = None
        host_package_before: dict[str, Any] | None = None
        if getattr(args, "host_system", None) is not None:
            if getattr(args, "platform_tools", None) is not None:
                fail("--platform-tools is supplied by --host-system and cannot be passed separately")
            host_package_path = directory(
                absolute(args.host_system, "managed host system"),
                "managed host system",
            )
            if is_within(output, host_package_path) or is_within(host_package_path, output):
                fail(f"package output overlaps managed host system: {output} / {host_package_path}")
            if is_within(output, guest_product) or is_within(guest_product, output):
                fail(f"package output overlaps guest product output: {output} / {guest_product}")
            if is_within(host_package_path, guest_product) or is_within(guest_product, host_package_path):
                fail(f"managed host system overlaps guest product output: {host_package_path} / {guest_product}")
            host_validator, host_package_info = validate_managed_host_system(host_package_path)
            host_package_before = managed_host_snapshot(host_package_info)
            platform_tools = directory(host_package_path / "platform-tools", "host platform-tools")
        else:
            receipt_value = getattr(args, "engine_receipt", None)
            if receipt_value is None:
                fail("either --engine-receipt or --host-system is required")
            tools_value = getattr(args, "platform_tools", None)
            if tools_value is None:
                fail("--platform-tools is required with --engine-receipt")
            engine_receipt_path = absolute(receipt_value, "Android engine receipt")
            platform_tools = directory(absolute(tools_value, "platform-tools"), "platform-tools")
            host_receipt = validate_host_receipt(engine_receipt_path)
        google_source = absolute(args.google_bundle, "Google bundle") if args.google_bundle else None
        if google_source is None and not args.development_without_google and not args.aosp_only:
            fail("normal MeoMeo Android packages require --google-bundle from the same Linux guest build; use --aosp-only for an explicit Google-free release or --development-without-google only for engineering")
        if google_source is not None and (args.development_without_google or args.aosp_only):
            fail("--google-bundle cannot be combined with --aosp-only or --development-without-google")
        if args.development_without_google and args.aosp_only:
            fail("--development-without-google and --aosp-only are mutually exclusive")
        google = google_bundle_metadata(google_source)
        guest_path, guest_fields, guest_sha = require_guest_provenance(
            guest_product,
            args.guest_provenance,
            google["source_sha256"] if google is not None else None,
            aosp_only=args.aosp_only,
        )
        if host_package_info is not None:
            validate_guest_host_family(host_package_info, guest_fields)
        wallpaper_proof_recorded = "wallpaper_resources" in guest_fields
        lock_path, source_hash_path, artifact_hash_path, artifact_hashes, app_resources_path, wallpaper_resources_path = require_guest_supporting_provenance(
            guest_product,
            args,
            wallpaper_required=wallpaper_proof_recorded,
        )
        aosp_only_audit_path: Path | None = None
        aosp_only_audit_sha256: str | None = None
        _app_resources_path, _app_resources_sha256, _app_resources = validate_app_resource_proof(
            app_resources_path,
            guest_fields.get("app_resources_sha256"),
        )
        _wallpaper_resources_path = None
        _wallpaper_resources_sha256 = None
        if wallpaper_resources_path is not None:
            _wallpaper_resources_path, _wallpaper_resources_sha256, _wallpaper_resources = validate_wallpaper_resource_proof(
                wallpaper_resources_path,
                guest_fields.get("wallpaper_resources_sha256"),
            )
        guest_source_records = parse_guest_source_inventory(source_hash_path)
        browser_source_recorded = bool(
            GUEST_BROWSER_SOURCE_ROLES & set(guest_source_records)
        )
        shared_ui_source_recorded = bool(
            GUEST_UI_SOURCE_ROLES & set(guest_source_records)
        )
        browser_proof_recorded = "browser" in _app_resources.get("apps", {})
        if browser_source_recorded != browser_proof_recorded:
            fail(
                "guest browser source inventory and compiled APK proof must be "
                "present together"
            )
        if browser_source_recorded != shared_ui_source_recorded:
            fail(
                "guest shared MeoMeoUI source inventory and browser source "
                "inventory must be present together"
            )
        quickstep_source_recorded = bool(QUICKSTEP_SOURCE_ROLES & set(guest_source_records))
        quickstep_provenance_recorded = "quickstep_navigation_patch_report_export" in guest_fields
        if quickstep_source_recorded != quickstep_provenance_recorded:
            fail(
                "guest Quickstep navigation source inventory and provenance "
                "records must be present together"
            )
        quickstep_modern_recents_source_recorded = bool(
            QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES & set(guest_source_records)
        )
        quickstep_modern_recents_provenance_recorded = (
            "quickstep_modern_recents_patch_report_export" in guest_fields
        )
        if (
            quickstep_modern_recents_source_recorded
            != quickstep_modern_recents_provenance_recorded
        ):
            fail(
                "guest Quickstep modern Recents source inventory and provenance "
                "records must be present together"
            )
        quickstep_landscape_recents_balance_source_recorded = bool(
            QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES
            & set(guest_source_records)
        )
        quickstep_landscape_recents_balance_provenance_recorded = (
            "quickstep_landscape_recents_balance_patch_report_export" in guest_fields
        )
        if (
            quickstep_landscape_recents_balance_source_recorded
            != quickstep_landscape_recents_balance_provenance_recorded
        ):
            fail(
                "guest Quickstep landscape Recents balance source inventory and "
                "provenance records must be present together"
            )
        quickstep_landscape_recents_diagnostics_source_recorded = bool(
            QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES
            & set(guest_source_records)
        )
        quickstep_landscape_recents_diagnostics_provenance_recorded = (
            "quickstep_landscape_recents_diagnostics_patch_report_export" in guest_fields
        )
        if (
            quickstep_landscape_recents_diagnostics_source_recorded
            != quickstep_landscape_recents_diagnostics_provenance_recorded
        ):
            fail(
                "guest Quickstep landscape Recents diagnostics source inventory and "
                "provenance records must be present together"
            )
        if (
            quickstep_landscape_recents_diagnostics_source_recorded
            and not quickstep_landscape_recents_balance_source_recorded
        ):
            fail(
                "guest Quickstep landscape Recents diagnostics contract requires "
                "the complete landscape Recents balance prerequisite"
            )
        quickstep_config_preload_readiness_source_recorded = bool(
            QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES & set(guest_source_records)
        )
        quickstep_config_preload_readiness_provenance_recorded = (
            "quickstep_config_preload_readiness_patch_report_export" in guest_fields
        )
        if (
            quickstep_config_preload_readiness_source_recorded
            != quickstep_config_preload_readiness_provenance_recorded
        ):
            fail(
                "guest Quickstep config preload readiness source inventory and provenance "
                "records must be present together"
            )
        if quickstep_config_preload_readiness_source_recorded and not quickstep_source_recorded:
            fail(
                "guest Quickstep config preload readiness contract requires the "
                "complete hidden-navigation prerequisite"
            )
        systemui_source_recorded = bool(
            SYSTEMUI_COMPACT_QS_SOURCE_ROLES & set(guest_source_records)
        )
        systemui_provenance_recorded = (
            "systemui_compact_qs_patch_report_export" in guest_fields
        )
        if systemui_source_recorded != systemui_provenance_recorded:
            fail(
                "guest SystemUI compact QS source inventory and provenance "
                "records must be present together"
            )
        compact_qs_provenance_source_recorded = (
            SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE in guest_source_records
        )
        compact_qs_provenance_recorded = (
            "systemui_compact_qs_provenance_sha256" in guest_fields
        )
        if compact_qs_provenance_source_recorded and not systemui_source_recorded:
            fail(
                "guest SystemUI compact QS provenance cannot be recorded without "
                "the compact QS source contract"
            )
        if compact_qs_provenance_source_recorded != compact_qs_provenance_recorded:
            fail(
                "guest SystemUI compact QS provenance source inventory and provenance "
                "records must be present together"
            )
        continuous_corners_source_recorded = bool(
            SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES & set(guest_source_records)
        )
        continuous_corners_provenance_recorded = (
            "systemui_continuous_corners_patch_report_export" in guest_fields
        )
        if continuous_corners_source_recorded != continuous_corners_provenance_recorded:
            fail(
                "guest SystemUI continuous-corners source inventory and provenance "
                "records must be present together"
            )
        compact_qs_footer_source_recorded = bool(
            SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES & set(guest_source_records)
        )
        compact_qs_footer_provenance_recorded = (
            "systemui_compact_qs_footer_patch_report_export" in guest_fields
        )
        if compact_qs_footer_source_recorded != compact_qs_footer_provenance_recorded:
            fail(
                "guest SystemUI compact QS footer source inventory and provenance "
                "records must be present together"
            )
        if compact_qs_footer_source_recorded and not continuous_corners_source_recorded:
            fail(
                "guest SystemUI compact QS footer contract requires the complete "
                "continuous-corners prerequisite"
            )
        battery_source_recorded = bool(
            SYSTEMUI_STATUSBAR_BATTERY_SOURCE_ROLES & set(guest_source_records)
        )
        battery_provenance_recorded = (
            "systemui_statusbar_battery_patch_report_export" in guest_fields
        )
        if battery_source_recorded != battery_provenance_recorded:
            fail(
                "guest SystemUI status-bar battery source inventory and provenance "
                "records must be present together"
            )
        width_source_recorded = bool(
            SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_SOURCE_ROLES & set(guest_source_records)
        )
        width_provenance_recorded = (
            "systemui_compact_notification_width_patch_report_export" in guest_fields
        )
        if width_source_recorded != width_provenance_recorded:
            fail(
                "guest SystemUI compact notification-width source inventory and "
                "provenance records must be present together"
            )
        finite_qs_expansion_source_recorded = bool(
            SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES & set(guest_source_records)
        )
        finite_qs_expansion_provenance_recorded = (
            "systemui_finite_qs_expansion_patch_report_export" in guest_fields
        )
        if (
            finite_qs_expansion_source_recorded
            != finite_qs_expansion_provenance_recorded
        ):
            fail(
                "guest SystemUI finite QS expansion source inventory and provenance "
                "records must be present together"
            )
        wms_boot_lock_source_recorded = bool(
            WMS_BOOT_LOCK_SOURCE_ROLES & set(guest_source_records)
        )
        wms_boot_lock_provenance_recorded = (
            "wms_boot_lock_patch_report_export" in guest_fields
        )
        if wms_boot_lock_source_recorded != wms_boot_lock_provenance_recorded:
            fail(
                "guest WMS boot-lock source inventory and provenance records must "
                "be present together"
            )
        scroll_source_recorded = bool(
            SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_SOURCE_ROLES & set(guest_source_records)
        )
        scroll_provenance_recorded = (
            "systemui_compact_notification_scroll_patch_report_export" in guest_fields
        )
        if scroll_source_recorded != scroll_provenance_recorded:
            fail(
                "guest SystemUI compact notification-scroll source inventory and "
                "provenance records must be present together"
            )
        permission_source_recorded = bool(
            PERMISSION_DIALOG_SOURCE_ROLES & set(guest_source_records)
        )
        permission_provenance_recorded = (
            "permission_dialog_patch_report_export" in guest_fields
        )
        if permission_source_recorded != permission_provenance_recorded:
            fail(
                "guest Permission dialog source inventory and provenance records "
                "must be present together"
            )
        volume_source_recorded = bool(
            SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES & set(guest_source_records)
        )
        volume_provenance_recorded = (
            "volume_panel_patch_report_export" in guest_fields
        )
        if volume_source_recorded != volume_provenance_recorded:
            fail(
                "guest SystemUI Volume Panel source inventory and provenance "
                "records must be present together"
            )
        gfxstream_process_source_recorded = bool(
            GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES & set(guest_source_records)
        )
        gfxstream_process_provenance_recorded = (
            "gfxstream_process_metadata_report_export" in guest_fields
        )
        if gfxstream_process_source_recorded != gfxstream_process_provenance_recorded:
            fail(
                "guest gfxstream process-metadata source inventory and provenance "
                "records must be present together"
            )
        renderengine_context_priority_source_recorded = bool(
            RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES & set(guest_source_records)
        )
        renderengine_context_priority_provenance_recorded = (
            "renderengine_context_priority_report_export" in guest_fields
        )
        if renderengine_context_priority_source_recorded != renderengine_context_priority_provenance_recorded:
            fail(
                "guest RenderEngine context-priority source inventory and provenance "
                "records must be present together"
            )
        system_apps_source_recorded = bool(
            SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES & set(guest_source_records)
        )
        system_apps_provenance_recorded = (
            "system_apps_modernization_report_export" in guest_fields
        )
        if system_apps_source_recorded != system_apps_provenance_recorded:
            fail(
                "guest stock app modernization source inventory and provenance "
                "records must be present together"
            )
        system_apps_ui_source_recorded = bool(
            SYSTEM_APPS_UI_PATCH_SOURCE_ROLES & set(guest_source_records)
        )
        system_apps_ui_provenance_recorded = (
            "system_apps_ui_patches_report_export" in guest_fields
        )
        if system_apps_ui_source_recorded != system_apps_ui_provenance_recorded:
            fail(
                "guest stock app UI patch source inventory and provenance records "
                "must be present together"
            )
        safety_center_receipt_path = named_guest_input(
            guest_product / SAFETY_CENTER_PATCH_RECEIPT_FILENAME,
            SAFETY_CENTER_PATCH_RECEIPT_FILENAME,
            "Safety Center patch receipt",
        )
        validate_safety_center_patch_receipt(
            safety_center_receipt_path,
            guest_source_records,
            artifact_hashes,
            guest_fields,
        )
        quickstep_receipt_path: Path | None = None
        quickstep_source_hashes: dict[str, str] | None = None
        if "quickstep_navigation_patch_report_export" in guest_fields:
            quickstep_receipt_path = named_guest_input(
                guest_product / QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
                QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME,
                "Quickstep navigation patch receipt",
            )
            validate_quickstep_navigation_patch_receipt(
                quickstep_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            quickstep_source_hashes = {
                "navigation": guest_source_records["navigation"],
                "quickstep-navigation-patch-script": guest_source_records[
                    "quickstep-navigation-patch-script"
                ],
                "quickstep-navigation-patch": guest_source_records[
                    "quickstep-navigation-patch"
                ],
                "quickstep-navigation-patch-report": guest_source_records[
                    "quickstep-navigation-patch-report"
                ],
                "quickstep-navigation-patch-report-export": guest_source_records[
                    "quickstep-navigation-patch-report-export"
                ],
            }
        quickstep_modern_recents_receipt_path: Path | None = None
        quickstep_modern_recents_source_hashes: dict[str, str] | None = None
        if "quickstep_modern_recents_patch_report_export" in guest_fields:
            quickstep_modern_recents_receipt_path = named_guest_input(
                guest_product / QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME,
                QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME,
                "Quickstep modern Recents patch receipt",
            )
            validate_quickstep_modern_recents_patch_receipt(
                quickstep_modern_recents_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            quickstep_modern_recents_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(QUICKSTEP_MODERN_RECENTS_SOURCE_ROLES)
            }
        quickstep_landscape_recents_balance_receipt_path: Path | None = None
        quickstep_landscape_recents_balance_source_hashes: dict[str, str] | None = None
        quickstep_landscape_recents_balance_receipt: dict[str, Any] | None = None
        if "quickstep_landscape_recents_balance_patch_report_export" in guest_fields:
            quickstep_landscape_recents_balance_receipt_path = named_guest_input(
                guest_product / QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME,
                QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME,
                "Quickstep landscape Recents balance patch receipt",
            )
            quickstep_landscape_recents_balance_receipt = validate_quickstep_landscape_recents_balance_patch_receipt(
                quickstep_landscape_recents_balance_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            quickstep_landscape_recents_balance_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_SOURCE_ROLES)
            }
        quickstep_landscape_recents_diagnostics_receipt_path: Path | None = None
        quickstep_landscape_recents_diagnostics_source_hashes: dict[str, str] | None = None
        quickstep_landscape_recents_diagnostics_receipt: dict[str, Any] | None = None
        if "quickstep_landscape_recents_diagnostics_patch_report_export" in guest_fields:
            quickstep_landscape_recents_diagnostics_receipt_path = named_guest_input(
                guest_product / QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME,
                QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME,
                "Quickstep landscape Recents diagnostics patch receipt",
            )
            quickstep_landscape_recents_diagnostics_receipt = validate_quickstep_landscape_recents_diagnostics_patch_receipt(
                quickstep_landscape_recents_diagnostics_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            quickstep_landscape_recents_diagnostics_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_SOURCE_ROLES)
            }
        if (
            quickstep_landscape_recents_balance_receipt is not None
            and quickstep_landscape_recents_diagnostics_receipt is not None
        ):
            validate_quickstep_landscape_recents_layer_parity(
                quickstep_landscape_recents_balance_receipt,
                quickstep_landscape_recents_diagnostics_receipt,
            )
        quickstep_config_preload_readiness_receipt_path: Path | None = None
        quickstep_config_preload_readiness_source_hashes: dict[str, str] | None = None
        if "quickstep_config_preload_readiness_patch_report_export" in guest_fields:
            quickstep_config_preload_readiness_receipt_path = named_guest_input(
                guest_product / QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME,
                QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME,
                "Quickstep config preload readiness patch receipt",
            )
            validate_quickstep_config_preload_readiness_patch_receipt(
                quickstep_config_preload_readiness_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
                quickstep_receipt_path,
            )
            quickstep_config_preload_readiness_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(QUICKSTEP_CONFIG_PRELOAD_READINESS_SOURCE_ROLES)
            }
        systemui_receipt_path: Path | None = None
        systemui_source_hashes: dict[str, str] | None = None
        if "systemui_compact_qs_patch_report_export" in guest_fields:
            systemui_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME,
                "SystemUI compact QS patch receipt",
            )
            validate_systemui_compact_qs_patch_receipt(
                systemui_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            systemui_source_hashes = {
                "systemui-compact-qs-patch": guest_source_records[
                    "systemui-compact-qs-patch"
                ],
                SYSTEMUI_COMPACT_QS_V18_PREDECESSOR_SOURCE_ROLE: guest_source_records[
                    SYSTEMUI_COMPACT_QS_V18_PREDECESSOR_SOURCE_ROLE
                ],
                SYSTEMUI_COMPACT_QS_V19_PREDECESSOR_SOURCE_ROLE: guest_source_records[
                    SYSTEMUI_COMPACT_QS_V19_PREDECESSOR_SOURCE_ROLE
                ],
                "systemui-compact-qs-patch-script": guest_source_records[
                    "systemui-compact-qs-patch-script"
                ],
                "systemui-compact-qs-patch-report": guest_source_records[
                    "systemui-compact-qs-patch-report"
                ],
                "systemui-compact-qs-patch-report-export": guest_source_records[
                    "systemui-compact-qs-patch-report-export"
                ],
            }
            if SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE in guest_source_records:
                systemui_source_hashes[SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE] = (
                    guest_source_records[SYSTEMUI_COMPACT_QS_PROVENANCE_ROLE]
                )
        statusbar_battery_receipt_path: Path | None = None
        statusbar_battery_source_hashes: dict[str, str] | None = None
        if "systemui_statusbar_battery_patch_report_export" in guest_fields:
            statusbar_battery_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME,
                "SystemUI status-bar battery patch receipt",
            )
            validate_systemui_statusbar_battery_patch_receipt(
                statusbar_battery_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            statusbar_battery_source_hashes = {
                "systemui-statusbar-battery-patch": guest_source_records[
                    "systemui-statusbar-battery-patch"
                ],
                "systemui-statusbar-battery-patch-script": guest_source_records[
                    "systemui-statusbar-battery-patch-script"
                ],
                "systemui-statusbar-battery-patch-report": guest_source_records[
                    "systemui-statusbar-battery-patch-report"
                ],
                "systemui-statusbar-battery-patch-report-export": guest_source_records[
                    "systemui-statusbar-battery-patch-report-export"
                ],
            }
        compact_notification_width_receipt_path: Path | None = None
        compact_notification_width_source_hashes: dict[str, str] | None = None
        if "systemui_compact_notification_width_patch_report_export" in guest_fields:
            compact_notification_width_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME,
                "SystemUI compact notification-width patch receipt",
            )
            validate_systemui_compact_notification_width_patch_receipt(
                compact_notification_width_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            compact_notification_width_source_hashes = {
                "systemui-compact-notification-width-patch": guest_source_records[
                    "systemui-compact-notification-width-patch"
                ],
                "systemui-compact-notification-width-patch-script": guest_source_records[
                    "systemui-compact-notification-width-patch-script"
                ],
                "systemui-compact-notification-width-patch-report": guest_source_records[
                    "systemui-compact-notification-width-patch-report"
                ],
                "systemui-compact-notification-width-patch-report-export": guest_source_records[
                    "systemui-compact-notification-width-patch-report-export"
                ],
            }
        finite_qs_expansion_receipt_path: Path | None = None
        finite_qs_expansion_source_hashes: dict[str, str] | None = None
        if "systemui_finite_qs_expansion_patch_report_export" in guest_fields:
            finite_qs_expansion_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME,
                "SystemUI finite QS expansion patch receipt",
            )
            validate_systemui_finite_qs_expansion_patch_receipt(
                finite_qs_expansion_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            finite_qs_expansion_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEMUI_FINITE_QS_EXPANSION_SOURCE_ROLES)
            }
        wms_boot_lock_receipt_path: Path | None = None
        wms_boot_lock_source_hashes: dict[str, str] | None = None
        if "wms_boot_lock_patch_report_export" in guest_fields:
            wms_boot_lock_receipt_path = named_guest_input(
                guest_product / WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME,
                WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME,
                "WMS boot-lock patch receipt",
            )
            validate_wms_boot_lock_patch_receipt(
                wms_boot_lock_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            wms_boot_lock_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(WMS_BOOT_LOCK_SOURCE_ROLES)
            }
        compact_notification_scroll_receipt_path: Path | None = None
        compact_notification_scroll_source_hashes: dict[str, str] | None = None
        if "systemui_compact_notification_scroll_patch_report_export" in guest_fields:
            compact_notification_scroll_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME,
                "SystemUI compact notification-scroll patch receipt",
            )
            validate_systemui_compact_notification_scroll_patch_receipt(
                compact_notification_scroll_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            compact_notification_scroll_source_hashes = {
                "systemui-compact-notification-scroll-patch": guest_source_records[
                    "systemui-compact-notification-scroll-patch"
                ],
                "systemui-compact-notification-scroll-patch-script": guest_source_records[
                    "systemui-compact-notification-scroll-patch-script"
                ],
                "systemui-compact-notification-scroll-patch-report": guest_source_records[
                    "systemui-compact-notification-scroll-patch-report"
                ],
                "systemui-compact-notification-scroll-patch-report-export": guest_source_records[
                    "systemui-compact-notification-scroll-patch-report-export"
                ],
            }
        continuous_corners_receipt_path: Path | None = None
        continuous_corners_source_hashes: dict[str, str] | None = None
        if "systemui_continuous_corners_patch_report_export" in guest_fields:
            continuous_corners_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME,
                "SystemUI continuous-corners patch receipt",
            )
            validate_systemui_continuous_corners_patch_receipt(
                continuous_corners_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            continuous_corners_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_ROLES)
            }
        systemui_compact_qs_footer_receipt_path: Path | None = None
        systemui_compact_qs_footer_source_hashes: dict[str, str] | None = None
        if "systemui_compact_qs_footer_patch_report_export" in guest_fields:
            systemui_compact_qs_footer_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME,
                "SystemUI compact QS footer patch receipt",
            )
            validate_systemui_compact_qs_footer_patch_receipt(
                systemui_compact_qs_footer_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            systemui_compact_qs_footer_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_ROLES)
            }
        permission_dialog_receipt_path: Path | None = None
        permission_dialog_source_hashes: dict[str, str] | None = None
        if "permission_dialog_patch_report_export" in guest_fields:
            permission_dialog_receipt_path = named_guest_input(
                guest_product / PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
                PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME,
                "Permission dialog patch receipt",
            )
            validate_permission_dialog_patch_receipt(
                permission_dialog_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            permission_dialog_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(PERMISSION_DIALOG_SOURCE_ROLES)
            }
        volume_panel_receipt_path: Path | None = None
        volume_panel_source_hashes: dict[str, str] | None = None
        if "volume_panel_patch_report_export" in guest_fields:
            volume_panel_receipt_path = named_guest_input(
                guest_product / SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
                SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME,
                "SystemUI Volume Panel patch receipt",
            )
            validate_systemui_volume_panel_patch_receipt(
                volume_panel_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            volume_panel_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEMUI_VOLUME_PANEL_SOURCE_ROLES)
            }
        gfxstream_process_receipt_path: Path | None = None
        gfxstream_process_source_hashes: dict[str, str] | None = None
        if "gfxstream_process_metadata_report_export" in guest_fields:
            gfxstream_process_receipt_path = named_guest_input(
                guest_product / GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
                GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME,
                "gfxstream process-metadata receipt",
            )
            validate_gfxstream_process_metadata_receipt(
                gfxstream_process_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            gfxstream_process_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(GFXSTREAM_PROCESS_METADATA_SOURCE_ROLES)
            }
        renderengine_context_priority_receipt_path: Path | None = None
        renderengine_context_priority_source_hashes: dict[str, str] | None = None
        if "renderengine_context_priority_report_export" in guest_fields:
            renderengine_context_priority_receipt_path = named_guest_input(
                guest_product / RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
                RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME,
                "RenderEngine context-priority receipt",
            )
            validate_renderengine_context_priority_receipt(
                renderengine_context_priority_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            renderengine_context_priority_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(RENDERENGINE_CONTEXT_PRIORITY_SOURCE_ROLES)
            }
        system_apps_receipt_path: Path | None = None
        system_apps_source_hashes: dict[str, str] | None = None
        if "system_apps_modernization_report_export" in guest_fields:
            system_apps_receipt_path = named_guest_input(
                guest_product / SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
                SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME,
                "stock app modernization receipt",
            )
            validate_system_apps_modernization_receipt(
                system_apps_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            system_apps_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEM_APPS_MODERNIZATION_SOURCE_ROLES)
            }
        system_apps_ui_receipt_path: Path | None = None
        system_apps_ui_source_hashes: dict[str, str] | None = None
        if "system_apps_ui_patches_report_export" in guest_fields:
            system_apps_ui_receipt_path = named_guest_input(
                guest_product / SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
                SYSTEM_APPS_UI_PATCH_REPORT_FILENAME,
                "stock app UI patch receipt",
            )
            validate_system_apps_ui_patch_receipt(
                system_apps_ui_receipt_path,
                guest_source_records,
                artifact_hashes,
                guest_fields,
            )
            system_apps_ui_source_hashes = {
                role: guest_source_records[role]
                for role in sorted(SYSTEM_APPS_UI_PATCH_SOURCE_ROLES)
            }
        format_root = absolute(args.emulator_format_root, "emulator-format root") if args.emulator_format_root else None
        emulator_root, emulator_hashes, emulator_inputs_path = canonical_emulator_context(
            guest_product,
            args.guest_emulator_inputs,
        ) if format_root is None else (None, {}, None)
        if emulator_inputs_path is None:
            # A legacy direct-product export has no canonical emulator tree,
            # but the guest still records this inventory.  Validate its exact
            # role and syntax so it can be relocated and preserved as evidence;
            # image binding remains governed by the product artifact inventory.
            emulator_inputs_path = named_guest_input(
                args.guest_emulator_inputs or (guest_product / EMULATOR_INPUT_HASHES_FILENAME),
                EMULATOR_INPUT_HASHES_FILENAME,
                "emulator input hashes",
            )
            parse_emulator_input_inventory(emulator_inputs_path)
        guest_input_paths = {
            "manifest_lock": lock_path,
            "source_hashes": source_hash_path,
            "artifact_hashes": artifact_hash_path,
            "emulator_inputs": emulator_inputs_path,
            "app_resources": app_resources_path,
            "safety_center_patch_report_export": safety_center_receipt_path,
        }
        if wallpaper_resources_path is not None:
            guest_input_paths["wallpaper_resources"] = wallpaper_resources_path
        if quickstep_receipt_path is not None:
            guest_input_paths["quickstep_navigation_patch_report_export"] = quickstep_receipt_path
        if quickstep_modern_recents_receipt_path is not None:
            guest_input_paths[
                "quickstep_modern_recents_patch_report_export"
            ] = quickstep_modern_recents_receipt_path
        if quickstep_landscape_recents_balance_receipt_path is not None:
            guest_input_paths[
                "quickstep_landscape_recents_balance_patch_report_export"
            ] = quickstep_landscape_recents_balance_receipt_path
        if quickstep_landscape_recents_diagnostics_receipt_path is not None:
            guest_input_paths[
                "quickstep_landscape_recents_diagnostics_patch_report_export"
            ] = quickstep_landscape_recents_diagnostics_receipt_path
        if quickstep_config_preload_readiness_receipt_path is not None:
            guest_input_paths[
                "quickstep_config_preload_readiness_patch_report_export"
            ] = quickstep_config_preload_readiness_receipt_path
        if systemui_receipt_path is not None:
            guest_input_paths["systemui_compact_qs_patch_report_export"] = systemui_receipt_path
        if statusbar_battery_receipt_path is not None:
            guest_input_paths["systemui_statusbar_battery_patch_report_export"] = statusbar_battery_receipt_path
        if compact_notification_width_receipt_path is not None:
            guest_input_paths[
                "systemui_compact_notification_width_patch_report_export"
            ] = compact_notification_width_receipt_path
        if finite_qs_expansion_receipt_path is not None:
            guest_input_paths[
                "systemui_finite_qs_expansion_patch_report_export"
            ] = finite_qs_expansion_receipt_path
        if wms_boot_lock_receipt_path is not None:
            guest_input_paths[
                "wms_boot_lock_patch_report_export"
            ] = wms_boot_lock_receipt_path
        if compact_notification_scroll_receipt_path is not None:
            guest_input_paths[
                "systemui_compact_notification_scroll_patch_report_export"
            ] = compact_notification_scroll_receipt_path
        if continuous_corners_receipt_path is not None:
            guest_input_paths[
                "systemui_continuous_corners_patch_report_export"
            ] = continuous_corners_receipt_path
        if systemui_compact_qs_footer_receipt_path is not None:
            guest_input_paths[
                "systemui_compact_qs_footer_patch_report_export"
            ] = systemui_compact_qs_footer_receipt_path
        if permission_dialog_receipt_path is not None:
            guest_input_paths["permission_dialog_patch_report_export"] = permission_dialog_receipt_path
        if volume_panel_receipt_path is not None:
            guest_input_paths["volume_panel_patch_report_export"] = volume_panel_receipt_path
        if gfxstream_process_receipt_path is not None:
            guest_input_paths[
                "gfxstream_process_metadata_report_export"
            ] = gfxstream_process_receipt_path
        if renderengine_context_priority_receipt_path is not None:
            guest_input_paths[
                "renderengine_context_priority_report_export"
            ] = renderengine_context_priority_receipt_path
        if system_apps_receipt_path is not None:
            guest_input_paths[
                "system_apps_modernization_report_export"
            ] = system_apps_receipt_path
        if system_apps_ui_receipt_path is not None:
            guest_input_paths[
                "system_apps_ui_patches_report_export"
            ] = system_apps_ui_receipt_path
        input_bindings = validate_guest_product(guest_product, guest_fields, guest_input_paths)
        images = image_inputs(guest_product, artifact_hashes, format_root, guest_sha, emulator_root, emulator_hashes)
        boot_inputs = hard_boot_inputs(guest_product, artifact_hashes, format_root, emulator_root, emulator_hashes)
        if args.aosp_only:
            aosp_only_audit_path, aosp_only_audit_sha256 = require_aosp_only_distribution_audit(
                guest_product,
                args.guest_distribution_audit,
                guest_fields,
                guest_path,
                source_hash_path,
                artifact_hash_path,
                images,
                boot_inputs,
            )

        staging = output.parent / f".{output.name}.{uuid.uuid4().hex}.staging"
        staging.mkdir(mode=0o700, parents=False, exist_ok=False)
        (staging / ".meomeoplayer-package-staging").write_text("owned-by=MeoMeoPlayer\n", encoding="utf-8")
        os.chmod(staging / ".meomeoplayer-package-staging", 0o600)

        if host_package_path is not None:
            # Reuse only the complete host layer of an already validated
            # managed package. Guest images and provenance are rebuilt below;
            # every host file, including provenance/host, is copied unchanged.
            copy_managed_host_layer(
                host_package_path,
                staging,
                copy_mode,
                copy_report,
            )
            if lexists(staging / "google-bundle"):
                fail("managed host system contains a reserved google-bundle path")
        else:
            # Copy the full source-built host archive. Its internal relative
            # symlinks are preserved; no host binary is selected from the SDK.
            assert host_receipt is not None
            copy_tree_contents(
                Path(host_receipt["_archive_root_path"]),
                staging,
                "source-built host engine archive",
                copy_mode,
                copy_report,
            )
            for reserved in ("system.json", "platform-tools", "system-images", "provenance", "google-bundle"):
                if lexists(staging / reserved):
                    fail(f"source-built host archive contains reserved managed-system path: {reserved}")

            # The managed loader requires the adb executable and all of its
            # sibling files to come from one tool directory.
            copy_tree_contents(
                platform_tools,
                staging / "platform-tools",
                "platform-tools",
                copy_mode,
                copy_report,
            )
        adb = staging / "platform-tools" / "adb"
        regular_file(adb, "packaged adb")
        if not os.access(adb, os.X_OK):
            fail("platform-tools/adb is not executable")

        image_root = staging / "system-images" / "android-36" / "meomeo" / "arm64-v8a"
        image_root.mkdir(mode=0o755, parents=True, exist_ok=False)
        for role, filename in (("kernel", "kernel-ranchu"), ("ramdisk", "ramdisk.img"), ("system", "system.img"), ("vendor", "vendor.img"), ("userdata", "userdata.img")):
            source, digest, _ = images[role]
            copy_one(
                source,
                image_root / filename,
                f"guest image {role}",
                copy_mode,
                copy_report,
            )
        for role, relative, destination in HARD_BOOT_FILE_SPECS:
            source, _digest, _source_kind, _entry_count = boot_inputs[role]
            copy_one(
                source,
                image_root / destination,
                f"guest hard boot input {role}",
                copy_mode,
                copy_report,
            )
        data_source, _data_digest, _data_source_kind, _data_entry_count = boot_inputs["data"]
        copy_tree_contents(
            data_source,
            image_root / "data",
            "guest hard boot data directory",
            copy_mode,
            copy_report,
        )
        source_properties_source: Path | None = None
        if emulator_root is not None:
            source_properties_source = emulator_root / "source.properties"
        elif format_root is not None and (format_root / "source.properties").is_file():
            source_properties_source = format_root / "source.properties"
        if source_properties_source is not None:
            write_managed_source_properties(
                source_properties_source,
                image_root / "source.properties",
                "guest source.properties",
            )
        else:
            build_properties_path = boot_inputs["build_properties"][0]
            source_properties = (
                "Pkg.Desc=MeoMeoPlayer Android 16 ARM64\n"
                "Pkg.Revision=1\n"
                f"Pkg.Path={IMAGE_PACKAGE}\n"
                f"SystemImage.Abi={ABI}\n"
                "SystemImage.TagId=meomeo\n"
                f"AndroidVersion.ApiLevel={fallback_android_api_version(build_properties_path)}\n"
                "SystemImage.Source=meomeoplayer-aosp-product\n"
            )
            (image_root / "source.properties").write_text(source_properties, encoding="utf-8")
            os.chmod(image_root / "source.properties", 0o644)

        guest_prov_dest = staging / "provenance" / "guest" / "aosp-build-provenance.txt"
        guest_lock_dest = staging / "provenance" / "guest" / "aosp-manifest.lock.xml"
        guest_source_dest = staging / "provenance" / "guest" / "aosp-source.sha256"
        guest_artifact_dest = staging / "provenance" / "guest" / "aosp-artifacts.sha256"
        guest_emulator_inputs_dest = staging / "provenance" / "guest" / "aosp-emulator-inputs.sha256"
        guest_app_resources_dest = staging / "provenance" / "guest" / APP_RESOURCE_PROOF_FILENAME
        guest_wallpaper_resources_dest = staging / "provenance" / "guest" / WALLPAPER_RESOURCE_PROOF_FILENAME
        guest_safety_center_dest = staging / "provenance" / "guest" / SAFETY_CENTER_PATCH_RECEIPT_FILENAME
        guest_quickstep_dest = staging / "provenance" / "guest" / QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME
        guest_quickstep_modern_recents_dest = staging / "provenance" / "guest" / QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME
        guest_quickstep_landscape_recents_balance_dest = staging / "provenance" / "guest" / QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME
        guest_quickstep_landscape_recents_diagnostics_dest = staging / "provenance" / "guest" / QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME
        guest_quickstep_config_preload_readiness_dest = staging / "provenance" / "guest" / QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME
        guest_systemui_dest = staging / "provenance" / "guest" / SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME
        guest_statusbar_battery_dest = staging / "provenance" / "guest" / SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME
        guest_compact_notification_width_dest = staging / "provenance" / "guest" / SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME
        guest_finite_qs_expansion_dest = staging / "provenance" / "guest" / SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME
        guest_wms_boot_lock_dest = staging / "provenance" / "guest" / WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME
        guest_compact_notification_scroll_dest = staging / "provenance" / "guest" / SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME
        guest_continuous_corners_dest = staging / "provenance" / "guest" / SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME
        guest_systemui_compact_qs_footer_dest = staging / "provenance" / "guest" / SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME
        guest_permission_dialog_dest = staging / "provenance" / "guest" / PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME
        guest_volume_panel_dest = staging / "provenance" / "guest" / SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME
        guest_gfxstream_process_dest = staging / "provenance" / "guest" / GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME
        guest_renderengine_context_priority_dest = staging / "provenance" / "guest" / RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME
        guest_system_apps_dest = staging / "provenance" / "guest" / SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME
        guest_system_apps_ui_dest = staging / "provenance" / "guest" / SYSTEM_APPS_UI_PATCH_REPORT_FILENAME
        guest_aosp_only_audit_dest = staging / "provenance" / "guest" / AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME
        guest_wrapper_dest = staging / "provenance" / "guest" / "managed-guest-provenance.json"
        host_source_dest = staging / "provenance" / "host" / "engine-source-provenance.json"
        host_pinned_dest = staging / "provenance" / "host" / "engine-pinned-manifest.xml"
        host_build_dest = staging / "provenance" / "host" / "engine-build-provenance.json"
        host_receipt_dest = staging / "provenance" / "host" / "engine-receipt.json"
        host_wrapper_dest = staging / "provenance" / "host" / "managed-host-provenance.json"
        copied_hashes: dict[Path, str] = {}
        provenance_copies = [
            (guest_path, guest_prov_dest, "guest provenance"),
            (lock_path, guest_lock_dest, "guest locked manifest"),
            (source_hash_path, guest_source_dest, "guest source hashes"),
            (artifact_hash_path, guest_artifact_dest, "guest artifact hashes"),
            (app_resources_path, guest_app_resources_dest, "guest APK resource proof"),
            (safety_center_receipt_path, guest_safety_center_dest, "Safety Center patch receipt"),
        ]
        if host_package_info is None:
            assert host_receipt is not None and engine_receipt_path is not None
            provenance_copies.extend([
                (Path(host_receipt["_source_path"]), host_source_dest, "host source provenance"),
                (Path(host_receipt["_pinned_path"]), host_pinned_dest, "host pinned manifest"),
                (Path(host_receipt["_build_path"]), host_build_dest, "host build provenance"),
                (engine_receipt_path, host_receipt_dest, "host engine receipt"),
            ])
        if aosp_only_audit_path is not None:
            provenance_copies.insert(
                5,
                (
                    aosp_only_audit_path,
                    guest_aosp_only_audit_dest,
                    "AOSP-only distribution audit",
                ),
            )
        if wallpaper_resources_path is not None:
            provenance_copies.insert(
                5,
                (
                    wallpaper_resources_path,
                    guest_wallpaper_resources_dest,
                    "guest default-wallpaper resource proof",
                ),
            )
        if quickstep_receipt_path is not None:
            provenance_copies.insert(
                6,
                (
                    quickstep_receipt_path,
                    guest_quickstep_dest,
                    "Quickstep navigation patch receipt",
                ),
            )
        if quickstep_modern_recents_receipt_path is not None:
            provenance_copies.insert(
                7,
                (
                    quickstep_modern_recents_receipt_path,
                    guest_quickstep_modern_recents_dest,
                    "Quickstep modern Recents patch receipt",
                ),
            )
        if quickstep_landscape_recents_balance_receipt_path is not None:
            provenance_copies.insert(
                8,
                (
                    quickstep_landscape_recents_balance_receipt_path,
                    guest_quickstep_landscape_recents_balance_dest,
                    "Quickstep landscape Recents balance patch receipt",
                ),
            )
        if quickstep_landscape_recents_diagnostics_receipt_path is not None:
            provenance_copies.insert(
                9,
                (
                    quickstep_landscape_recents_diagnostics_receipt_path,
                    guest_quickstep_landscape_recents_diagnostics_dest,
                    "Quickstep landscape Recents diagnostics patch receipt",
                ),
            )
        if quickstep_config_preload_readiness_receipt_path is not None:
            provenance_copies.insert(
                8,
                (
                    quickstep_config_preload_readiness_receipt_path,
                    guest_quickstep_config_preload_readiness_dest,
                    "Quickstep config preload readiness patch receipt",
                ),
            )
        if systemui_receipt_path is not None:
            provenance_copies.insert(
                7,
                (
                    systemui_receipt_path,
                    guest_systemui_dest,
                    "SystemUI compact QS patch receipt",
                ),
            )
        if statusbar_battery_receipt_path is not None:
            provenance_copies.insert(
                8,
                (
                    statusbar_battery_receipt_path,
                    guest_statusbar_battery_dest,
                    "SystemUI status-bar battery patch receipt",
                ),
            )
        if compact_notification_width_receipt_path is not None:
            provenance_copies.insert(
                9,
                (
                    compact_notification_width_receipt_path,
                    guest_compact_notification_width_dest,
                    "SystemUI compact notification-width patch receipt",
                ),
            )
        if finite_qs_expansion_receipt_path is not None:
            provenance_copies.insert(
                10,
                (
                    finite_qs_expansion_receipt_path,
                    guest_finite_qs_expansion_dest,
                    "SystemUI finite QS expansion patch receipt",
                ),
            )
        if wms_boot_lock_receipt_path is not None:
            provenance_copies.append(
                (
                    wms_boot_lock_receipt_path,
                    guest_wms_boot_lock_dest,
                    "WMS boot-lock patch receipt",
                )
            )
        if compact_notification_scroll_receipt_path is not None:
            provenance_copies.insert(
                10,
                (
                    compact_notification_scroll_receipt_path,
                    guest_compact_notification_scroll_dest,
                    "SystemUI compact notification-scroll patch receipt",
                ),
            )
        if continuous_corners_receipt_path is not None:
            provenance_copies.append(
                (
                    continuous_corners_receipt_path,
                    guest_continuous_corners_dest,
                    "SystemUI continuous-corners patch receipt",
                )
            )
        if systemui_compact_qs_footer_receipt_path is not None:
            provenance_copies.append(
                (
                    systemui_compact_qs_footer_receipt_path,
                    guest_systemui_compact_qs_footer_dest,
                    "SystemUI compact QS footer patch receipt",
                )
            )
        if permission_dialog_receipt_path is not None:
            provenance_copies.insert(
                10,
                (
                    permission_dialog_receipt_path,
                    guest_permission_dialog_dest,
                    "Permission dialog patch receipt",
                ),
            )
        if volume_panel_receipt_path is not None:
            provenance_copies.append(
                (
                    volume_panel_receipt_path,
                    guest_volume_panel_dest,
                    "SystemUI Volume Panel patch receipt",
                )
            )
        if gfxstream_process_receipt_path is not None:
            provenance_copies.append(
                (
                    gfxstream_process_receipt_path,
                    guest_gfxstream_process_dest,
                    "gfxstream process-metadata receipt",
                )
            )
        if renderengine_context_priority_receipt_path is not None:
            provenance_copies.append(
                (
                    renderengine_context_priority_receipt_path,
                    guest_renderengine_context_priority_dest,
                    "RenderEngine context-priority receipt",
                )
            )
        if system_apps_receipt_path is not None:
            provenance_copies.append(
                (
                    system_apps_receipt_path,
                    guest_system_apps_dest,
                    "stock app modernization receipt",
                )
            )
        if system_apps_ui_receipt_path is not None:
            provenance_copies.append(
                (
                    system_apps_ui_receipt_path,
                    guest_system_apps_ui_dest,
                    "stock app UI patch receipt",
                )
            )
        for source, dest, label in provenance_copies:
            copied_hashes[dest] = add_provenance_file(
                source,
                dest,
                label,
                copy_mode,
                copy_report,
            )
        if emulator_inputs_path is not None:
            copied_hashes[guest_emulator_inputs_dest] = add_provenance_file(
                emulator_inputs_path,
                guest_emulator_inputs_dest,
                "emulator input hashes",
                copy_mode,
                copy_report,
            )

        package_input_paths = {
            "manifest_lock": "provenance/guest/aosp-manifest.lock.xml",
            "source_hashes": "provenance/guest/aosp-source.sha256",
            "artifact_hashes": "provenance/guest/aosp-artifacts.sha256",
            "emulator_inputs": "provenance/guest/aosp-emulator-inputs.sha256",
            "app_resources": f"provenance/guest/{APP_RESOURCE_PROOF_FILENAME}",
            "safety_center_patch_report_export": f"provenance/guest/{SAFETY_CENTER_PATCH_RECEIPT_FILENAME}",
        }
        if quickstep_receipt_path is not None:
            package_input_paths[
                "quickstep_navigation_patch_report_export"
            ] = f"provenance/guest/{QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME}"
        if quickstep_modern_recents_receipt_path is not None:
            package_input_paths[
                "quickstep_modern_recents_patch_report_export"
            ] = f"provenance/guest/{QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME}"
        if quickstep_landscape_recents_balance_receipt_path is not None:
            package_input_paths[
                "quickstep_landscape_recents_balance_patch_report_export"
            ] = f"provenance/guest/{QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME}"
        if quickstep_landscape_recents_diagnostics_receipt_path is not None:
            package_input_paths[
                "quickstep_landscape_recents_diagnostics_patch_report_export"
            ] = f"provenance/guest/{QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME}"
        if quickstep_config_preload_readiness_receipt_path is not None:
            package_input_paths[
                "quickstep_config_preload_readiness_patch_report_export"
            ] = f"provenance/guest/{QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME}"
        if systemui_receipt_path is not None:
            package_input_paths[
                "systemui_compact_qs_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME}"
        if statusbar_battery_receipt_path is not None:
            package_input_paths[
                "systemui_statusbar_battery_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME}"
        if compact_notification_width_receipt_path is not None:
            package_input_paths[
                "systemui_compact_notification_width_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME}"
        if finite_qs_expansion_receipt_path is not None:
            package_input_paths[
                "systemui_finite_qs_expansion_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME}"
        if wms_boot_lock_receipt_path is not None:
            package_input_paths[
                "wms_boot_lock_patch_report_export"
            ] = f"provenance/guest/{WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME}"
        if compact_notification_scroll_receipt_path is not None:
            package_input_paths[
                "systemui_compact_notification_scroll_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME}"
        if continuous_corners_receipt_path is not None:
            package_input_paths[
                "systemui_continuous_corners_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME}"
        if systemui_compact_qs_footer_receipt_path is not None:
            package_input_paths[
                "systemui_compact_qs_footer_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME}"
        if permission_dialog_receipt_path is not None:
            package_input_paths[
                "permission_dialog_patch_report_export"
            ] = f"provenance/guest/{PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME}"
        if volume_panel_receipt_path is not None:
            package_input_paths[
                "volume_panel_patch_report_export"
            ] = f"provenance/guest/{SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME}"
        if gfxstream_process_receipt_path is not None:
            package_input_paths[
                "gfxstream_process_metadata_report_export"
            ] = f"provenance/guest/{GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME}"
        if renderengine_context_priority_receipt_path is not None:
            package_input_paths[
                "renderengine_context_priority_report_export"
            ] = f"provenance/guest/{RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME}"
        if system_apps_receipt_path is not None:
            package_input_paths[
                "system_apps_modernization_report_export"
            ] = f"provenance/guest/{SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME}"
        if system_apps_ui_receipt_path is not None:
            package_input_paths[
                "system_apps_ui_patches_report_export"
            ] = f"provenance/guest/{SYSTEM_APPS_UI_PATCH_REPORT_FILENAME}"
        package_input_destinations = {
            "manifest_lock": guest_lock_dest,
            "source_hashes": guest_source_dest,
            "artifact_hashes": guest_artifact_dest,
            "emulator_inputs": guest_emulator_inputs_dest,
            "app_resources": guest_app_resources_dest,
            "safety_center_patch_report_export": guest_safety_center_dest,
        }
        if quickstep_receipt_path is not None:
            package_input_destinations[
                "quickstep_navigation_patch_report_export"
            ] = guest_quickstep_dest
        if quickstep_modern_recents_receipt_path is not None:
            package_input_destinations[
                "quickstep_modern_recents_patch_report_export"
            ] = guest_quickstep_modern_recents_dest
        if quickstep_landscape_recents_balance_receipt_path is not None:
            package_input_destinations[
                "quickstep_landscape_recents_balance_patch_report_export"
            ] = guest_quickstep_landscape_recents_balance_dest
        if quickstep_landscape_recents_diagnostics_receipt_path is not None:
            package_input_destinations[
                "quickstep_landscape_recents_diagnostics_patch_report_export"
            ] = guest_quickstep_landscape_recents_diagnostics_dest
        if quickstep_config_preload_readiness_receipt_path is not None:
            package_input_destinations[
                "quickstep_config_preload_readiness_patch_report_export"
            ] = guest_quickstep_config_preload_readiness_dest
        if systemui_receipt_path is not None:
            package_input_destinations[
                "systemui_compact_qs_patch_report_export"
            ] = guest_systemui_dest
        if statusbar_battery_receipt_path is not None:
            package_input_destinations[
                "systemui_statusbar_battery_patch_report_export"
            ] = guest_statusbar_battery_dest
        if compact_notification_width_receipt_path is not None:
            package_input_destinations[
                "systemui_compact_notification_width_patch_report_export"
            ] = guest_compact_notification_width_dest
        if finite_qs_expansion_receipt_path is not None:
            package_input_destinations[
                "systemui_finite_qs_expansion_patch_report_export"
            ] = guest_finite_qs_expansion_dest
        if wms_boot_lock_receipt_path is not None:
            package_input_destinations[
                "wms_boot_lock_patch_report_export"
            ] = guest_wms_boot_lock_dest
        if compact_notification_scroll_receipt_path is not None:
            package_input_destinations[
                "systemui_compact_notification_scroll_patch_report_export"
            ] = guest_compact_notification_scroll_dest
        if continuous_corners_receipt_path is not None:
            package_input_destinations[
                "systemui_continuous_corners_patch_report_export"
            ] = guest_continuous_corners_dest
        if systemui_compact_qs_footer_receipt_path is not None:
            package_input_destinations[
                "systemui_compact_qs_footer_patch_report_export"
            ] = guest_systemui_compact_qs_footer_dest
        if permission_dialog_receipt_path is not None:
            package_input_destinations[
                "permission_dialog_patch_report_export"
            ] = guest_permission_dialog_dest
        if volume_panel_receipt_path is not None:
            package_input_destinations[
                "volume_panel_patch_report_export"
            ] = guest_volume_panel_dest
        if gfxstream_process_receipt_path is not None:
            package_input_destinations[
                "gfxstream_process_metadata_report_export"
            ] = guest_gfxstream_process_dest
        if renderengine_context_priority_receipt_path is not None:
            package_input_destinations[
                "renderengine_context_priority_report_export"
            ] = guest_renderengine_context_priority_dest
        if system_apps_receipt_path is not None:
            package_input_destinations[
                "system_apps_modernization_report_export"
            ] = guest_system_apps_dest
        if system_apps_ui_receipt_path is not None:
            package_input_destinations[
                "system_apps_ui_patches_report_export"
            ] = guest_system_apps_ui_dest
        if wallpaper_resources_path is not None:
            package_input_paths["wallpaper_resources"] = f"provenance/guest/{WALLPAPER_RESOURCE_PROOF_FILENAME}"
            package_input_destinations["wallpaper_resources"] = guest_wallpaper_resources_dest
        packaged_input_bindings = {
            role: {
                "recorded_path": binding["recorded_path"],
                "effective_path": package_input_paths[role],
                "sha256": copied_hashes[package_input_destinations[role]],
            }
            for role, binding in input_bindings.items()
        }

        write_guest_wrapper(
            guest_wrapper_dest,
            "provenance/guest/aosp-build-provenance.txt",
            copied_hashes[guest_prov_dest],
            "provenance/guest/aosp-manifest.lock.xml",
            copied_hashes[guest_lock_dest],
            "provenance/guest/aosp-source.sha256",
            copied_hashes[guest_source_dest],
            "provenance/guest/aosp-artifacts.sha256",
            copied_hashes[guest_artifact_dest],
            images,
            boot_inputs,
            "provenance/guest/aosp-emulator-inputs.sha256" if emulator_inputs_path is not None else None,
            copied_hashes.get(guest_emulator_inputs_dest),
            f"provenance/guest/{APP_RESOURCE_PROOF_FILENAME}",
            copied_hashes[guest_app_resources_dest],
            (
                f"provenance/guest/{WALLPAPER_RESOURCE_PROOF_FILENAME}"
                if wallpaper_resources_path is not None
                else None
            ),
            copied_hashes.get(guest_wallpaper_resources_dest),
            f"provenance/guest/{SAFETY_CENTER_PATCH_RECEIPT_FILENAME}",
            copied_hashes[guest_safety_center_dest],
            {
                "safety-center-patch-script": guest_source_records["safety-center-patch-script"],
                "safety-center-patch-report": guest_source_records["safety-center-patch-report"],
                "safety-center-patch-report-export": guest_source_records["safety-center-patch-report-export"],
                "safety-center-config": guest_source_records["safety-center-config"],
                "safety-center-strings": guest_source_records["safety-center-strings"],
            },
            (
                f"provenance/guest/{QUICKSTEP_NAVIGATION_PATCH_RECEIPT_FILENAME}"
                if quickstep_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_quickstep_dest),
            quickstep_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_COMPACT_QS_PATCH_RECEIPT_FILENAME}"
                if systemui_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_systemui_dest),
            systemui_source_hashes,
            packaged_input_bindings,
            google,
            args.development_without_google,
            (
                f"provenance/guest/{AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME}"
                if aosp_only_audit_path is not None
                else None
            ),
            copied_hashes.get(guest_aosp_only_audit_dest),
            (
                f"provenance/guest/{SYSTEMUI_STATUSBAR_BATTERY_PATCH_RECEIPT_FILENAME}"
                if statusbar_battery_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_statusbar_battery_dest),
            statusbar_battery_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RECEIPT_FILENAME}"
                if compact_notification_width_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_compact_notification_width_dest),
            compact_notification_width_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RECEIPT_FILENAME}"
                if compact_notification_scroll_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_compact_notification_scroll_dest),
            compact_notification_scroll_source_hashes,
            (
                f"provenance/guest/{PERMISSION_DIALOG_PATCH_RECEIPT_FILENAME}"
                if permission_dialog_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_permission_dialog_dest),
            permission_dialog_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_VOLUME_PANEL_PATCH_RECEIPT_FILENAME}"
                if volume_panel_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_volume_panel_dest),
            volume_panel_source_hashes,
            (
                f"provenance/guest/{GFXSTREAM_PROCESS_METADATA_PATCH_RECEIPT_FILENAME}"
                if gfxstream_process_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_gfxstream_process_dest),
            gfxstream_process_source_hashes,
            (
                f"provenance/guest/{RENDERENGINE_CONTEXT_PRIORITY_PATCH_RECEIPT_FILENAME}"
                if renderengine_context_priority_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_renderengine_context_priority_dest),
            renderengine_context_priority_source_hashes,
            (
                f"provenance/guest/{SYSTEM_APPS_MODERNIZATION_REPORT_FILENAME}"
                if system_apps_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_system_apps_dest),
            system_apps_source_hashes,
            (
                f"provenance/guest/{SYSTEM_APPS_UI_PATCH_REPORT_FILENAME}"
                if system_apps_ui_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_system_apps_ui_dest),
            system_apps_ui_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_FILENAME}"
                if continuous_corners_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_continuous_corners_dest),
            continuous_corners_source_hashes,
            (
                f"provenance/guest/{QUICKSTEP_MODERN_RECENTS_PATCH_RECEIPT_FILENAME}"
                if quickstep_modern_recents_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_quickstep_modern_recents_dest),
            quickstep_modern_recents_source_hashes,
            (
                f"provenance/guest/{SYSTEMUI_FINITE_QS_EXPANSION_PATCH_RECEIPT_FILENAME}"
                if finite_qs_expansion_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_finite_qs_expansion_dest),
            finite_qs_expansion_source_hashes,
            (
                f"provenance/guest/{QUICKSTEP_CONFIG_PRELOAD_READINESS_PATCH_RECEIPT_FILENAME}"
                if quickstep_config_preload_readiness_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_quickstep_config_preload_readiness_dest),
            quickstep_config_preload_readiness_source_hashes,
            (
                f"provenance/guest/{WMS_BOOT_LOCK_PATCH_RECEIPT_FILENAME}"
                if wms_boot_lock_receipt_path is not None
                else None
            ),
            copied_hashes.get(guest_wms_boot_lock_dest),
            wms_boot_lock_source_hashes,
            systemui_compact_qs_footer_receipt_path=(
                f"provenance/guest/{SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RECEIPT_FILENAME}"
                if systemui_compact_qs_footer_receipt_path is not None
                else None
            ),
            systemui_compact_qs_footer_receipt_sha256=copied_hashes.get(
                guest_systemui_compact_qs_footer_dest
            ),
            systemui_compact_qs_footer_source_hashes=systemui_compact_qs_footer_source_hashes,
            quickstep_landscape_recents_balance_receipt_path=(
                f"provenance/guest/{QUICKSTEP_LANDSCAPE_RECENTS_BALANCE_PATCH_RECEIPT_FILENAME}"
                if quickstep_landscape_recents_balance_receipt_path is not None
                else None
            ),
            quickstep_landscape_recents_balance_receipt_sha256=copied_hashes.get(
                guest_quickstep_landscape_recents_balance_dest
            ),
            quickstep_landscape_recents_balance_source_hashes=quickstep_landscape_recents_balance_source_hashes,
            quickstep_landscape_recents_diagnostics_receipt_path=(
                f"provenance/guest/{QUICKSTEP_LANDSCAPE_RECENTS_DIAGNOSTICS_PATCH_RECEIPT_FILENAME}"
                if quickstep_landscape_recents_diagnostics_receipt_path is not None
                else None
            ),
            quickstep_landscape_recents_diagnostics_receipt_sha256=copied_hashes.get(
                guest_quickstep_landscape_recents_diagnostics_dest
            ),
            quickstep_landscape_recents_diagnostics_source_hashes=quickstep_landscape_recents_diagnostics_source_hashes,
        )
        if host_package_info is None:
            assert host_receipt is not None
            staged_engine = staging / "emulator" / "emulator"
            write_host_wrapper(
                host_wrapper_dest,
                "provenance/host/engine-source-provenance.json",
                copied_hashes[host_source_dest],
                "provenance/host/engine-pinned-manifest.xml",
                copied_hashes[host_pinned_dest],
                "provenance/host/engine-build-provenance.json",
                copied_hashes[host_build_dest],
                "provenance/host/engine-receipt.json",
                sha256_file(staged_engine),
                host_receipt["zip_sha256"].lower(),
            )

        # This private marker exists only while the staging tree is owned by
        # this invocation.  It must not become an undocumented package file.
        (staging / ".meomeoplayer-package-staging").unlink()
        inventory_entries = inventory(staging)
        if host_package_info is not None:
            assert host_package_before is not None and host_validator is not None
            if non_guest_inventory(inventory_entries) != host_package_before["non_guest_inventory"]:
                fail("staged host-layer inventory differs from the validated host system")
            try:
                host_after = host_validator.validate_package(
                    host_package_path,
                    "managed host system after staging",
                )
            except Exception as error:
                fail(f"managed host system failed revalidation after staging: {error}")
            if managed_host_snapshot(host_after) != host_package_before:
                fail("managed host system changed while packaging the fresh guest")

            manifest = copy.deepcopy(host_package_info["manifest"])
            manifest.update({
                "schema": SYSTEM_SCHEMA,
                "release_id": release_id,
                "display_name": DISPLAY_NAME,
                "package_id": PACKAGE_ID,
                "product": PRODUCT,
                "product_id": PRODUCT_ID,
                "variant": VARIANT,
                "abi": ABI,
                "api_level": API_LEVEL,
                "guest_source_provenance": {
                    "path": "provenance/guest/managed-guest-provenance.json",
                    "sha256": sha256_file(guest_wrapper_dest),
                },
                # Preserve this binding and its host provenance file verbatim.
                "host_source_provenance": copy.deepcopy(
                    host_package_info["manifest"]["host_source_provenance"]
                ),
                "copy_strategy": copy_report,
                "files": inventory_entries,
            })
        else:
            assert host_wrapper_dest.is_file()
            manifest = {
                "schema": SYSTEM_SCHEMA,
                "release_id": release_id,
                "display_name": DISPLAY_NAME,
                "package_id": PACKAGE_ID,
                "product": PRODUCT,
                "product_id": PRODUCT_ID,
                "variant": VARIANT,
                "abi": ABI,
                "api_level": API_LEVEL,
                "guest_source_provenance": {
                    "path": "provenance/guest/managed-guest-provenance.json",
                    "sha256": sha256_file(guest_wrapper_dest),
                },
                "host_source_provenance": {
                    "path": "provenance/host/managed-host-provenance.json",
                    "sha256": sha256_file(host_wrapper_dest),
                },
                "copy_strategy": copy_report,
                "files": inventory_entries,
            }
        write_json_atomic(staging / "system.json", manifest)
        os.chmod(staging, 0o700)
        if host_package_info is not None:
            assert host_validator is not None
            try:
                host_validator.validate_package(staging, "fresh managed package staging")
            except Exception as error:
                fail(f"fresh managed package failed final validation: {error}")
        # The lock prevents another invocation targeting the same basename;
        # the final existence check protects the create-only contract before
        # publishing the fully checked tree.
        if lexists(output):
            fail(f"package output appeared during build; refusing to replace it: {output}")
        staging_stat = staging.lstat()
        staging_identity = (staging_stat.st_dev, staging_stat.st_ino)
        staged_manifest_sha256 = sha256_file(staging / "system.json")
        os.replace(staging, output)
        staging = None
        os.chmod(output, 0o700)
        if host_package_info is not None:
            assert host_validator is not None

            def remove_own_published_output() -> str:
                """Remove a failed publication only while it is still our tree."""
                try:
                    current = output.lstat()
                except FileNotFoundError:
                    return "the invalid published output was already removed"
                if (
                    not stat.S_ISDIR(current.st_mode)
                    or (current.st_dev, current.st_ino) != staging_identity
                ):
                    return (
                        "the output path no longer identifies this invocation's "
                        "published directory, so it was preserved"
                    )
                shutil.rmtree(output)
                return "the invalid published output was removed"

            try:
                published = host_validator.validate_package(output, "published managed package")
            except Exception as error:
                cleanup = remove_own_published_output()
                fail(
                    "published managed package failed validation: "
                    f"{error}; {cleanup}"
                )
            if (
                published["manifest_sha256"] != staged_manifest_sha256
                or sha256_file(output / "system.json") != staged_manifest_sha256
            ):
                cleanup = remove_own_published_output()
                fail(
                    "published managed package manifest changed during atomic "
                    f"publish; {cleanup}"
                )
        return output
    finally:
        if staging is not None and staging.exists():
            # ``inventory`` runs after the ownership marker is removed so the
            # marker cannot leak into a successful package.  A failure at
            # that point must still remove this invocation's private staging
            # tree; ``staging`` is a freshly-created, UUID-scoped path owned
            # by this call, so retaining the marker as a cleanup gate would
            # leave a boot image and host archive behind after a packaging
            # error.
            shutil.rmtree(staging)
        release_lock(lock)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    host_source = parser.add_mutually_exclusive_group(required=True)
    host_source.add_argument("--engine-receipt", type=Path, help="verified prepare-android-engine receipt")
    host_source.add_argument(
        "--host-system",
        type=Path,
        help="complete validated managed system whose host layer will be reused unchanged",
    )
    parser.add_argument("--guest-product-out", required=True, type=Path, help="Linux AOSP meomeo_arm64 product output")
    parser.add_argument("--guest-provenance", type=Path, help="guest provenance (default: product-out/meomeoplayer-provenance.txt)")
    parser.add_argument("--guest-manifest", type=Path, help="locked repo manifest (default: product-out/meomeoplayer-manifest.lock.xml)")
    parser.add_argument("--guest-source-hashes", type=Path, help="guest source hash inventory")
    parser.add_argument("--guest-artifact-hashes", type=Path, help="guest image hash inventory")
    parser.add_argument(
        "--guest-distribution-audit",
        type=Path,
        help=(
            "AOSP-only distribution audit generated by the clean Linux guest build "
            f"(default: product-out/{AOSP_ONLY_DISTRIBUTION_AUDIT_FILENAME})"
        ),
    )
    parser.add_argument("--guest-emulator-inputs", type=Path, help="canonical emulator/arm64-v8a hash inventory (default: product-out/meomeoplayer-emulator-inputs.sha256)")
    parser.add_argument("--guest-app-resources", type=Path, help="compiled Home/Root APK resource proof (default: product-out/meomeoplayer-app-resources.json)")
    parser.add_argument("--guest-wallpaper-resources", type=Path, help="compiled framework default-wallpaper resource proof (default: product-out/meomeoplayer-wallpaper-resources.json when recorded by the guest build)")
    parser.add_argument(
        "--platform-tools",
        type=Path,
        help="one complete platform-tools directory containing adb (required with --engine-receipt; included in --host-system)",
    )
    parser.add_argument("--emulator-format-root", type=Path, help="optional prevalidated emulator-format image root")
    parser.add_argument("--google-bundle", type=Path, help="Google build input; required for a normal package, must be prebaked by the same Linux guest build and is recorded by hash only")
    parser.add_argument("--development-without-google", action="store_true", help="explicit engineering export only; produces NOT_PROVIDED Google provenance and is not an installable MeoMeo Android system")
    parser.add_argument(
        "--aosp-only",
        action="store_true",
        help=(
            "explicit Google-free release export; requires EXCLUDED_FROM_BUILD "
            "guest provenance and a hash-bound clean-source distribution audit"
        ),
    )
    parser.add_argument(
        "--copy-mode",
        choices=COPY_MODES,
        default=COPY_MODE_BYTE_COPY,
        help=(
            "regular-file copy policy: byte-copy preserves the historical "
            "pipeline; required-clone uses Darwin clonefile(2) for files "
            f"of at least {CLONE_THRESHOLD_BYTES} bytes and fails without "
            "a COW clone"
        ),
    )
    parser.add_argument("--output", type=Path, help="new private package directory outside Documents")
    parser.add_argument("--release-id", help="safe immutable release ID")
    parser.add_argument("--json", action="store_true", help="print a JSON result")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    try:
        effective_argv = sys.argv[1:] if argv is None else argv
        arguments = parse_args(effective_argv)
        output = package(arguments)
        manifest = load_json(output / "system.json", "written managed-system manifest")
        result = {
            "status": "packaged",
            "package": str(output),
            "manifest": str(output / "system.json"),
            "copy_strategy": manifest.get("copy_strategy"),
        }
        print(json.dumps(result, sort_keys=True) if arguments.json else output)
        return 0
    except PackagingError as exc:
        print(f"package-meomeo-system: {exc}", file=sys.stderr)
        return 2
    except (OSError, ValueError, UnicodeError) as exc:
        print(f"package-meomeo-system: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
