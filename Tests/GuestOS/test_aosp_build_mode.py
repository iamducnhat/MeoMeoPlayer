"""Exercise Google input isolation before the Linux builder can touch a checkout."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AOSPBuildModeTests(unittest.TestCase):
    def invoke(self, *arguments):
        with tempfile.TemporaryDirectory() as temporary:
            shim = Path(temporary) / "host.sh"
            # Stop at the host preflight on every platform; no repo/download runs.
            shim.write_text("uname() { echo Darwin; }\n")
            environment = dict(os.environ, BASH_ENV=str(shim))
            environment.pop("MEOMEOPLAYER_GMS_BUNDLE", None)
            return subprocess.run(
                ["bash", str(ROOT / "Scripts/build-android-guest.sh"), *arguments],
                env=environment, capture_output=True, text=True, timeout=10,
            )

    def testAOSPModeNeedsNoGoogleInputAndStopsBeforeNonLinuxDownload(self):
        result = self.invoke("--aosp-only")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Linux is required", result.stderr)
        self.assertNotIn("requires an operator-provided GMS bundle", result.stderr)

    def testAOSPModeRejectsGoogleBundleBeforeOpeningIt(self):
        result = self.invoke("--aosp-only", "--gms-bundle", "/nonexistent-test-bundle")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Google-free build mode cannot be combined", result.stderr)

    def testDistributionEngineeringAndGoogleModesAreMutuallyExclusive(self):
        for first, second in [("--aosp-only", "--require-gms"), ("--require-gms", "--aosp-only"), ("--aosp-only", "--development-without-google"), ("--development-without-google", "--aosp-only")]:
            with self.subTest(first=first, second=second):
                result = self.invoke(first, second)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("mutually exclusive", result.stderr)

    def testDefaultModeStillRequiresGoogleInput(self):
        result = self.invoke()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires an operator-provided GMS bundle", result.stderr)


if __name__ == "__main__":
    unittest.main()
