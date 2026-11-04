from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import re
import unittest


REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "Scripts/package-meomeo-system.py"
BUILD_SCRIPT = REPO / "Scripts/build-android-guest.sh"


def load_packager():
    spec = importlib.util.spec_from_file_location("package_meomeo_system_hash_contract", SCRIPT)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUISourceContractHashTests(unittest.TestCase):
    def test_bound_systemui_helpers_and_patches_match_tracked_bytes(self) -> None:
        module = load_packager()
        bindings = (
            (
                "battery helper",
                REPO / module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_SHA256,
            ),
            (
                "battery patch",
                REPO / module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_RELATIVE,
                module.SYSTEMUI_STATUSBAR_BATTERY_PATCH_SHA256,
            ),
            (
                "compact QS helper",
                REPO / module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact QS patch",
                REPO / module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_PATCH_SHA256,
            ),
            (
                "compact QS V18 predecessor patch",
                REPO / module.SYSTEMUI_COMPACT_QS_V18_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256,
            ),
            (
                "compact QS provenance",
                REPO / module.SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_PROVENANCE_SHA256,
            ),
            (
                "compact QS legacy predecessor patch",
                REPO / module.SYSTEMUI_COMPACT_QS_LEGACY_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_LEGACY_PATCH_SHA256,
            ),
            (
                "compact QS Alpha2 predecessor patch",
                REPO / module.SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256,
            ),
            (
                "compact QS Alpha2 predecessor provenance",
                REPO / module.SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_SHA256,
            ),
            (
                "SystemUI overlay validator",
                REPO / module.SYSTEMUI_OVERLAY_VALIDATOR_RELATIVE,
                module.SYSTEMUI_OVERLAY_VALIDATOR_SHA256,
            ),
            (
                "compact notification-width helper",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact notification-width patch",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SHA256,
            ),
            (
                "compact notification-scroll helper",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact notification-scroll patch",
                REPO / module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SHA256,
            ),
            (
                "continuous corners helper",
                REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_SHA256,
            ),
            (
                "continuous corners patch",
                REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE,
                module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
            ),
            (
                "continuous corners legacy predecessor patch",
                REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_RELATIVE,
                module.SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_SHA256,
            ),
            (
                "continuous corners provenance",
                REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE,
                module.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_SHA256,
            ),
            (
                "compact QS footer helper",
                REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256,
            ),
            (
                "compact QS footer patch",
                REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256,
            ),
            (
                "compact QS footer provenance",
                REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_SHA256,
            ),
            (
                "compact QS footer validator",
                REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_RELATIVE,
                module.SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256,
            ),
        )
        for label, path, expected in bindings:
            self.assertTrue(path.is_file(), f"missing {label}: {path}")
            observed = hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertEqual(observed, expected, f"{label} hash is not bound to its source")

    def test_build_shell_binds_current_systemui_contracts_and_legacy_battery(self) -> None:
        module = load_packager()
        text = BUILD_SCRIPT.read_text(encoding="utf-8")

        def assignment(name: str) -> str:
            match = re.search(rf'^%s="([^"]+)"$' % re.escape(name), text, re.MULTILINE)
            self.assertIsNotNone(match, f"missing build-shell assignment: {name}")
            return match.group(1)  # type: ignore[union-attr]

        current_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp.patch"
        current_helper = REPO / "GuestOS/systemui/apply-statusbar-battery-patch.py"
        legacy_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-statusbar-battery-dp-legacy.patch"
        self.assertEqual(
            hashlib.sha256(current_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(current_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(legacy_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH_EXPECTED_SHA256"),
        )
        width_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-width.patch"
        width_helper = REPO / "GuestOS/systemui/apply-compact-notification-width-patch.py"
        self.assertEqual(
            hashlib.sha256(width_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(width_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_WIDTH_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        scroll_patch = REPO / "GuestOS/systemui/patches/android-16.0.0_r4-compact-notification-scroll.patch"
        scroll_helper = REPO / "GuestOS/systemui/apply-compact-notification-scroll-patch.py"
        self.assertEqual(
            hashlib.sha256(scroll_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(scroll_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        compact_qs_patch = REPO / module.SYSTEMUI_COMPACT_QS_PATCH_RELATIVE
        compact_qs_v18_patch = REPO / module.SYSTEMUI_COMPACT_QS_V18_PATCH_RELATIVE
        compact_qs_v19_patch = REPO / module.SYSTEMUI_COMPACT_QS_V19_PATCH_RELATIVE
        compact_qs_helper = REPO / module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_RELATIVE
        compact_qs_provenance = REPO / module.SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE
        compact_qs_legacy_patch = REPO / module.SYSTEMUI_COMPACT_QS_LEGACY_PATCH_RELATIVE
        compact_qs_alpha2_patch = REPO / module.SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_RELATIVE
        compact_qs_alpha2_provenance = REPO / module.SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_RELATIVE
        overlay_validator = REPO / module.SYSTEMUI_OVERLAY_VALIDATOR_RELATIVE
        self.assertEqual(
            hashlib.sha256(compact_qs_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_v18_patch.read_bytes()).hexdigest(),
            module.SYSTEMUI_COMPACT_QS_V18_PATCH_SHA256,
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_v19_patch.read_bytes()).hexdigest(),
            module.SYSTEMUI_COMPACT_QS_V19_PATCH_SHA256,
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_provenance.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_PROVENANCE_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_legacy_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_LEGACY_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_alpha2_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(compact_qs_alpha2_provenance.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(overlay_validator.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_OVERLAY_VALIDATOR_EXPECTED_SHA256"),
        )
        self.assertIn("systemui-compact-qs-legacy-patch", text)
        self.assertIn("systemui-compact-qs-v18-patch", text)
        self.assertIn("systemui-compact-qs-v19-patch", text)
        self.assertIn("systemui-compact-qs-alpha2-patch", text)
        self.assertIn("systemui-compact-qs-alpha2-provenance", text)
        self.assertIn('python3 "$SYSTEMUI_OVERLAY_VALIDATOR" --aosp-root "$AOSP_ROOT"', text)
        corners_patch = REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE
        corners_legacy_patch = REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_RELATIVE
        corners_helper = REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_RELATIVE
        corners_provenance = REPO / module.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE
        self.assertEqual(
            hashlib.sha256(corners_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_CONTINUOUS_CORNERS_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(corners_legacy_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(corners_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(corners_provenance.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_EXPECTED_SHA256"),
        )
        footer_patch = REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_RELATIVE
        footer_helper = REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_RELATIVE
        footer_provenance = REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE
        footer_validator = REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_RELATIVE
        self.assertEqual(
            hashlib.sha256(footer_patch.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_FOOTER_PATCH_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(footer_helper.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(footer_provenance.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_EXPECTED_SHA256"),
        )
        self.assertEqual(
            hashlib.sha256(footer_validator.read_bytes()).hexdigest(),
            assignment("SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_EXPECTED_SHA256"),
        )
        self.assertIn("--legacy-patch \"$SYSTEMUI_STATUSBAR_BATTERY_LEGACY_PATCH\"", text)
        self.assertIn('== "migrated_from_legacy"', text)
        self.assertIn("systemui-compact-qs-provenance", text)
        self.assertIn("heightIn_minimum_72dp_intrinsic_content", text)
        self.assertIn("continuous_corners_tile_contract", text)
        self.assertIn("SYSTEMUI_CONTINUOUS_CORNERS_LEGACY_PATCH", text)
        self.assertIn('report.get("status") not in {"restored", "migrated", "already_preimage", "not_applied"}', text)
        footer_apply = text.index("SYSTEMUI_COMPACT_QS_FOOTER_PATCH_INFO=")
        corners_report = text.index("SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT_SHA256=")
        footer_validate = text.index('python3 "$SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR" --aosp-root "$AOSP_ROOT"')
        self.assertGreater(footer_apply, corners_report)
        self.assertGreater(footer_validate, footer_apply)

    def test_footer_provenance_matches_package_contract(self) -> None:
        module = load_packager()
        provenance = json.loads(
            (REPO / module.SYSTEMUI_COMPACT_QS_FOOTER_PROVENANCE_RELATIVE).read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(provenance["patch"]["sha256"], module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SHA256)
        self.assertEqual(provenance["helper"]["sha256"], module.SYSTEMUI_COMPACT_QS_FOOTER_PATCH_SCRIPT_SHA256)
        self.assertEqual(provenance["validator"]["sha256"], module.SYSTEMUI_COMPACT_QS_FOOTER_VALIDATOR_SHA256)
        self.assertEqual(
            [
                {
                    key: record[key]
                    for key in ("path", "before_sha256", "after_sha256")
                }
                for record in provenance["source_files"]
            ],
            [
                {
                    key: record[key]
                    for key in ("path", "before_sha256", "after_sha256")
                }
                for record in module.SYSTEMUI_COMPACT_QS_FOOTER_SOURCE_FILES
            ],
        )
        self.assertEqual(
            {
                key: provenance["layout_contract"][key]
                for key in module.SYSTEMUI_COMPACT_QS_FOOTER_LAYOUT_CONTRACT
            },
            module.SYSTEMUI_COMPACT_QS_FOOTER_LAYOUT_CONTRACT,
        )
        self.assertEqual(provenance["application_order"], list(module.SYSTEMUI_COMPACT_QS_FOOTER_APPLICATION_ORDER))
        evidence = provenance["v15_actual_evidence"]
        for key in ("source_material_root", "source_manifest_path", "png_path", "xml_path"):
            self.assertFalse(Path(evidence[key]).is_absolute(), key)

    def test_compact_qs_static_provenance_matches_package_contract(self) -> None:
        module = load_packager()
        provenance = json.loads(
            (REPO / module.SYSTEMUI_COMPACT_QS_PROVENANCE_RELATIVE).read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(provenance["patch"]["sha256"], module.SYSTEMUI_COMPACT_QS_PATCH_SHA256)
        self.assertEqual(
            provenance["helper"]["sha256"],
            module.SYSTEMUI_COMPACT_QS_PATCH_SCRIPT_SHA256,
        )
        self.assertEqual(
            [
                {
                    key: record[key]
                    for key in ("path", "blob_sha1", "before_sha256", "after_sha256")
                }
                for record in provenance["source_files"]
            ],
            [dict(record) for record in module.SYSTEMUI_COMPACT_QS_SOURCE_FILES],
        )
        self.assertEqual(provenance["layout_contract"], module.SYSTEMUI_COMPACT_QS_LAYOUT_CONTRACT)
        self.assertEqual(provenance["composition"], module.SYSTEMUI_COMPACT_QS_COMPOSITION_CONTRACT)

        predecessor = provenance["predecessors"]["legacy-v2-alpha2"]
        self.assertEqual(
            predecessor["patch"]["sha256"], module.SYSTEMUI_COMPACT_QS_ALPHA2_PATCH_SHA256
        )
        self.assertEqual(
            predecessor["provenance"], module.SYSTEMUI_COMPACT_QS_ALPHA2_PROVENANCE_RELATIVE
        )

    def test_scroll_patch_precedes_overlay_resource_validation(self) -> None:
        """The scroll patch declares the resource consumed by the overlay."""
        text = BUILD_SCRIPT.read_text(encoding="utf-8")
        patch_apply = text.index("SYSTEMUI_COMPACT_NOTIFICATION_SCROLL_PATCH_INFO=")
        overlay_validation = text.index(
            'python3 "$SYSTEMUI_OVERLAY_VALIDATOR" --aosp-root "$AOSP_ROOT"'
        )
        self.assertLess(
            patch_apply,
            overlay_validation,
            "the source resource must exist before overlay resource validation",
        )

    def test_continuous_corners_binds_only_the_reviewed_footer_successor_variant(self) -> None:
        module = load_packager()
        base = [dict(record) for record in module.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES]
        successor = [
            dict(record)
            for record in module.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES
        ]
        self.assertEqual(len(base), 11)
        self.assertEqual(len(successor), 11)
        self.assertEqual(
            [record["path"] for record in successor],
            [record["path"] for record in base],
        )
        self.assertEqual(
            [
                (before["path"], before["sha256"], after["sha256"])
                for before, after in zip(base, successor)
                if before != after
            ],
            [
                (
                    "frameworks/base/packages/SystemUI/compose/features/src/com/android/systemui/qs/footer/ui/compose/FooterActions.kt",
                    "eb1143e135a7e28572192249dc06ee7b0c7f03a49bfe6c544e2767a212ac68b7",
                    "9791c80d2e745a630e3a3429d0beb332987d977a8608e400df92353a9dcbe2e5",
                )
            ],
        )
        text = BUILD_SCRIPT.read_text(encoding="utf-8")
        self.assertIn("expected_footer_successor_files", text)
        self.assertIn("expected_source_file_variants", text)
        self.assertIn("not in expected_source_file_variants", text)


if __name__ == "__main__":
    unittest.main()
