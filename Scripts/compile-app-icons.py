#!/usr/bin/env python3
"""Compile the authored manager and instance icons with the macOS 27 toolchain."""

import argparse
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--resources", type=Path, required=True)
    args = parser.parse_args()
    resources = args.resources.resolve()
    sources = Path(__file__).resolve().parent.parent / "Packaging/Icons"
    sdk = subprocess.check_output(
        ["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-version"], text=True
    ).strip()
    if int(sdk.split(".")[0]) < 27:
        parser.error(f"the app icons require the macOS 27 SDK (selected: {sdk})")
    resources.mkdir(parents=True, exist_ok=True)
    # Keep compiler metadata outside the signed resource tree. Each icon has
    # its own catalog, so the child never inherits the manager's app identity.
    with tempfile.TemporaryDirectory(prefix="meomeo-app-icons-") as temporary:
        for name, destination in (
            ("Player", resources),
            ("Device", resources / "InstanceAppIcon"),
        ):
            source = sources / f"{name}.icon"
            if not (source / "icon.json").is_file():
                parser.error(f"missing Icon Composer source: {source}")
            output = Path(temporary) / name
            output.mkdir()
            info = Path(temporary) / f"{name}-Info.plist"
            command = [
                "/usr/bin/xcrun", "actool", str(source),
                "--compile", str(output), "--platform", "macosx",
                "--target-device", "mac", "--minimum-deployment-target", "27.0",
                "--app-icon", name, "--output-partial-info-plist", str(info),
            ]
            result = subprocess.run(command, capture_output=True, text=True)
            if result.returncode:
                raise SystemExit(result.stdout + result.stderr)
            metadata = plistlib.loads(info.read_bytes())
            if any(metadata.get(key) != name for key in ("CFBundleIconName", "CFBundleIconFile")):
                raise SystemExit(f"unexpected compiled app icon metadata for {name}")
            destination.mkdir(parents=True, exist_ok=True)
            for filename in ("Assets.car", f"{name}.icns"):
                compiled = output / filename
                if not compiled.is_file() or compiled.stat().st_size == 0:
                    raise SystemExit(f"actool did not produce {compiled}")
                target = destination / filename
                if target.exists():
                    raise SystemExit(f"refusing to replace an existing compiled icon: {target}")
                shutil.copy2(compiled, target)
            print(f"[MeoMeoPlayer] compiled {name}.icon for macOS 27")


if __name__ == "__main__":
    main()
