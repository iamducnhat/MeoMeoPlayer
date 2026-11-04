#!/usr/bin/env python3
"""Bounded static checks for the macOS 27 host UI contract.

The checker intentionally scans only the explicit host files. Android guest
Java/XML and the Metal display canvas are separate product surfaces and are not
subject to SwiftUI host rules. This is a guardrail for obvious policy drift,
not a Swift compiler, visual review, accessibility audit, or runtime test.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable, Sequence


MINIMUM_MACOS = (27, 0)
PACKAGE_RELATIVE = Path("Package.swift")
INFO_RELATIVE = Path("Packaging/Info.plist")
HOST_SOURCE_ROOT = Path("Sources/OrbitApp")
ANDROID_DISPLAY_RELATIVE = Path("Sources/OrbitApp/Views/AndroidDisplayView.swift")
MOUSE_CAPTURE_RELATIVE = Path("Sources/OrbitApp/MouseCaptureCoordinator.swift")


@dataclass(frozen=True)
class Finding:
    path: Path
    line: int
    message: str
    rule: str

    def format(self, root: Path) -> str:
        try:
            shown = self.path.resolve().relative_to(root.resolve())
        except ValueError:
            shown = self.path
        return f"{shown}:{self.line}: {self.rule}: {self.message}"


def line_number(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def find_matches(path: Path, text: str, pattern: str, flags: int = 0) -> Iterable[tuple[int, str]]:
    for match in re.finditer(pattern, text, flags):
        yield line_number(text, match.start()), match.group(0)


def host_swift_files(root: Path) -> list[Path]:
    source_root = root / HOST_SOURCE_ROOT
    if not source_root.is_dir():
        return []
    return sorted(path for path in source_root.rglob("*.swift") if path.is_file())


def check_minimum_platform(root: Path) -> list[Finding]:
    findings: list[Finding] = []
    package_path = root / PACKAGE_RELATIVE
    package_text = package_path.read_text(encoding="utf-8") if package_path.is_file() else ""
    package_pattern = r"\.macOS\(\s*[\"']([^\"']+)[\"']\s*\)"
    package_matches = list(re.finditer(package_pattern, package_text))
    if not package_matches:
        findings.append(
            Finding(
                package_path,
                1,
                'Package.swift must declare platforms: [.macOS("27.0")].',
                "MIN-OS",
            )
        )
    else:
        values = [match.group(1) for match in package_matches]
        if values != ["27.0"]:
            match = package_matches[0]
            findings.append(
                Finding(
                    package_path,
                    line_number(package_text, match.start()),
                    f"Package.swift declares macOS {values!r}; the host contract requires exactly 27.0.",
                    "MIN-OS",
                )
            )

    info_path = root / INFO_RELATIVE
    if not info_path.is_file():
        findings.append(Finding(info_path, 1, "Packaging/Info.plist is required and must set LSMinimumSystemVersion to 27.0.", "MIN-OS"))
    else:
        try:
            with info_path.open("rb") as handle:
                info = plistlib.load(handle)
        except (OSError, plistlib.InvalidFileException) as error:
            findings.append(Finding(info_path, 1, f"could not parse Info.plist: {error}", "MIN-OS"))
        else:
            if str(info.get("LSMinimumSystemVersion", "")) != "27.0":
                findings.append(
                    Finding(
                        info_path,
                        1,
                        f"LSMinimumSystemVersion is {info.get('LSMinimumSystemVersion')!r}; it must be 27.0.",
                        "MIN-OS",
                    )
                )
    return findings


def check_host_file(path: Path, root: Path) -> list[Finding]:
    text = path.read_text(encoding="utf-8")
    relative = path.resolve().relative_to(root.resolve())
    findings: list[Finding] = []

    # These patterns are narrow enough to avoid treating guest drawing code,
    # ordinary cards, or built-in SwiftUI button styles as policy violations.
    rules: Sequence[tuple[str, str, str]] = (
        (
            "NAV-OLD",
            r"\bNavigationView\b",
            "use NavigationSplitView for host sidebar/detail navigation; NavigationView is not part of the macOS 27 contract",
        ),
        (
            "TOOLBAR-BG",
            r"\.toolbarBackground\s*\(|\btoolbarBackground\s*\(",
            "do not manually paint a toolbar background; let the native macOS toolbar provide its appearance",
        ),
        (
            "TRACKING",
            r"\bNSTrackingArea\b|\b(addTrackingArea|updateTrackingAreas|mouseEntered|mouseExited|mouseMoved)\b",
            "do not use tracking areas to recreate ordinary host control hover/selection behavior; use native SwiftUI controls",
        ),
        (
            "BUTTON-STYLE",
            r"\b(?:struct|class|enum)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*(?:[^\n{]*\b(?:ButtonStyle|PrimitiveButtonStyle)\b)",
            "custom ButtonStyle/PrimitiveButtonStyle is not allowed for ordinary host controls; use a documented native style",
        ),
        (
            "NAV-SHAPE",
            r"\b(?:Navigation|Nav)[A-Za-z0-9_]*(?:Shape|Background)\b|\b(?:struct|class|enum)\s+[A-Za-z_][A-Za-z0-9_]*(?:Navigation|Nav)[A-Za-z0-9_]*\s*:\s*Shape\b",
            "do not draw a custom navigation shape or background; use the native sidebar/navigation APIs",
        ),
    )

    for rule, pattern, message in rules:
        for line, token in find_matches(path, text, pattern):
            # This one display-input helper consumes NSEvent.mouseMoved for
            # explicit relative aiming. It draws no host control or hover UI.
            # Keep every other tracking-area rule active in the same file.
            if rule == "TRACKING" and relative == MOUSE_CAPTURE_RELATIVE and token == "mouseMoved":
                continue
            findings.append(Finding(path, line, message, rule))

    # Availability fallbacks are checked only in host SwiftUI sources. The
    # repository targets 27.0, so any explicit older macOS availability gate
    # is actionable while unrelated Android/guest source remains untouched.
    availability_pattern = r"(?:#available|@available)\(\s*macOS\s+(\d+)(?:\.(\d+))?"
    for match in re.finditer(availability_pattern, text):
        version = (int(match.group(1)), int(match.group(2) or 0))
        if version < MINIMUM_MACOS:
            findings.append(
                Finding(
                    path,
                    line_number(text, match.start()),
                    f"older macOS availability gate {version[0]}.{version[1]} conflicts with the macOS 27-only target; remove the fallback",
                    "AVAILABILITY",
                )
            )

    # mouseDown is allowed only in the explicit Android display/input bridge.
    # Other host files should use SwiftUI controls, commands, or gestures.
    if relative != ANDROID_DISPLAY_RELATIVE:
        for line, _ in find_matches(path, text, r"\boverride\s+func\s+mouseDown\s*\("):
            findings.append(
                Finding(
                    path,
                    line,
                    "mouseDown override is limited to Android display/input; use native host controls or gesture APIs",
                    "INPUT-BRIDGE",
                )
            )

    return findings


def check_repository(root: Path) -> list[Finding]:
    findings = check_minimum_platform(root)
    for path in host_swift_files(root):
        findings.extend(check_host_file(path, root))
    return sorted(findings, key=lambda item: (str(item.path), item.line, item.rule))


def self_test() -> int:
    """Exercise the rules without modifying the repository."""
    with tempfile.TemporaryDirectory(prefix="macos-ui-policy-") as temporary:
        root = Path(temporary)
        (root / "Sources/OrbitApp/Views").mkdir(parents=True)
        (root / "Packaging").mkdir()
        (root / "Package.swift").write_text('let p = Package(platforms: [.macOS("27.0")])\n', encoding="utf-8")
        (root / "Packaging/Info.plist").write_bytes(
            plistlib.dumps({"LSMinimumSystemVersion": "27.0"})
        )
        (root / "Sources/OrbitApp/Views/Good.swift").write_text(
            "import SwiftUI\nstruct Good: View { var body: some View { NavigationSplitView { List {} } detail: { Text(\"OK\").padding().background(Capsule()) }.buttonStyle(.bordered) } }\n",
            encoding="utf-8",
        )
        if check_repository(root):
            print("self-test failed: valid fixture produced findings", file=sys.stderr)
            return 1
        capture = root / MOUSE_CAPTURE_RELATIVE
        capture.write_text("let events: NSEvent.EventTypeMask = [.mouseMoved]\n", encoding="utf-8")
        if check_repository(root):
            print("self-test failed: explicit relative-input event was rejected", file=sys.stderr)
            return 1
        capture.write_text("let events: NSEvent.EventTypeMask = [.mouseMoved]\nlet tracking: NSTrackingArea? = nil\n", encoding="utf-8")
        if not any(f.rule == "TRACKING" for f in check_host_file(capture, root)):
            print("self-test failed: relative-input exception hid a tracking area", file=sys.stderr)
            return 1
        capture.unlink()
        (root / "Sources/OrbitApp/Views/Bad.swift").write_text(
            "import SwiftUI\nstruct Bad: View { var body: some View { NavigationView { Text(\"bad\") }.toolbarBackground(.bar) } }\nlet events: NSEvent.EventTypeMask = [.mouseMoved]\n",
            encoding="utf-8",
        )
        findings = check_repository(root)
        rules = {finding.rule for finding in findings}
        if not {"NAV-OLD", "TOOLBAR-BG", "TRACKING"}.issubset(rules):
            print(f"self-test failed: expected NAV-OLD, TOOLBAR-BG and TRACKING, got {sorted(rules)}", file=sys.stderr)
            return 1
    print("macOS 27 UI policy self-test: PASS")
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check the bounded macOS 27 host UI policy.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1], help="repository root (default: this script's repository)")
    parser.add_argument("--self-test", action="store_true", help="run rule tests against temporary fixtures")
    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()

    root = args.root.expanduser().resolve()
    findings = check_repository(root)
    if findings:
        print(f"macOS 27 UI policy: FAIL ({len(findings)} finding(s))", file=sys.stderr)
        for finding in findings:
            print(f"  {finding.format(root)}", file=sys.stderr)
        print("Fix the listed host files or document a narrowly scoped native bridge boundary before merging.", file=sys.stderr)
        return 1

    print(f"macOS 27 UI policy: PASS (minimum OS 27.0; {len(host_swift_files(root))} host Swift files checked)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
