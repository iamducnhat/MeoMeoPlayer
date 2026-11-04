#!/usr/bin/env python3
"""Offline contract tests for the native Root manager build script."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
BUILDER = ROOT / "Scripts" / "build-root-manager.sh"


class RootManagerBuildScriptTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="meomeo-root-build-test-")
        self.root = Path(self.temp.name)
        self.sdk = self.root / "sdk"
        self.build_tools = self.sdk / "build-tools" / "99.0.0"
        self.platforms = self.sdk / "platforms" / "android-36"
        self.build_tools.mkdir(parents=True)
        self.platforms.mkdir(parents=True)
        (self.platforms / "android.jar").write_bytes(b"fake android platform")
        self.fake_bin = self.root / "bin"
        self.fake_bin.mkdir()
        self.capture = self.root / "aapt2-link-version.txt"
        self._write_fake_tools()

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _write_executable(self, path: Path, source: str) -> None:
        path.write_text(source, encoding="utf-8")
        path.chmod(0o700)

    def _write_fake_tools(self) -> None:
        capture = str(self.capture)
        aapt2 = f"""#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == compile ]]; then
    output=""
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == -o ]]; then output="$2"; shift 2; else shift; fi
    done
    : > "$output"
    exit 0
fi
if [[ "$1" == link ]]; then
    output=""
    java_dir=""
    version_code=""
    version_name=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) output="$2"; shift 2 ;;
            --java) java_dir="$2"; shift 2 ;;
            --version-code) version_code="$2"; shift 2 ;;
            --version-name) version_name="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    mkdir -p "$java_dir"
    printf '%s\\n%s\\n' "$version_code" "$version_name" > "{capture}"
    : > "$output"
    exit 0
fi
if [[ "$1" == dump && "$2" == badging ]]; then
    printf "package: name='dev.meomeoplayer.root' versionCode='1' versionName='1.0'\\n"
    exit 0
fi
exit 2
"""
        self._write_executable(self.build_tools / "aapt2", aapt2)
        self._write_executable(
            self.build_tools / "d8",
            """#!/usr/bin/env bash
set -euo pipefail
output=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == --output ]]; then output="$2"; shift 2; else shift; fi
done
mkdir -p "$output"
: > "$output/classes.dex"
""",
        )
        self._write_executable(
            self.build_tools / "zipalign",
            """#!/usr/bin/env bash
set -euo pipefail
cp "${@: -2:1}" "${@: -1}"
""",
        )
        self._write_executable(
            self.build_tools / "apksigner",
            """#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == sign ]]; then
    output=""
    input="${@: -1}"
    while [[ $# -gt 0 ]]; do
        if [[ "$1" == --out ]]; then output="$2"; shift 2; else shift; fi
    done
    cp "$input" "$output"
    exit 0
fi
if [[ "$1" == verify ]]; then
    printf 'Signer #1 certificate SHA-256 digest: %s\\n' "00"
    exit 0
fi
exit 2
""",
        )
        self._write_executable(
            self.fake_bin / "javac",
            """#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 ]]; do
    if [[ "$1" == -d ]]; then mkdir -p "$2"; : > "$2/RootManager.class"; shift 2; else shift; fi
done
""",
        )
        self._write_executable(
            self.fake_bin / "keytool",
            """#!/usr/bin/env bash
set -euo pipefail
while [[ $# -gt 0 ]]; do
    if [[ "$1" == -keystore ]]; then : > "$2"; shift 2; else shift; fi
done
""",
        )
        self._write_executable(self.fake_bin / "zip", "#!/usr/bin/env bash\nexit 0\n")

    def run_builder(
        self,
        output: Path,
        *args: str,
        env_overrides: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["ANDROID_SDK_ROOT"] = str(self.sdk)
        environment["PATH"] = f"{self.fake_bin}:{environment['PATH']}"
        environment["TMPDIR"] = str(self.root / "tmp")
        (self.root / "tmp").mkdir()
        for name in ("MEOMEO_ROOT_VERSION_CODE", "MEOMEOPLAYER_ROOT_VERSION_NAME"):
            environment.pop(name, None)
        if env_overrides:
            environment.update(env_overrides)
        return subprocess.run(
            ["bash", str(BUILDER), "--output", str(output), *args],
            cwd=ROOT,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )

    def test_defaults_follow_current_root_manifest(self) -> None:
        output = self.root / "default.apk"
        result = self.run_builder(output)
        self.assertEqual(result.returncode, 0, result.stdout)
        manifest = ET.parse(
            ROOT
            / "GuestOS/device/meomeo/meomeo_arm64/MeoMeoRoot/RootManager/AndroidManifest.xml"
        ).getroot()
        namespace = "{http://schemas.android.com/apk/res/android}"
        expected = [
            manifest.attrib[f"{namespace}versionCode"],
            manifest.attrib[f"{namespace}versionName"],
        ]
        self.assertEqual(
            self.capture.read_text(encoding="utf-8").splitlines(),
            expected,
        )

    def test_environment_version_overrides_manifest(self) -> None:
        output = self.root / "environment-override.apk"
        result = self.run_builder(
            output,
            env_overrides={
                "MEOMEO_ROOT_VERSION_CODE": "808080",
                "MEOMEOPLAYER_ROOT_VERSION_NAME": "8.0.8",
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(
            self.capture.read_text(encoding="utf-8").splitlines(),
            ["808080", "8.0.8"],
        )

    def test_explicit_cli_version_overrides_manifest_and_environment(self) -> None:
        output = self.root / "override.apk"
        result = self.run_builder(
            output,
            "--version-code",
            "909090",
            "--version-name",
            "9.0.9",
            env_overrides={
                "MEOMEO_ROOT_VERSION_CODE": "808080",
                "MEOMEOPLAYER_ROOT_VERSION_NAME": "8.0.8",
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(
            self.capture.read_text(encoding="utf-8").splitlines(),
            ["909090", "9.0.9"],
        )


if __name__ == "__main__":
    unittest.main()
