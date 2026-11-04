from __future__ import annotations

import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
BUILD_SCRIPT = ROOT / "Scripts/build-android-guest.sh"
PACKAGE_SCRIPT = ROOT / "Scripts/package-meomeo-system.py"


def load_package_module():
    spec = importlib.util.spec_from_file_location(
        "package_meomeo_build_receipt_contract", PACKAGE_SCRIPT
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load package-meomeo-system.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def extract_build_receipt_validator() -> str:
    text = BUILD_SCRIPT.read_text(encoding="utf-8")
    marker = (
        'SYSTEMUI_CONTINUOUS_CORNERS_PATCH_INFO="$(python3 - '
        '"$SYSTEMUI_CONTINUOUS_CORNERS_PATCH_REPORT" <<\'PY\'\n'
    )
    start = text.index(marker) + len(marker)
    end = text.index("\nPY\n)", start)
    return text[start:end]


MODULE = load_package_module()
BUILD_RECEIPT_VALIDATOR = extract_build_receipt_validator()


def payload(source_files: tuple[dict[str, str], ...]) -> dict[str, object]:
    return {
        "schema": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RECEIPT_SCHEMA,
        "status": "already_applied",
        "aosp_tag": MODULE.AOSP_TAG,
        "source_project": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT,
        "source_project_revision": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_PROJECT_REVISION,
        "patch": {
            "path": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_RELATIVE,
            "sha256": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PATCH_SHA256,
        },
        "provenance_path": MODULE.SYSTEMUI_CONTINUOUS_CORNERS_PROVENANCE_RELATIVE,
        "scope": dict(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SCOPE),
        "source_files": [dict(record) for record in source_files],
        "runtime_verified": False,
    }


class BuildContinuousCornersReceiptValidatorTests(unittest.TestCase):
    def run_validator(self, value: dict[str, object]) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="meomeo-build-corners-receipt-") as raw:
            receipt = Path(raw) / "receipt.json"
            receipt.write_text(json.dumps(value, sort_keys=True) + "\n", encoding="utf-8")
            return subprocess.run(
                ["python3", "-", str(receipt)],
                input=BUILD_RECEIPT_VALIDATOR,
                text=True,
                capture_output=True,
                check=False,
            )

    def test_wrapper_accepts_exact_original_and_footer_successor_maps(self) -> None:
        for records in (
            MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES,
            MODULE.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES,
        ):
            with self.subTest(footer_successor=records is not MODULE.SYSTEMUI_CONTINUOUS_CORNERS_SOURCE_FILES):
                result = self.run_validator(payload(records))
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("status=already_applied", result.stdout)

    def test_wrapper_rejects_mixed_unknown_eleven_file_map(self) -> None:
        value = payload(MODULE.SYSTEMUI_CONTINUOUS_CORNERS_FOOTER_SUCCESSOR_SOURCE_FILES)
        rows = value["source_files"]
        assert isinstance(rows, list)
        rows[1] = {**rows[1], "sha256": "f" * 64}  # type: ignore[index]
        result = self.run_validator(copy.deepcopy(value))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exact footer-successor contract", result.stderr)


if __name__ == "__main__":
    unittest.main()
