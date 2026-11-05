#!/usr/bin/env python3
"""Check literal host icon names against the packaged Phosphor catalog.

This bounded source check catches misspellings that otherwise assert only when
a particular SwiftUI view is first rendered. Dynamic expressions, asset bytes,
accessibility and appearance still require their existing runtime checks.
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path


LITERAL_REFERENCE = re.compile(
    r'\bMeoIcon\s*\(\s*"([^"\\\n]+)"|\b(?:icon|systemImage):\s*"([^"\\\n]+)"'
)


def catalog_names(text: str) -> set[str]:
    assets = re.search(r'knownAssets: Set<String> = \[(.*?)\n    \]', text, re.S)
    aliases = re.search(r'legacy: \[String: String\] = \[(.*?)\n    \]', text, re.S)
    if assets is None or aliases is None:
        raise ValueError("Could not read the explicit MeoIcon catalog and aliases")
    return set(re.findall(r'"([^"\n]+)"', assets.group(1))) | set(
        re.findall(r'"([^"\n]+)"\s*:', aliases.group(1))
    )


def unknown_references(text: str, names: set[str]) -> list[tuple[int, str]]:
    findings = []
    for match in LITERAL_REFERENCE.finditer(text):
        name = match.group(1) or match.group(2)
        if name not in names and name.replace(".", "-") not in names:
            findings.append((text.count("\n", 0, match.start()) + 1, name))
    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    args = parser.parse_args()
    root = args.root.resolve()
    host = root / "Sources/OrbitApp"
    names = catalog_names((host / "Design/MeoIcon.swift").read_text())
    findings = []
    for path in sorted(host.rglob("*.swift")):
        for line, name in unknown_references(path.read_text(), names):
            findings.append(f"{path.relative_to(root)}:{line}: unregistered icon {name!r}")
    if findings:
        print("Host icon references: FAIL")
        print("\n".join(findings))
        return 1
    print("Host icon references: PASS (literal names only; dynamic values and visual quality are not checked)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
