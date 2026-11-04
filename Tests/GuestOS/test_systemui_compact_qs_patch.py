from __future__ import annotations

import hashlib
import importlib.util
import json
import ast
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-compact-qs-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs.patch"
CONTINUOUS_CORNERS_PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-continuous-corners.patch"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json"
LEGACY_ORIGINAL_PATH_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-compact-qs-legacy-original-path.json"
)
V19_RECEIPT_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-compact-qs-v19-receipt.json"
)
V19_ACTUAL_NO_MIGRATION_RECEIPT_FIXTURE = (
    ROOT
    / "Tests/GuestOS/fixtures/systemui-compact-qs-v19-actual-no-migration-receipt.json"
)
V21_RECEIPT_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-compact-qs-v21-receipt.json"
)
V21_QS_GEOMETRY_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-qs-v21-dpi640-clipped.json"
)
V21_SOURCE_SIDECAR_FIXTURE = (
    ROOT / "Tests/GuestOS/fixtures/systemui-compact-qs-v21-source-sidecar.json"
)


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_compact_qs_patch", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the SystemUI compact QS patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SystemUICompactQSPatchTests(unittest.TestCase):
    def test_real_patch_matches_all_four_pinned_aosp_postimages(self) -> None:
        helper = load_helper()
        baseline = ROOT / "Tests/GuestOS/fixtures/systemui-r4-qs-baseline"
        origin = json.loads((baseline / "origin.json").read_text())
        self.assertEqual(origin["revision"], helper.SYSTEMUI_PROJECT_REVISION)
        self.assertEqual(len(origin["files"]), 4)
        with tempfile.TemporaryDirectory(prefix="meomeo-real-qs-patch-") as raw:
            root = Path(raw)
            for relative, expected in helper.SOURCE_FILES.items():
                source = baseline / helper.SYSTEMUI_PROJECT / relative
                data = source.read_bytes()
                self.assertEqual(hashlib.sha256(data).hexdigest(), expected["before_sha256"])
                blob = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
                self.assertEqual(blob, expected["blob_sha1"])
                destination = root / helper.SYSTEMUI_PROJECT / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, destination)
            helper.patch_command(root, PATCH, dry_run=True)
            helper.patch_command(root, PATCH, dry_run=False)
            for relative, expected in helper.SOURCE_FILES.items():
                with self.subTest(source=str(relative)):
                    actual = root / helper.SYSTEMUI_PROJECT / relative
                    self.assertEqual(hashlib.sha256(actual.read_bytes()).hexdigest(), expected["after_sha256"])

    def test_current_and_v21_patches_parse_with_git(self) -> None:
        """Reject malformed real patch hunks, independently of fixture hashes."""

        helper = load_helper()
        for path in (PATCH, ROOT / helper.V21_PATCH_RELATIVE):
            with self.subTest(patch=path.name):
                result = subprocess.run(
                    ["git", "apply", "--numstat", str(path)],
                    cwd=ROOT,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(result.stdout.strip().splitlines()), 4)

    def test_builder_embedded_compact_qs_contract_matches_helper_and_runs_after_patch(self) -> None:
        helper = load_helper()
        builder = (ROOT / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        marker = 'SYSTEMUI_COMPACT_QS_PATCH_INFO="$(python3 - "$SYSTEMUI_COMPACT_QS_PATCH_REPORT"'
        patch_section = builder.index(marker)
        source_start = builder.index("expected_source_files = [", patch_section)
        source_value_start = source_start + len("expected_source_files = ")
        layout_start = builder.index("expected_layout = {", source_value_start)
        embedded_sources = ast.literal_eval(builder[source_value_start:layout_start].strip())
        expected_sources = [
            {
                "path": str(helper.SYSTEMUI_PROJECT / relative),
                **values,
            }
            for relative, values in helper.SOURCE_FILES.items()
        ]
        self.assertEqual(embedded_sources, expected_sources)

        layout_value_start = layout_start + len("expected_layout = ")
        composition_start = builder.index("expected_composition = {", layout_value_start)
        embedded_layout = ast.literal_eval(builder[layout_value_start:composition_start].strip())
        self.assertEqual(embedded_layout, helper.CURRENT_LAYOUT_CONTRACT)

        composition_value_start = composition_start + len("expected_composition = ")
        schema_check = builder.index(
            'if value.get("schema") != "meomeoplayer.android16-systemui-compact-qs-patch.v1":',
            composition_value_start,
        )
        embedded_composition = ast.literal_eval(
            builder[composition_value_start:schema_check].strip()
        )
        self.assertEqual(embedded_composition, helper.COMPOSITION_CONTRACT)

        validator_position = builder.index(
            'python3 "$SYSTEMUI_OVERLAY_VALIDATOR" --aosp-root "$AOSP_ROOT"',
            composition_start,
        )
        patch_assert_position = builder.index(
            '[[ "$SYSTEMUI_COMPACT_QS_SOURCE_REVISION" == "45034f0663f960d9ee5fb0a101a4732b71f6e2f4" ]]',
            patch_section,
        )
        self.assertLess(patch_assert_position, validator_position)
        self.assertNotIn(
            '"after_sha256": "6b164a450a030cd10da10e05f49be44c6df0d5d3c011ad1213cb7f578d3de5bc"',
            builder[source_start:validator_position],
        )
        self.assertIn(
            '"after_sha256": "eab0d827c1427cb881c6bde5d938adba734829de7a4788d17b770415b17d851a"',
            builder[source_start:validator_position],
        )

    def test_historical_original_receipt_path_is_accepted(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_bytes(LEGACY_ORIGINAL_PATH_FIXTURE.read_bytes())
            value, _ = helper.validate_legacy_receipt(report)
            self.assertEqual(
                value["patch"]["path"],
                str(helper.HISTORICAL_LEGACY_PATCH_RELATIVE),
            )
            self.assertEqual(value["patch"]["sha256"], helper.LEGACY_PATCH_SHA256)

    def test_historical_receipt_rejects_unknown_patch_path(self) -> None:
        helper = load_helper()
        payload = json.loads(LEGACY_ORIGINAL_PATH_FIXTURE.read_text(encoding="utf-8"))
        payload["patch"]["path"] = "GuestOS/systemui/patches/unreviewed.patch"
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_text(json.dumps(payload), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_legacy_receipt(report)

    def test_historical_receipt_rejects_tampered_patch_hash(self) -> None:
        helper = load_helper()
        payload = json.loads(LEGACY_ORIGINAL_PATH_FIXTURE.read_text(encoding="utf-8"))
        payload["patch"]["sha256"] = "0" * 64
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-history-") as raw:
            report = Path(raw) / "receipt.json"
            report.write_text(json.dumps(payload), encoding="utf-8")
            with self.assertRaises(helper.PatchError):
                helper.validate_legacy_receipt(report)

    def test_actual_v9_composed_receipt_fixture_is_accepted(self) -> None:
        """Validate an optional real V9 receipt without making source changes."""

        helper = load_helper()
        fixture_value = os.environ.get("MEOMEO_SYSTEMUI_COMPACT_QS_V9_RECEIPT")
        if not fixture_value:
            self.skipTest(
                "set MEOMEO_SYSTEMUI_COMPACT_QS_V9_RECEIPT for the actual V9 receipt"
            )
        receipt = Path(fixture_value).expanduser()
        if not receipt.is_file():
            self.skipTest(f"the actual V9 receipt fixture is unavailable: {receipt}")
        value, _ = helper.validate_historical_composed_receipt(receipt)
        self.assertEqual(value["status"], "already_applied")
        self.assertEqual(value["composition"], helper.HISTORICAL_COMPOSITION_CONTRACT)
        self.assertEqual(
            value["composition"]["continuous_corners_tile_contract"]["patch_sha256"],
            "5009157ad157694b8ae717e852701c059937b31d0e5f9e898fe49f0cec53fc7f",
        )

    def test_patch_has_reviewed_sources_and_hash(self) -> None:
        helper = load_helper()
        payload = PATCH.read_bytes()
        self.assertEqual(hashlib.sha256(payload).hexdigest(), helper.PATCH_SHA256)
        text = payload.decode("utf-8")
        for relative in helper.SOURCE_FILES:
            self.assertIn(f"--- a/{helper.SYSTEMUI_PROJECT / relative}", text)
            self.assertIn(f"+++ b/{helper.SYSTEMUI_PROJECT / relative}", text)
        self.assertNotIn("LocalDensity.current.fontScale", text)
        self.assertNotIn(".requiredHeight(pageHeight)", text)
        self.assertNotIn("val pageRowCount = rows.coerceAtLeast(1)", text)
        self.assertNotIn("val pageHeight =", text)
        self.assertIn(
            "+        Column(modifier.requiredHeightIn(max = Dp.Infinity))", text
        )
        self.assertIn(
            "+                        .requiredHeightIn(",
            text,
        )
        self.assertIn("+                            min = Dimensions.TileMinimumHeight,", text)
        self.assertIn("+                            max = Dp.Infinity,", text)
        self.assertIn(
            "+                        modifier = Modifier.wrapContentHeight(unbounded = true)",
            text,
        )
        self.assertIn("clipToBounds()", text)
        self.assertIn("import androidx.compose.foundation.layout.heightIn", text)
        self.assertIn(".heightIn(min = TileHeight)", text)
        self.assertIn("meomeo_qs_compact_top_spacing", text)
        self.assertIn("meomeo_qs_compact_section_spacing", text)
        self.assertIn("compactTopSpacing > 0.dp", text)
        self.assertIn("verticalArrangement = spacedBy(compactSectionSpacing)", text)
        self.assertIn("-                .height(TileHeight)", text)
        self.assertIn("-            .height(TileHeight)", text)

    def test_v21_negative_fixture_captures_zero_scroll_range_for_overflowing_pager(self) -> None:
        """Keep the actual high-DPI failure as a source-level regression fixture.

        The fixture records the hierarchy geometry and the fresh-frame swipe
        result from V21.  It is deliberately a negative observation: it does
        not turn a historical runtime failure into a claim about the current
        patch, and it does not couple the test to a screenshot's capture
        timing.
        """

        value = json.loads(V21_QS_GEOMETRY_FIXTURE.read_text(encoding="utf-8"))
        self.assertEqual(value["schema"], "meomeoplayer.systemui-qs-clipping-negative.v1")
        self.assertEqual(value["configuration"]["density_dpi"], 640)
        self.assertEqual(value["configuration"]["font_scale"], 1.0)
        geometry = value["geometry"]
        pager = geometry["pager_viewport_px"]
        raw = geometry["candidate_tile_raw_bounds_px"]
        clipped = geometry["candidate_tile_clipped_bounds_px"]
        scroll_clipped = geometry["candidate_tile_scroll_clipped_bounds_px"]
        self.assertEqual(raw[:2], pager[:2])
        self.assertGreater(raw[3], pager[3])
        self.assertEqual(clipped[3], pager[3])
        self.assertEqual(scroll_clipped, clipped)
        self.assertGreaterEqual(
            raw[3] - raw[1], geometry["minimum_tile_height_px"]
        )
        self.assertEqual(
            geometry["natural_page_height_px"],
            geometry["natural_page_bottom_px"] - pager[1],
        )
        self.assertEqual(
            geometry["required_scroll_range_px"],
            geometry["natural_page_bottom_px"] - pager[3],
        )
        reveal = value["scroll_reveal"]
        self.assertTrue(reveal["attempted"])
        self.assertTrue(reveal["fresh_frame_observed"])
        self.assertFalse(reveal["bounds_changed"])

    def test_v21_source_sidecar_pins_actual_four_file_predecessor(self) -> None:
        """Keep V21's exact source state separate from the current contract."""

        helper = load_helper()
        value = json.loads(V21_SOURCE_SIDECAR_FIXTURE.read_text(encoding="utf-8"))
        self.assertEqual(
            value["schema"],
            "meomeoplayer.android16-systemui-compact-qs-v21-source-sidecar.v1",
        )
        self.assertEqual(
            value["source_project_revision"], helper.SYSTEMUI_PROJECT_REVISION
        )
        source_files = value["source_files"]
        self.assertEqual(len(source_files), 4)
        self.assertEqual(
            {entry["path"] for entry in source_files},
            {str(helper.SYSTEMUI_PROJECT / relative) for relative in helper.SOURCE_FILES},
        )
        self.assertEqual(
            source_files[1]["after_sha256"],
            "4b4fbe920cd3cf232802fd20763120c6a9e21f3ce38050d67686d8e0f18d4bfb",
        )
        self.assertNotEqual(
            source_files[1]["after_sha256"],
            helper.SOURCE_FILES[
                next(relative for relative in helper.SOURCE_FILES if relative.name == "PaginatedGridLayout.kt")
            ]["after_sha256"],
        )
        self.assertNotEqual(value["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertFalse(value["layout_contract"]["pager_required_height_overrides_viewport"])
        self.assertFalse(value["layout_contract"]["runtime_verified"])

        # When the retained QA freeze is mounted, verify the sidecar against
        # its actual immutable provenance bytes as an additional read-only
        # check.  The fixture remains portable when that external archive is
        # unavailable in a clean checkout.
        freeze_root = os.environ.get("MEOMEO_SYSTEMUI_COMPACT_QS_V21_SOURCE_FREEZE")
        if not freeze_root:
            return
        freeze = Path(freeze_root).expanduser()
        provenance = freeze / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs.json"
        if not provenance.is_file():
            self.skipTest(f"the actual V21 source freeze is unavailable: {freeze}")
        self.assertEqual(
            hashlib.sha256(provenance.read_bytes()).hexdigest(),
            value["source_freeze"]["provenance_sha256"],
        )
        observed = json.loads(provenance.read_text(encoding="utf-8"))
        self.assertEqual(
            [
                {
                    key: entry[key]
                    for key in ("path", "before_sha256", "after_sha256")
                }
                for entry in observed["source_files"]
            ],
            source_files,
        )
        self.assertEqual(observed["patch"], value["patch"])
        self.assertEqual(observed["helper"], value["helper"])

    def test_provenance_pins_adaptive_tile_composition(self) -> None:
        helper = load_helper()
        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(record["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertEqual(
            record["helper"]["path"],
            "GuestOS/systemui/apply-compact-qs-patch.py",
        )
        self.assertEqual(
            record["helper"]["sha256"],
            hashlib.sha256(HELPER.read_bytes()).hexdigest(),
        )
        self.assertEqual(
            record["layout_contract"],
            helper.CURRENT_LAYOUT_CONTRACT,
        )
        source_records = {entry["path"]: entry for entry in record["source_files"]}
        tile_relative = next(
            path for path in helper.SOURCE_FILES if path.name == "Tile.kt"
        )
        tile_path = str(helper.SYSTEMUI_PROJECT / tile_relative)
        self.assertEqual(
            source_records[tile_path]["after_sha256"],
            helper.SOURCE_FILES[tile_relative]["after_sha256"],
        )
        self.assertEqual(
            record["composition"],
            helper.COMPOSITION_CONTRACT,
        )
        self.assertEqual(
            record["composition"]["continuous_corners_tile_contract"]["patch_sha256"],
            hashlib.sha256(CONTINUOUS_CORNERS_PATCH.read_bytes()).hexdigest(),
        )
        predecessor = record["predecessors"]["legacy-v2-alpha2"]
        alpha2_patch = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-compact-qs-alpha2.patch"
        self.assertEqual(
            hashlib.sha256(alpha2_patch.read_bytes()).hexdigest(),
            helper.ALPHA2_PATCH_SHA256,
        )
        self.assertEqual(
            predecessor["patch"],
            {
                "path": str(helper.ALPHA2_PATCH_RELATIVE),
                "sha256": helper.ALPHA2_PATCH_SHA256,
            },
        )
        self.assertEqual(
            predecessor["full_state_hashes"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.ALPHA2_SOURCE_HASHES.items()
            ],
        )
        self.assertEqual(len(predecessor["source_files"]), 2)
        self.assertEqual(
            predecessor["tile_pristine_sha256"],
            helper.SOURCE_FILES[
                next(relative for relative in helper.SOURCE_FILES if relative.name == "Tile.kt")
            ]["before_sha256"],
        )
        alpha2_provenance = json.loads(
            (
                ROOT
                / "GuestOS/systemui/provenance/android-16.0.0_r4-compact-qs-alpha2.json"
            ).read_text(encoding="utf-8")
        )
        self.assertEqual(
            alpha2_provenance["patch"]["sha256"],
            helper.ALPHA2_PATCH_SHA256,
        )
        self.assertEqual(alpha2_provenance["receipt_contract"]["status"], "already_applied")
        historical = record["predecessors"]["legacy-v3-composed"]
        historical_patch = ROOT / helper.HISTORICAL_COMPOSED_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(historical_patch.read_bytes()).hexdigest(),
            helper.HISTORICAL_COMPOSED_PATCH_SHA256,
        )
        self.assertEqual(
            historical["patch"],
            {
                "path": str(helper.HISTORICAL_COMPOSED_PATCH_RELATIVE),
                "receipt_path": str(helper.HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE),
                "sha256": helper.HISTORICAL_COMPOSED_PATCH_SHA256,
            },
        )
        self.assertEqual(
            historical["full_state_hashes"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.historical_composed_source_hashes().items()
            ],
        )
        self.assertEqual(
            historical["layout_contract"], helper.HISTORICAL_COMPOSED_LAYOUT_CONTRACT
        )
        v19 = record["predecessors"]["legacy-v19"]
        v19_patch = ROOT / helper.V19_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(v19_patch.read_bytes()).hexdigest(),
            helper.V19_PATCH_SHA256,
        )
        self.assertEqual(
            v19["patch"],
            {
                "path": str(helper.V19_PATCH_RELATIVE),
                "receipt_path": str(helper.V19_RECEIPT_PATCH_RELATIVE),
                "sha256": helper.V19_PATCH_SHA256,
            },
        )
        self.assertEqual(
            v19["full_state_hashes"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.v19_source_hashes().items()
            ],
        )
        self.assertEqual(v19["layout_contract"], helper.V19_LAYOUT_CONTRACT)
        self.assertEqual(v19["receipt_archive_suffix"], helper.V19_REPORT_SUFFIX)

    def test_patch_keeps_one_bounded_viewport_with_unbounded_scroll_content(self) -> None:
        text = PATCH.read_text(encoding="utf-8")
        # The short-height profile needs the existing Compose scroll owner to
        # measure its content beyond the weighted viewport.  The outer Box is
        # the only bounded/clipped viewport; its inner Column owns the single
        # vertical scroll and reports the full pager/label height.  This makes
        # the footer remain a sibling while every tile remains reachable.
        self.assertIn("+                    Box(", text)
        self.assertIn("+                                .clipToBounds()", text)
        self.assertIn("+                        Column(", text)
        self.assertIn("+                                Modifier.verticalScroll(scrollState)", text)
        self.assertIn(
            "+        Column(modifier.requiredHeightIn(max = Dp.Infinity))", text
        )
        self.assertNotIn("LocalDensity.current.fontScale", text)
        self.assertNotIn("+                        .requiredHeight(pageHeight)", text)
        self.assertNotIn("+            val pageRowCount = rows.coerceAtLeast(1)", text)
        self.assertNotIn("+            val pageHeight =", text)
        self.assertIn("+                        .requiredHeightIn(", text)
        self.assertIn("+                            min = Dimensions.TileMinimumHeight,", text)
        self.assertIn("+                            max = Dp.Infinity,", text)
        self.assertIn(
            "+                        modifier = Modifier.wrapContentHeight(unbounded = true)",
            text,
        )
        self.assertIn("-                                .verticalScroll(scrollState)", text)
        self.assertIn("Modifier.fillMaxSize()", text)
        self.assertIn(".clipToBounds()", text)
        added_vertical_scroll = [
            line for line in text.splitlines() if line.startswith("+") and "verticalScroll(" in line
        ]
        self.assertEqual(
            added_vertical_scroll,
            ["+                                Modifier.verticalScroll(scrollState)"],
        )
        self.assertIn(
            "+        Column(modifier.requiredHeightIn(max = Dp.Infinity))", text
        )
        self.assertNotIn("wrapContentHeight(unbounded = false)", text)

    def test_helper_applies_and_resumes_exact_fixture(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            source.write_text("package example\n\nfun value() = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            before = hashlib.sha256(source.read_bytes()).hexdigest()
            after_text = "package example\n\nfun value() = 2\n"
            after = hashlib.sha256(after_text.encode("utf-8")).hexdigest()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()

            patch = root / "fixture.patch"
            patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 2\n",
                encoding="utf-8",
            )

            helper.SYSTEMUI_PROJECT_REVISION = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            helper.SOURCE_FILES = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": after,
                }
            }
            helper.PATCH_SHA256 = hashlib.sha256(patch.read_bytes()).hexdigest()
            report = root / "receipt.json"

            first = helper.apply_patch(root, report, patch)
            self.assertEqual(first["status"], "applied")
            self.assertEqual(
                first["source_inventory_roles"],
                {
                    "patch": "systemui-compact-qs-patch",
                    "helper": "systemui-compact-qs-patch-script",
                    "checkout_report": "systemui-compact-qs-patch-report",
                    "exported_report": "systemui-compact-qs-patch-report-export",
                },
            )
            self.assertEqual(source.read_text(encoding="utf-8"), after_text)
            self.assertEqual(json.loads(report.read_text(encoding="utf-8"))["status"], "applied")

            second = helper.apply_patch(root, report, patch)
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(source.read_text(encoding="utf-8"), after_text)

    def test_helper_migrates_exact_v9_composed_four_file_state(self) -> None:
        """Reverse V9's three-file postimage only with the fourth-file guard."""

        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-v9-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            baseline_text = "package example\nfun value() = 0\n"
            historical_text = "package example\nfun value() = 1\n"
            current_text = "package example\nfun value() = 2\n"
            relative_paths = list(helper.SOURCE_FILES)
            for relative in relative_paths:
                path = project / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"],
                check=True,
            )
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"],
                check=True,
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()

            def patch_for(paths: list[Path], replacement: str) -> bytes:
                chunks: list[str] = []
                for relative in paths:
                    source_path = f"frameworks/base/{relative}"
                    chunks.extend(
                        [
                            f"--- a/{source_path}\n",
                            f"+++ b/{source_path}\n",
                            "@@ -1,2 +1,2 @@\n",
                            " package example\n",
                            "-fun value() = 0\n",
                            f"+fun value() = {replacement}\n",
                        ]
                    )
                return "".join(chunks).encode("utf-8")

            old_patch_bytes = patch_for(relative_paths[:3], "1")
            current_patch_bytes = patch_for(relative_paths, "2")
            (root / "old.patch").write_bytes(old_patch_bytes)
            (root / "historical.patch").write_bytes(old_patch_bytes)
            current_patch = root / "current.patch"
            current_patch.write_bytes(current_patch_bytes)
            subprocess.run(
                ["patch", "--batch", "--forward", "--fuzz=0", "-p1", "-d", str(root)],
                input=old_patch_bytes,
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )

            def contract(paths: list[Path], after: str) -> dict[Path, dict[str, str]]:
                result: dict[Path, dict[str, str]] = {}
                for relative in paths:
                    blob = subprocess.check_output(
                        ["git", "-C", str(project), "rev-parse", f"HEAD:{relative}"],
                        text=True,
                    ).strip()
                    result[relative] = {
                        "blob_sha1": blob,
                        "before_sha256": hashlib.sha256(baseline_text.encode()).hexdigest(),
                        "after_sha256": hashlib.sha256(after.encode()).hexdigest(),
                    }
                return result

            current_contract = contract(relative_paths, current_text)
            historical_contract = contract(relative_paths[:3], historical_text)
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "already_applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(historical_contract),
                "patch": {
                    "path": "old.patch",
                    "sha256": hashlib.sha256(old_patch_bytes).hexdigest(),
                },
                "layout_contract": {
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
                },
                "composition": helper.HISTORICAL_COMPOSITION_CONTRACT,
                "source_inventory_roles": helper.SOURCE_INVENTORY_ROLES,
                "runtime_verified": False,
            }
            report = root / "receipt.json"
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                name: getattr(helper, name)
                for name in (
                    "SYSTEMUI_PROJECT_REVISION",
                    "PATCH_RELATIVE",
                    "PATCH_SHA256",
                    "SOURCE_FILES",
                    "HISTORICAL_COMPOSED_SOURCE_FILES",
                    "HISTORICAL_COMPOSED_PATCH_RELATIVE",
                    "HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE",
                    "HISTORICAL_COMPOSED_PATCH_SHA256",
                    "HISTORICAL_COMPOSED_LAYOUT_CONTRACT",
                    "HISTORICAL_COMPOSED_REPORT_SUFFIX",
                )
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch_bytes).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.HISTORICAL_COMPOSED_SOURCE_FILES = historical_contract
                helper.HISTORICAL_COMPOSED_PATCH_RELATIVE = Path("historical.patch")
                helper.HISTORICAL_COMPOSED_RECEIPT_PATCH_RELATIVE = Path("old.patch")
                helper.HISTORICAL_COMPOSED_PATCH_SHA256 = hashlib.sha256(old_patch_bytes).hexdigest()
                helper.HISTORICAL_COMPOSED_LAYOUT_CONTRACT = old_record["layout_contract"]
                helper.HISTORICAL_COMPOSED_REPORT_SUFFIX = ".legacy-v3.json"
                result = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(result["migration"]["from"], "legacy-v3-composed")
            self.assertEqual((root / "receipt.legacy-v3.json").read_bytes(), old_raw)
            for relative in relative_paths:
                self.assertEqual((project / relative).read_text(encoding="utf-8"), current_text)

    def test_v18_predecessor_artifact_and_layout_contract_are_pinned(self) -> None:
        helper = load_helper()
        predecessor = ROOT / helper.V18_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(predecessor.read_bytes()).hexdigest(),
            helper.V18_PATCH_SHA256,
        )
        pager = next(
            values
            for relative, values in helper.V18_SOURCE_FILES.items()
            if relative.name == "PaginatedGridLayout.kt"
        )
        self.assertEqual(
            pager["after_sha256"],
            "732199b730adf8b531af8bde3a130fc8e524ebe4d51270c8af06615d53490393",
        )
        self.assertNotIn(
            "pager_intrinsic_height_measurement",
            helper.V18_LAYOUT_CONTRACT,
        )

        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        historical = record["predecessors"]["legacy-v18"]
        self.assertEqual(historical["patch"]["sha256"], helper.V18_PATCH_SHA256)
        self.assertEqual(
            historical["receipt_archive_suffix"], helper.V18_REPORT_SUFFIX
        )
        self.assertEqual(
            historical["full_state_hashes"],
            [
                {
                    "path": str(helper.SYSTEMUI_PROJECT / relative),
                    "sha256": digest,
                }
                for relative, digest in helper.v18_source_hashes().items()
            ],
        )
        self.assertEqual(historical["layout_contract"], helper.V18_LAYOUT_CONTRACT)

    def test_v19_predecessor_artifact_and_actual_receipt_are_pinned(self) -> None:
        helper = load_helper()
        predecessor = ROOT / helper.V19_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(predecessor.read_bytes()).hexdigest(),
            helper.V19_PATCH_SHA256,
        )
        pager = next(
            values
            for relative, values in helper.V19_SOURCE_FILES.items()
            if relative.name == "PaginatedGridLayout.kt"
        )
        self.assertEqual(
            pager["after_sha256"],
            "1fbe1255eb193679fa61c75bce992224545d92e5fbe3b0ff0943f73c87dccb3c",
        )
        self.assertNotEqual(
            pager["after_sha256"],
            helper.V18_SOURCE_FILES[
                next(
                    relative
                    for relative in helper.V18_SOURCE_FILES
                    if relative.name == "PaginatedGridLayout.kt"
                )
            ]["after_sha256"],
        )
        value, raw = helper.validate_v19_receipt(V19_RECEIPT_FIXTURE)
        self.assertEqual(value["status"], "applied")
        self.assertEqual(value["patch"]["sha256"], helper.V19_PATCH_SHA256)
        self.assertEqual(value["source_files"], helper.source_file_records(helper.V19_SOURCE_FILES))
        self.assertEqual(value["layout_contract"], helper.V19_LAYOUT_CONTRACT)
        self.assertEqual(
            hashlib.sha256(raw).hexdigest(),
            "f0306c219d513324de8667cd027a3fbd680bae09976d04c8557a0480fbc86fe9",
        )

    def test_actual_v19_receipt_without_migration_history_is_accepted(self) -> None:
        """Accept the captured idempotent V19 receipt without inventing V18 history."""

        helper = load_helper()
        value, raw = helper.validate_v19_receipt(
            V19_ACTUAL_NO_MIGRATION_RECEIPT_FIXTURE
        )
        self.assertEqual(value["status"], "already_applied")
        self.assertNotIn("migration", value)
        self.assertEqual(
            hashlib.sha256(raw).hexdigest(),
            "0ef80e5c58581c7d383dd888e2814ec7435fe4c8941393ef6fb736c66eb13f37",
        )

        # A fresh pristine V19 application emits the same contract with the
        # other producer status and no predecessor history.  Exercise that
        # state without rewriting the captured remote bytes.
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-v19-receipt-") as raw_dir:
            fresh_path = Path(raw_dir) / "fresh-v19-receipt.json"
            fresh_value = dict(value)
            fresh_value["status"] = "applied"
            fresh_value.pop("migration", None)
            fresh_path.write_text(
                json.dumps(fresh_value, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            fresh_validated, _ = helper.validate_v19_receipt(fresh_path)
            self.assertEqual(fresh_validated["status"], "applied")

    def test_v21_predecessor_artifact_and_retained_receipt_are_pinned(self) -> None:
        helper = load_helper()
        predecessor = ROOT / helper.V21_PATCH_RELATIVE
        self.assertEqual(
            hashlib.sha256(predecessor.read_bytes()).hexdigest(),
            helper.V21_PATCH_SHA256,
        )
        pager = next(
            values
            for relative, values in helper.V21_SOURCE_FILES.items()
            if relative.name == "PaginatedGridLayout.kt"
        )
        self.assertEqual(
            pager["after_sha256"],
            "4b4fbe920cd3cf232802fd20763120c6a9e21f3ce38050d67686d8e0f18d4bfb",
        )
        value, raw = helper.validate_v21_receipt(V21_RECEIPT_FIXTURE)
        self.assertEqual(value["status"], "applied")
        self.assertEqual(value["patch"]["sha256"], helper.V21_PATCH_SHA256)
        self.assertEqual(
            value["source_files"], helper.source_file_records(helper.V21_SOURCE_FILES)
        )
        self.assertEqual(value["layout_contract"], helper.V21_LAYOUT_CONTRACT)
        self.assertEqual(hashlib.sha256(raw).hexdigest(), helper.V21_RECEIPT_SHA256)
        provenance = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        predecessor_record = provenance["predecessors"]["legacy-v21"]
        self.assertEqual(
            predecessor_record["patch"]["sha256"], helper.V21_PATCH_SHA256
        )
        self.assertEqual(
            predecessor_record["receipt_archive_suffix"], helper.V21_REPORT_SUFFIX
        )
        self.assertEqual(
            predecessor_record["full_state_hashes"],
            [
                {"path": str(helper.SYSTEMUI_PROJECT / relative), "sha256": digest}
                for relative, digest in helper.v21_source_hashes().items()
            ],
        )

        # The retained fixture is byte-bound; changing even a status field
        # cannot turn an unrelated receipt into a V21 migration input.
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-v21-receipt-") as raw_dir:
            tampered = Path(raw_dir) / "tampered.json"
            tampered_value = dict(value)
            tampered_value["status"] = "already_applied"
            tampered.write_text(
                json.dumps(tampered_value, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            with self.assertRaises(helper.PatchError):
                helper.validate_v21_receipt(tampered)

    def test_helper_migrates_v21_state_archives_receipt_and_is_idempotent(self) -> None:
        """Exercise the exact V21 predecessor -> candidate transition."""

        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-v21-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            baseline_text = "package example\nfun value() = 0\n"
            predecessor_text = "package example\nfun value() = 1\n"
            current_text = "package example\nfun value() = 2\n"
            relative_paths = list(helper.SOURCE_FILES)
            for relative in relative_paths:
                path = project / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"],
                check=True,
            )
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"],
                check=True,
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()

            def patch_for(old_value: str, new_value: str) -> bytes:
                chunks: list[str] = []
                for relative in relative_paths:
                    source_path = f"frameworks/base/{relative}"
                    chunks.extend(
                        [
                            f"--- a/{source_path}\n",
                            f"+++ b/{source_path}\n",
                            "@@ -1,2 +1,2 @@\n",
                            " package example\n",
                            f"-fun value() = {old_value}\n",
                            f"+fun value() = {new_value}\n",
                        ]
                    )
                return "".join(chunks).encode("utf-8")

            v21_patch_bytes = patch_for("0", "1")
            # The migration reverses V21 to the clean baseline before applying
            # the complete candidate patch, so the candidate is baseline -> 2.
            current_patch_bytes = patch_for("0", "2")
            v21_patch = root / "v21.patch"
            v21_patch.write_bytes(v21_patch_bytes)
            current_patch = root / "current.patch"
            current_patch.write_bytes(current_patch_bytes)
            subprocess.run(
                ["git", "-C", str(project), "apply", "-p3", str(v21_patch)],
                check=True,
            )

            def contract(after_text: str) -> dict[Path, dict[str, str]]:
                return {
                    relative: {
                        "blob_sha1": subprocess.check_output(
                            ["git", "-C", str(project), "rev-parse", f"HEAD:{relative}"],
                            text=True,
                        ).strip(),
                        "before_sha256": hashlib.sha256(
                            baseline_text.encode()
                        ).hexdigest(),
                        "after_sha256": hashlib.sha256(after_text.encode()).hexdigest(),
                    }
                    for relative in relative_paths
                }

            current_contract = contract(current_text)
            v21_contract = contract(predecessor_text)
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(v21_contract),
                "patch": {
                    "path": "old.patch",
                    "sha256": hashlib.sha256(v21_patch_bytes).hexdigest(),
                },
                "layout_contract": dict(helper.V21_LAYOUT_CONTRACT),
                "composition": helper.COMPOSITION_CONTRACT,
                "source_inventory_roles": helper.SOURCE_INVENTORY_ROLES,
                "runtime_verified": False,
                "migration": {
                    "from": "legacy-v19",
                    "legacy_patch": {
                        "archive_path": str(helper.V19_PATCH_RELATIVE),
                        "path": str(helper.V19_RECEIPT_PATCH_RELATIVE),
                        "sha256": helper.V19_PATCH_SHA256,
                    },
                    "legacy_receipt": {
                        "archive_path": ".meomeoplayer-systemui-compact-qs-patch.legacy-v19.json",
                        "sha256": "0ef80e5c58581c7d383dd888e2814ec7435fe4c8941393ef6fb736c66eb13f37",
                    },
                    "reverse": "git-apply-reverse-check-p3",
                },
            }
            report = root / "receipt.json"
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                name: getattr(helper, name)
                for name in (
                    "SYSTEMUI_PROJECT_REVISION",
                    "PATCH_RELATIVE",
                    "PATCH_SHA256",
                    "SOURCE_FILES",
                    "V21_PATCH_RELATIVE",
                    "V21_RECEIPT_PATCH_RELATIVE",
                    "V21_PATCH_SHA256",
                    "V21_RECEIPT_SHA256",
                    "V21_SOURCE_FILES",
                    "V21_LAYOUT_CONTRACT",
                    "V21_REPORT_SUFFIX",
                )
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch_bytes).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.V21_PATCH_RELATIVE = Path("v21.patch")
                helper.V21_RECEIPT_PATCH_RELATIVE = Path("old.patch")
                helper.V21_PATCH_SHA256 = hashlib.sha256(v21_patch_bytes).hexdigest()
                helper.V21_RECEIPT_SHA256 = hashlib.sha256(old_raw).hexdigest()
                helper.V21_SOURCE_FILES = v21_contract
                helper.V21_LAYOUT_CONTRACT = dict(old_record["layout_contract"])
                helper.V21_REPORT_SUFFIX = ".legacy-v21.json"

                # A mixed predecessor state must fail before any receipt is
                # archived or source is reversed.
                tampered_source = project / relative_paths[0]
                tampered_source.write_text("package example\nfun value() = x\n", encoding="utf-8")
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
                self.assertFalse((root / "receipt.legacy-v21.json").exists())
                tampered_source.write_text(predecessor_text, encoding="utf-8")

                # A changed retained receipt is rejected before source mutation.
                bad_report = root / "bad-receipt.json"
                bad_value = dict(old_record)
                bad_value["status"] = "already_applied"
                bad_report.write_text(
                    json.dumps(bad_value, indent=2, sort_keys=True) + "\n",
                    encoding="utf-8",
                )
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, bad_report, current_patch)
                self.assertEqual(
                    [
                        (project / relative).read_text(encoding="utf-8")
                        for relative in relative_paths
                    ],
                    [predecessor_text] * len(relative_paths),
                )

                result = helper.apply_patch(root, report, current_patch)
                repeated = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(result["migration"]["from"], "legacy-v21")
            self.assertEqual(repeated["status"], "already_applied")
            self.assertEqual((root / "receipt.legacy-v21.json").read_bytes(), old_raw)
            for relative in relative_paths:
                self.assertEqual(
                    (project / relative).read_text(encoding="utf-8"), current_text
                )

    def test_v19_optional_migration_history_rejects_partial_record(self) -> None:
        """An optional history field remains strict when a producer includes it."""

        helper = load_helper()
        value = json.loads(V19_ACTUAL_NO_MIGRATION_RECEIPT_FIXTURE.read_text())
        value["migration"] = {
            "from": "legacy-v18",
            "legacy_patch": {
                "path": str(helper.V18_RECEIPT_PATCH_RELATIVE),
                "archive_path": str(helper.V18_PATCH_RELATIVE),
                "sha256": helper.V18_PATCH_SHA256,
            },
        }
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-v19-invalid-") as raw_dir:
            invalid_path = Path(raw_dir) / "invalid-v19-receipt.json"
            invalid_path.write_text(
                json.dumps(value, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            with self.assertRaises(helper.PatchError):
                helper.validate_v19_receipt(invalid_path)

    def test_helper_migrates_actual_v19_contract_shape_and_rejects_mixed_state(self) -> None:
        """Replay the captured V19 receipt contract with an isolated source tree."""

        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-v19-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            baseline_text = "package example\nfun value() = 0\n"
            predecessor_text = "package example\nfun value() = 1\n"
            current_text = "package example\nfun value() = 2\n"
            relative_paths = list(helper.SOURCE_FILES)
            for relative in relative_paths:
                path = project / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"],
                check=True,
            )
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"],
                check=True,
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()

            def patch_for(replacement: str) -> bytes:
                chunks: list[str] = []
                for relative in relative_paths:
                    source_path = f"frameworks/base/{relative}"
                    chunks.extend(
                        [
                            f"--- a/{source_path}\n",
                            f"+++ b/{source_path}\n",
                            "@@ -1,2 +1,2 @@\n",
                            " package example\n",
                            f"-fun value() = {replacement[0]}\n",
                            f"+fun value() = {replacement[1]}\n",
                        ]
                    )
                return "".join(chunks).encode("utf-8")

            v19_patch_bytes = patch_for("01")
            current_patch_bytes = patch_for("02")
            v19_patch = root / "v19.patch"
            v19_patch.write_bytes(v19_patch_bytes)
            current_patch = root / "current.patch"
            current_patch.write_bytes(current_patch_bytes)
            subprocess.run(
                ["git", "-C", str(project), "apply", "-p3", str(v19_patch)],
                check=True,
            )

            def contract(after_text: str) -> dict[Path, dict[str, str]]:
                return {
                    relative: {
                        "blob_sha1": subprocess.check_output(
                            ["git", "-C", str(project), "rev-parse", f"HEAD:{relative}"],
                            text=True,
                        ).strip(),
                        "before_sha256": hashlib.sha256(
                            baseline_text.encode()
                        ).hexdigest(),
                        "after_sha256": hashlib.sha256(after_text.encode()).hexdigest(),
                    }
                    for relative in relative_paths
                }

            current_contract = contract(current_text)
            v19_contract = contract(predecessor_text)
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(v19_contract),
                "patch": {
                    "path": "old.patch",
                    "sha256": hashlib.sha256(v19_patch_bytes).hexdigest(),
                },
                "layout_contract": dict(helper.V19_LAYOUT_CONTRACT),
                "composition": helper.COMPOSITION_CONTRACT,
                "source_inventory_roles": helper.SOURCE_INVENTORY_ROLES,
                "runtime_verified": False,
                "migration": {
                    "from": "legacy-v18",
                    "legacy_patch": {
                        "path": "old-v18.patch",
                        "archive_path": "v18.patch",
                        "sha256": "v18-sha",
                    },
                    "legacy_receipt": {
                        "archive_path": "v18-receipt.legacy-v18.json",
                        "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
                    },
                    "reverse": "git-apply-reverse-check-p3",
                },
            }
            report = root / "receipt.json"
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                name: getattr(helper, name)
                for name in (
                    "SYSTEMUI_PROJECT_REVISION",
                    "PATCH_RELATIVE",
                    "PATCH_SHA256",
                    "SOURCE_FILES",
                    "V19_PATCH_RELATIVE",
                    "V19_RECEIPT_PATCH_RELATIVE",
                    "V19_PATCH_SHA256",
                    "V19_SOURCE_FILES",
                    "V19_LAYOUT_CONTRACT",
                    "V19_REPORT_SUFFIX",
                    "V18_PATCH_RELATIVE",
                    "V18_RECEIPT_PATCH_RELATIVE",
                    "V18_PATCH_SHA256",
                )
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("old.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch_bytes).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.V19_PATCH_RELATIVE = Path("v19.patch")
                helper.V19_RECEIPT_PATCH_RELATIVE = Path("old.patch")
                helper.V19_PATCH_SHA256 = hashlib.sha256(v19_patch_bytes).hexdigest()
                helper.V19_SOURCE_FILES = v19_contract
                helper.V19_LAYOUT_CONTRACT = dict(old_record["layout_contract"])
                helper.V19_REPORT_SUFFIX = ".legacy-v19.json"
                helper.V18_PATCH_RELATIVE = Path("v18.patch")
                helper.V18_RECEIPT_PATCH_RELATIVE = Path("old-v18.patch")
                helper.V18_PATCH_SHA256 = "v18-sha"

                # A single unknown file prevents both receipt validation and
                # source mutation; this is the mixed-state guard.
                tampered = project / relative_paths[0]
                tampered.write_text("package example\nfun value() = x\n", encoding="utf-8")
                before_rejected = {
                    relative: (project / relative).read_bytes()
                    for relative in relative_paths
                }
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
                self.assertEqual(
                    {
                        relative: (project / relative).read_bytes()
                        for relative in relative_paths
                    },
                    before_rejected,
                )
                self.assertFalse((root / "receipt.legacy-v19.json").exists())
                tampered.write_text(predecessor_text, encoding="utf-8")

                result = helper.apply_patch(root, report, current_patch)
                repeated = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(result["migration"]["from"], "legacy-v19")
            self.assertEqual(repeated["status"], "already_applied")
            self.assertEqual((root / "receipt.legacy-v19.json").read_bytes(), old_raw)
            for relative in relative_paths:
                self.assertEqual(
                    (project / relative).read_text(encoding="utf-8"), current_text
                )

    def test_helper_migrates_exact_v18_four_file_state_repeat_and_rejects_unknown(self) -> None:
        """Migrate V18's complete four-file tuple and reject a tampered tuple."""

        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-v18-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            baseline_text = "package example\nfun value() = 0\n"
            predecessor_text = "package example\nfun value() = 1\n"
            current_text = "package example\nfun value() = 2\n"
            relative_paths = list(helper.SOURCE_FILES)
            for relative in relative_paths:
                path = project / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"],
                check=True,
            )
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"],
                check=True,
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()

            def patch_for(replacement: str) -> bytes:
                chunks: list[str] = []
                for relative in relative_paths:
                    source_path = f"frameworks/base/{relative}"
                    chunks.extend(
                        [
                            f"--- a/{source_path}\n",
                            f"+++ b/{source_path}\n",
                            "@@ -1,2 +1,2 @@\n",
                            " package example\n",
                            f"-fun value() = {replacement[0]}\n",
                            f"+fun value() = {replacement[1]}\n",
                        ]
                    )
                return "".join(chunks).encode("utf-8")

            v18_patch_bytes = patch_for("01")
            current_patch_bytes = patch_for("02")
            v18_patch = root / "v18.patch"
            v18_patch.write_bytes(v18_patch_bytes)
            current_patch = root / "current.patch"
            current_patch.write_bytes(current_patch_bytes)
            subprocess.run(
                ["patch", "--batch", "--forward", "--fuzz=0", "-p1", "-d", str(root)],
                input=v18_patch_bytes,
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )

            def contract(after_text: str) -> dict[Path, dict[str, str]]:
                return {
                    relative: {
                        "blob_sha1": subprocess.check_output(
                            ["git", "-C", str(project), "rev-parse", f"HEAD:{relative}"],
                            text=True,
                        ).strip(),
                        "before_sha256": hashlib.sha256(
                            baseline_text.encode()
                        ).hexdigest(),
                        "after_sha256": hashlib.sha256(
                            after_text.encode()
                        ).hexdigest(),
                    }
                    for relative in relative_paths
                }

            current_contract = contract(current_text)
            v18_contract = contract(predecessor_text)
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(v18_contract),
                "patch": {
                    "path": "old.patch",
                    "sha256": hashlib.sha256(v18_patch_bytes).hexdigest(),
                },
                "layout_contract": dict(helper.V18_LAYOUT_CONTRACT),
                "composition": helper.COMPOSITION_CONTRACT,
                "source_inventory_roles": dict(helper.SOURCE_INVENTORY_ROLES),
                "runtime_verified": False,
            }
            report = root / "receipt.json"
            old_raw = (
                json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            )
            report.write_bytes(old_raw)

            overridden = {
                name: getattr(helper, name)
                for name in (
                    "SYSTEMUI_PROJECT_REVISION",
                    "PATCH_RELATIVE",
                    "PATCH_SHA256",
                    "V18_PATCH_RELATIVE",
                    "V18_RECEIPT_PATCH_RELATIVE",
                    "V18_PATCH_SHA256",
                    "V18_SOURCE_FILES",
                    "V18_LAYOUT_CONTRACT",
                    "V18_REPORT_SUFFIX",
                    "SOURCE_FILES",
                )
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch_bytes).hexdigest()
                helper.V18_PATCH_RELATIVE = Path("v18.patch")
                helper.V18_RECEIPT_PATCH_RELATIVE = Path("old.patch")
                helper.V18_PATCH_SHA256 = hashlib.sha256(v18_patch_bytes).hexdigest()
                helper.V18_SOURCE_FILES = v18_contract
                helper.V18_LAYOUT_CONTRACT = dict(old_record["layout_contract"])
                helper.V18_REPORT_SUFFIX = ".legacy-v18.json"
                helper.SOURCE_FILES = current_contract

                tampered = project / relative_paths[0]
                tampered.write_text("package example\nfun value() = x\n", encoding="utf-8")
                before_rejected = {
                    relative: (project / relative).read_bytes()
                    for relative in relative_paths
                }
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
                self.assertEqual(
                    {
                        relative: (project / relative).read_bytes()
                        for relative in relative_paths
                    },
                    before_rejected,
                )
                self.assertFalse((root / "receipt.legacy-v18.json").exists())
                tampered.write_text(predecessor_text, encoding="utf-8")

                result = helper.apply_patch(root, report, current_patch)
                repeated = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(result["migration"]["from"], "legacy-v18")
            self.assertEqual(repeated["status"], "already_applied")
            self.assertEqual((root / "receipt.legacy-v18.json").read_bytes(), old_raw)
            for relative in relative_paths:
                self.assertEqual(
                    (project / relative).read_text(encoding="utf-8"), current_text
                )

    def test_helper_migrates_exact_legacy_fixture_and_archives_receipt(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-migrate-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            baseline_text = "package example\n\nfun value() = 1\n"
            legacy_text = "package example\n\nfun value() = 2\n"
            current_text = "package example\n\nfun value() = 3\n"
            source.write_text(baseline_text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()

            legacy_patch = root / "legacy.patch"
            legacy_patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 2\n",
                encoding="utf-8",
            )
            current_patch = root / "current.patch"
            current_patch.write_text(
                "--- a/frameworks/base/Example.kt\n"
                "+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n"
                " package example\n"
                " \n"
                "-fun value() = 1\n"
                "+fun value() = 3\n",
                encoding="utf-8",
            )
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=legacy_patch.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            before = hashlib.sha256(baseline_text.encode("utf-8")).hexdigest()
            legacy_after = hashlib.sha256(legacy_text.encode("utf-8")).hexdigest()
            current_after = hashlib.sha256(current_text.encode("utf-8")).hexdigest()
            old_contract = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": legacy_after,
                }
            }
            current_contract = {
                Path("Example.kt"): {
                    "blob_sha1": blob,
                    "before_sha256": before,
                    "after_sha256": current_after,
                }
            }
            report = root / "receipt.json"
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "already_applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(old_contract),
                # This is the real pre-rename receipt spelling.  The fixture
                # must exercise the full migration path, not only the
                # receipt validator.
                "patch": {
                    "path": str(helper.HISTORICAL_LEGACY_PATCH_RELATIVE),
                    "sha256": hashlib.sha256(legacy_patch.read_bytes()).hexdigest(),
                },
                "layout_contract": dict(helper.LEGACY_LAYOUT_CONTRACT),
                "source_inventory_roles": dict(helper.SOURCE_INVENTORY_ROLES),
                "runtime_verified": False,
            }
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "LEGACY_PATCH_RELATIVE": helper.LEGACY_PATCH_RELATIVE,
                "LEGACY_PATCH_SHA256": helper.LEGACY_PATCH_SHA256,
                "SOURCE_FILES": helper.SOURCE_FILES,
                "LEGACY_SOURCE_FILES": helper.LEGACY_SOURCE_FILES,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.LEGACY_PATCH_RELATIVE = Path("legacy.patch")
                helper.LEGACY_PATCH_SHA256 = hashlib.sha256(legacy_patch.read_bytes()).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.LEGACY_SOURCE_FILES = old_contract
                result = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(source.read_text(encoding="utf-8"), current_text)
            archived = root / "receipt.legacy-v1.json"
            self.assertEqual(archived.read_bytes(), old_raw)
            self.assertEqual(
                json.loads(report.read_text(encoding="utf-8"))["migration"]["from"],
                "legacy-v1",
            )

    def test_helper_migrates_alpha2_two_file_state_with_pristine_tile_guard(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-alpha2-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = {
                "ExampleQ.kt": "package example\n\nfun qs() = 1\n",
                "ExamplePager.kt": "package example\n\nfun pager() = 1\n",
                "Tile.kt": "package example\n\nfun tile() = 1\n",
            }
            alpha2 = {
                "ExampleQ.kt": "package example\n\nfun qs() = 2\n",
                "ExamplePager.kt": "package example\n\nfun pager() = 2\n",
            }
            current = {
                "ExampleQ.kt": "package example\n\nfun qs() = 3\n",
                "ExamplePager.kt": "package example\n\nfun pager() = 3\n",
                "Tile.kt": "package example\n\nfun tile() = 2\n",
            }
            for relative, text in source.items():
                (project / relative).write_text(text, encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "."], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()

            def patch_for(values: dict[str, str]) -> bytes:
                body = []
                for relative, text in values.items():
                    original = source[relative].splitlines()
                    replacement = text.splitlines()
                    body.extend(
                        [
                            f"--- a/frameworks/base/{relative}\n",
                            f"+++ b/frameworks/base/{relative}\n",
                            "@@ -1,3 +1,3 @@\n",
                            f" {original[0]}\n",
                            " \n",
                            f"-{original[2]}\n",
                            f"+{replacement[2]}\n",
                        ]
                    )
                return "".join(body).encode("utf-8")

            alpha2_patch = root / "alpha2.patch"
            alpha2_patch.write_bytes(patch_for(alpha2))
            current_patch = root / "current.patch"
            current_patch.write_bytes(patch_for(current))
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "-p1",
                    "-d",
                    str(root),
                ],
                input=alpha2_patch.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )

            def contract(relative: str, before: str, after: str) -> dict[str, str]:
                blob = subprocess.check_output(
                    ["git", "-C", str(project), "rev-parse", f"HEAD:{relative}"],
                    text=True,
                ).strip()
                return {
                    "blob_sha1": blob,
                    "before_sha256": hashlib.sha256(before.encode()).hexdigest(),
                    "after_sha256": hashlib.sha256(after.encode()).hexdigest(),
                }

            current_contract = {
                Path("ExampleQ.kt"): contract("ExampleQ.kt", source["ExampleQ.kt"], current["ExampleQ.kt"]),
                Path("ExamplePager.kt"): contract(
                    "ExamplePager.kt", source["ExamplePager.kt"], current["ExamplePager.kt"]
                ),
                Path("Tile.kt"): contract("Tile.kt", source["Tile.kt"], current["Tile.kt"]),
            }
            alpha2_contract = {
                relative: {
                    **current_contract[relative],
                    "after_sha256": hashlib.sha256(
                        alpha2[relative.name].encode()
                    ).hexdigest(),
                }
                for relative in (Path("ExampleQ.kt"), Path("ExamplePager.kt"))
            }
            report = root / "receipt.json"
            old_record = {
                "schema": helper.REPORT_SCHEMA,
                "status": "already_applied",
                "aosp_tag": helper.AOSP_TAG,
                "source_project": str(helper.SYSTEMUI_PROJECT),
                "source_project_revision": revision,
                "source_files": helper.source_file_records(alpha2_contract),
                "patch": {
                    "path": str(Path("alpha2.patch")),
                    "sha256": hashlib.sha256(alpha2_patch.read_bytes()).hexdigest(),
                },
                "layout_contract": dict(helper.ALPHA2_LAYOUT_CONTRACT),
                "source_inventory_roles": dict(helper.SOURCE_INVENTORY_ROLES),
                "runtime_verified": False,
            }
            old_raw = json.dumps(old_record, indent=2, sort_keys=True).encode("utf-8") + b"\n"
            report.write_bytes(old_raw)

            overridden = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "ALPHA2_PATCH_RELATIVE": helper.ALPHA2_PATCH_RELATIVE,
                "ALPHA2_PATCH_SHA256": helper.ALPHA2_PATCH_SHA256,
                "SOURCE_FILES": helper.SOURCE_FILES,
                "ALPHA2_SOURCE_FILES": helper.ALPHA2_SOURCE_FILES,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.ALPHA2_PATCH_RELATIVE = Path("alpha2.patch")
                helper.ALPHA2_PATCH_SHA256 = hashlib.sha256(alpha2_patch.read_bytes()).hexdigest()
                helper.SOURCE_FILES = current_contract
                helper.ALPHA2_SOURCE_FILES = alpha2_contract
                tile_path = project / "Tile.kt"
                tile_path.write_text("package example\n\nfun tile() = tampered\n", encoding="utf-8")
                before_rejected = {
                    relative: (project / relative).read_bytes()
                    for relative in source
                }
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
                self.assertEqual(
                    {
                        relative: (project / relative).read_bytes()
                        for relative in source
                    },
                    before_rejected,
                )
                self.assertFalse((root / "receipt.legacy-v2.json").exists())
                tile_path.write_text(source["Tile.kt"], encoding="utf-8")
                result = helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)

            self.assertEqual(result["status"], "applied")
            self.assertEqual(result["migration"]["from"], "legacy-v2-alpha2")
            self.assertEqual(
                result["migration"]["tile_pristine_sha256"],
                current_contract[Path("Tile.kt")]["before_sha256"],
            )
            self.assertEqual(
                (root / "receipt.legacy-v2.json").read_bytes(),
                old_raw,
            )
            for relative, text in current.items():
                self.assertEqual((project / relative).read_text(encoding="utf-8"), text)

    def test_helper_rejects_legacy_state_without_exact_receipt(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="meomeo-systemui-compact-qs-reject-") as raw:
            root = Path(raw)
            project = root / "frameworks/base"
            project.mkdir(parents=True)
            source = project / "Example.kt"
            source.write_text("package example\n\nfun value() = 1\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(project), "config", "user.name", "Test"], check=True
            )
            subprocess.run(["git", "-C", str(project), "add", "Example.kt"], check=True)
            subprocess.run(
                ["git", "-C", str(project), "commit", "-q", "-m", "fixture"], check=True
            )
            revision = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD"], text=True
            ).strip()
            blob = subprocess.check_output(
                ["git", "-C", str(project), "rev-parse", "HEAD:Example.kt"], text=True
            ).strip()
            old_text = "package example\n\nfun value() = 2\n"
            source.write_text(old_text, encoding="utf-8")
            before = hashlib.sha256("package example\n\nfun value() = 1\n".encode()).hexdigest()
            old_after = hashlib.sha256(old_text.encode()).hexdigest()
            new_text = "package example\n\nfun value() = 3\n"
            new_after = hashlib.sha256(new_text.encode()).hexdigest()
            legacy_patch = root / "legacy.patch"
            legacy_patch.write_text(
                "--- a/frameworks/base/Example.kt\n+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n package example\n \n-fun value() = 1\n+fun value() = 2\n",
                encoding="utf-8",
            )
            current_patch = root / "current.patch"
            current_patch.write_text(
                "--- a/frameworks/base/Example.kt\n+++ b/frameworks/base/Example.kt\n"
                "@@ -1,3 +1,3 @@\n package example\n \n-fun value() = 1\n+fun value() = 3\n",
                encoding="utf-8",
            )
            # The fixture state is intentionally old, but the receipt is
            # missing.  The helper must fail before git apply can mutate it.
            report = root / "receipt.json"
            original = source.read_bytes()
            overridden = {
                "SYSTEMUI_PROJECT_REVISION": helper.SYSTEMUI_PROJECT_REVISION,
                "PATCH_RELATIVE": helper.PATCH_RELATIVE,
                "PATCH_SHA256": helper.PATCH_SHA256,
                "LEGACY_PATCH_RELATIVE": helper.LEGACY_PATCH_RELATIVE,
                "LEGACY_PATCH_SHA256": helper.LEGACY_PATCH_SHA256,
                "SOURCE_FILES": helper.SOURCE_FILES,
                "LEGACY_SOURCE_FILES": helper.LEGACY_SOURCE_FILES,
            }
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("current.patch")
                helper.PATCH_SHA256 = hashlib.sha256(current_patch.read_bytes()).hexdigest()
                helper.LEGACY_PATCH_RELATIVE = Path("legacy.patch")
                helper.LEGACY_PATCH_SHA256 = hashlib.sha256(legacy_patch.read_bytes()).hexdigest()
                helper.SOURCE_FILES = {
                    Path("Example.kt"): {
                        "blob_sha1": blob,
                        "before_sha256": before,
                        "after_sha256": new_after,
                    }
                }
                helper.LEGACY_SOURCE_FILES = {
                    Path("Example.kt"): {
                        "blob_sha1": blob,
                        "before_sha256": before,
                        "after_sha256": old_after,
                    }
                }
                with self.assertRaises(helper.PatchError):
                    helper.apply_patch(root, report, current_patch)
            finally:
                for name, value in overridden.items():
                    setattr(helper, name, value)
            self.assertEqual(source.read_bytes(), original)
            self.assertFalse((root / "receipt.legacy-v1.json").exists())


if __name__ == "__main__":
    unittest.main()
