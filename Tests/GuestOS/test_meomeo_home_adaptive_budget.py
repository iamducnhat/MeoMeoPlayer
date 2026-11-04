from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
BUDGET_SOURCE = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/GuestHomeBudget.java"
)


class MeoMeoHomeAdaptiveBudgetTests(unittest.TestCase):
    def test_budget_helper_handles_font_scale_and_visual_floor(self) -> None:
        javac = shutil.which("javac")
        java = shutil.which("java")
        if javac is None or java is None:
            self.skipTest("JDK is required for the pure budget helper test")

        harness = """
package dev.meomeoplayer.home;

public final class BudgetHarness {
    private static void expect(String name, int expected, int actual) {
        if (expected != actual) {
            throw new AssertionError(name + ": expected " + expected + " but got " + actual);
        }
    }

    public static void main(String[] args) {
        // Host031's 400 x 225dp / fontScale 2 viewport: 85dp available,
        // with the measured two-line label needing 41dp. The 40dp glyph
        // therefore shrinks to 37dp while the cell remains a full target.
        expect("font2", 37, GuestHomeBudget.visualIconDpForViewport(
                85, 2, 2, 41, 1, 2, 40, 24));
        // Normal metrics preserve the authored 40dp compact glyph.
        expect("baseline", 40, GuestHomeBudget.visualIconDpForViewport(
                85, 2, 2, 24, 1, 2, 40, 24));
        // A very short viewport reaches the visual floor instead of changing
        // density, font scale, column count, or the 48dp hit area.
        expect("floor", 24, GuestHomeBudget.visualIconDpForViewport(
                50, 2, 2, 41, 1, 2, 40, 24));
        // More room never grows the icon above its baseline.
        expect("upper-bound", 40, GuestHomeBudget.visualIconDpForViewport(
                240, 2, 2, 41, 1, 2, 40, 24));

        // Native reference-caption policy: normal metrics keep five columns,
        // fontScale 2 derives a three-column support cap for the 400dp
        // content width, and a narrower viewport retains three without ever
        // shrinking the 48dp target.
        expect("normal-cap", 64,
                GuestHomeBudget.fontAwareReadableCellWidthCapPx(
                        352, 5, 8, 48, 1.0f));
        expect("font2-cap", 112,
                GuestHomeBudget.fontAwareReadableCellWidthCapPx(
                        352, 5, 8, 48, 2.0f));
        expect("normal-five", 5, GuestHomeBudget.adaptiveColumnCount(
                352, 5, 8, 48, 40, 4, 64));
        expect("font2-three", 3, GuestHomeBudget.adaptiveColumnCount(
                352, 5, 8, 48, 104, 4, 112));
        expect("narrow-three", 3, GuestHomeBudget.adaptiveColumnCount(
                280, 5, 8, 48, 104, 4, 88));
        expect("target-floor-three", 3, GuestHomeBudget.adaptiveColumnCount(
                160, 5, 8, 48, 104, 4, 48));
        expect("too-narrow-two", 2, GuestHomeBudget.adaptiveColumnCount(
                150, 5, 8, 48, 104, 4, 80));
        expect("bounded-readable", 80,
                GuestHomeBudget.boundedReadableCellWidthPx(104, 4, 48, 80));

        // A compact Home may keep four essential tiles in one row only when
        // the measured readable cell fits. A 64px cell fits the 352px
        // content width, while a scaled 112px reference cell does not; the
        // latter keeps three columns and exposes the second row through the
        // outer Home scroll instead of clipping its labels.
        expect("compact-single-row-readable", 4,
                GuestHomeBudget.compactSingleRowColumnCount(4, 3, 4,
                        352, 8, 48, 64));
        expect("compact-single-row-font2-readable", 3,
                GuestHomeBudget.compactSingleRowColumnCount(4, 3, 4,
                        352, 8, 48, 112));
        expect("compact-single-row-too-narrow", 3,
                GuestHomeBudget.compactSingleRowColumnCount(4, 3, 4,
                        200, 8, 48, 64));
        expect("compact-single-row-overflow", 3,
                GuestHomeBudget.compactSingleRowColumnCount(5, 3, 4,
                        352, 8, 48, 64));
    }
}
"""

        with tempfile.TemporaryDirectory(prefix="meomeo-home-budget-") as temp:
            temp_path = Path(temp)
            harness_path = temp_path / "BudgetHarness.java"
            harness_path.write_text(harness, encoding="utf-8")
            classes = temp_path / "classes"
            classes.mkdir()
            compile_result = subprocess.run(
                [
                    javac,
                    "-source",
                    "8",
                    "-target",
                    "8",
                    "-d",
                    str(classes),
                    str(BUDGET_SOURCE),
                    str(harness_path),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                compile_result.returncode,
                0,
                compile_result.stderr,
            )
            run_result = subprocess.run(
                [java, "-cp", str(classes), "dev.meomeoplayer.home.BudgetHarness"],
                check=False,
                capture_output=True,
                text=True,
            )
            self.assertEqual(run_result.returncode, 0, run_result.stderr)


if __name__ == "__main__":
    unittest.main()
