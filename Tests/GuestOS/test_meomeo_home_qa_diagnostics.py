from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
DIAGNOSTICS = (
    ROOT
    / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/HomeQaDiagnostics.java"
)


class MeoMeoHomeQaDiagnosticsTests(unittest.TestCase):
    """Exercise the QA counter's observable contract on a host JVM.

    The Android launcher is intentionally not started here.  Small Android
    stubs make the counter's reset, aggregation, and JSON snapshot behavior
    testable without a guest, while the platform APK build is checked by the
    existing build receipt and the real build script.
    """

    def test_snapshot_aggregates_events_and_reset_discards_old_counts(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-home-qa-test-") as raw:
            root = Path(raw)
            src = root / "src"
            classes = root / "classes"
            for directory in (
                src / "android/os",
                src / "android/util",
                src / "dev/meomeoplayer/home",
            ):
                directory.mkdir(parents=True)

            (src / "android/os/SystemClock.java").write_text(
                """package android.os;
public final class SystemClock {
  private SystemClock() {}
  public static long elapsedRealtime() { return 1234L; }
}
""",
                encoding="utf-8",
            )
            (src / "android/util/Log.java").write_text(
                """package android.util;
public final class Log {
  private Log() {}
  public static int i(String tag, String message) { return message.length(); }
}
""",
                encoding="utf-8",
            )
            (src / "dev/meomeoplayer/home/HomeQaBuildConfig.java").write_text(
                """package dev.meomeoplayer.home;
final class HomeQaBuildConfig {
  static final boolean ENABLED = true;
  private HomeQaBuildConfig() {}
}
""",
                encoding="utf-8",
            )
            (src / "dev/meomeoplayer/home/HomeQaDiagnosticsTest.java").write_text(
                """package dev.meomeoplayer.home;
public final class HomeQaDiagnosticsTest {
  public static void main(String[] args) {
    HomeQaDiagnostics diagnostics = new HomeQaDiagnostics();
    diagnostics.countGlobalLayout();
    diagnostics.countGlobalLayout();
    diagnostics.countGlobalLayoutListener("registered");
    diagnostics.countGlobalLayoutListener("unregistered");
    diagnostics.countGlobalLayoutListener("stale_ignored");
    diagnostics.countWindowInsets();
    diagnostics.countLayoutMutation("grid_protection", "padding");
    diagnostics.countFrostedSync("search_pill", "changed");
    diagnostics.countFrostedDraw("search_pill");
    String snapshot = diagnostics.snapshot("test");
    if (!snapshot.contains(\"\\\"global_layout\\\":2\")) {
      throw new AssertionError(snapshot);
    }
    if (!snapshot.contains(\"\\\"global_layout_listener_registered\\\":1\")
        || !snapshot.contains(\"\\\"global_layout_listener_unregistered\\\":1\")
        || !snapshot.contains(\"\\\"global_layout_listener_stale_ignored\\\":1\")) {
      throw new AssertionError(snapshot);
    }
    if (!snapshot.contains(\"\\\"window_insets\\\":1\")) {
      throw new AssertionError(snapshot);
    }
    if (!snapshot.contains(\"\\\"layout_mutation_grid_protection_padding\\\":1\")) {
      throw new AssertionError(snapshot);
    }
    if (!snapshot.contains(\"\\\"frosted_sync_search_pill_changed\\\":1\")) {
      throw new AssertionError(snapshot);
    }
    diagnostics.reset();
    String reset = diagnostics.snapshot("after_reset");
    if (reset.contains(\"global_layout\") || reset.contains(\"window_insets\")) {
      throw new AssertionError(reset);
    }
  }
}
""",
                encoding="utf-8",
            )

            result = subprocess.run(
                [
                    "javac",
                    "-source",
                    "8",
                    "-target",
                    "8",
                    "-d",
                    str(classes),
                    str(src / "android/os/SystemClock.java"),
                    str(src / "android/util/Log.java"),
                    str(src / "dev/meomeoplayer/home/HomeQaBuildConfig.java"),
                    str(DIAGNOSTICS),
                    str(src / "dev/meomeoplayer/home/HomeQaDiagnosticsTest.java"),
                ],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout)

            result = subprocess.run(
                [
                    "java",
                    "-cp",
                    str(classes),
                    "dev.meomeoplayer.home.HomeQaDiagnosticsTest",
                ],
                cwd=ROOT,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stdout)

    def test_diagnostic_surface_is_qa_only_and_not_a_runtime_timer(self) -> None:
        source = DIAGNOSTICS.read_text(encoding="utf-8")
        config = (
            ROOT
            / "GuestTools/MeoMeoHome/src/dev/meomeoplayer/home/HomeQaBuildConfig.java"
        ).read_text(encoding="utf-8")
        self.assertIn("ACTION_DUMP", source)
        self.assertIn("SystemClock.elapsedRealtime", source)
        self.assertNotIn("postDelayed", source)
        self.assertNotIn("scheduleAtFixedRate", source)
        self.assertIn("ENABLED = false", config)


if __name__ == "__main__":
    unittest.main()
