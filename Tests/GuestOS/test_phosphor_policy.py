from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
VALIDATOR = ROOT / "GuestOS/systemui/phosphor/validate-phosphor.py"
MANIFEST = ROOT / "GuestOS/systemui/phosphor/provenance.json"
OVERLAY = (
    ROOT
    / "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/packages"
    / "SystemUI/res/drawable"
)


class PhosphorPolicyTests(unittest.TestCase):
    def test_manifest_is_pinned_and_vectors_are_present(self) -> None:
        manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        self.assertEqual(
            manifest["source"]["commit"],
            "2b75f3ad12b420c9504ef05df8d2564a28f8500e",
        )
        self.assertEqual(manifest["source"]["weight"], "bold")
        for entry in manifest["entries"]:
            self.assertTrue((OVERLAY / entry["resource"]).is_file())

    def test_validator_accepts_product_overlay_and_aosp_resource_names(self) -> None:
        manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory() as directory:
            source = (
                Path(directory)
                / "frameworks/base/packages/SystemUI/res/drawable"
            )
            source.mkdir(parents=True)
            for entry in manifest["entries"]:
                (source / entry["resource"]).write_text(
                    "<vector xmlns:android=\"http://schemas.android.com/apk/res/android\" />",
                    encoding="utf-8",
                )
            result = subprocess.run(
                [
                    sys.executable,
                    str(VALIDATOR),
                    "--aosp-root",
                    directory,
                ],
                cwd=ROOT,
                check=False,
                capture_output=True,
                text=True,
            )
            # The product vectors are validated first; the temporary source
            # files only exercise exact AOSP resource-name resolution.
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("AOSP r4 SystemUI drawable contract: PASS", result.stdout)

    def test_runtime_owned_animated_resources_are_not_overlaid(self) -> None:
        manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        names = {entry["resource"] for entry in manifest["entries"]}
        for protected in (
            "qs_flashlight_icon_on.xml",
            "qs_mic_access_on.xml",
            "qs_screen_record_icon_on.xml",
            "qs_location_icon_on.xml",
        ):
            self.assertNotIn(protected, names)

    def test_validator_rejects_a_manifest_from_a_different_commit(self) -> None:
        manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        manifest["entries"][0]["source_url"] = manifest["entries"][0][
            "source_url"
        ].replace(
            "2b75f3ad12b420c9504ef05df8d2564a28f8500e",
            "0" * 40,
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "wrong-commit.json"
            path.write_text(json.dumps(manifest), encoding="utf-8")
            result = subprocess.run(
                [sys.executable, str(VALIDATOR), "--manifest", str(path)],
                cwd=ROOT,
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("source URL is not pinned", result.stderr)

    def test_volume_vibrate_keeps_a_vibrate_semantic(self) -> None:
        manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
        mapping = {
            entry["resource"]: entry["phosphor"] for entry in manifest["entries"]
        }
        self.assertEqual(mapping["ic_volume_ringer_vibrate.xml"], "vibrate-bold.svg")
        self.assertEqual(
            mapping["ic_legacy_volume_ringer_vibrate.xml"], "vibrate-bold.svg"
        )

    def test_directional_arrows_preserve_aosp_rtl_mirroring(self) -> None:
        import xml.etree.ElementTree as ET

        android = "http://schemas.android.com/apk/res/android"
        for resource in (
            "ic_arrow_back.xml",
            "ic_arrow_forward.xml",
            "ic_legacy_speaker_mute.xml",
            "ic_legacy_speaker_on.xml",
            "ic_volume_off.xml",
        ):
            root = ET.parse(OVERLAY / resource).getroot()
            self.assertEqual(root.attrib.get(f"{{{android}}}autoMirrored"), "true")


if __name__ == "__main__":
    unittest.main()
