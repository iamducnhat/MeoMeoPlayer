#!/usr/bin/env python3
"""Audit a MeoMeoPlayer checkout before private or public Git staging.

The audit is deliberately conservative about artifacts and deliberately quiet
about secret values.  It reports only relative paths, line numbers, rule IDs,
and short machine-readable metadata; matched tokens, keys, and credentials are
never printed.

This is a staging guardrail, not a license scanner and not a proof that a
third-party asset can be redistributed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Iterator


MAX_TEXT_BYTES = 4 * 1024 * 1024
MAX_BINARY_BYTES = 1024 * 1024

GENERATED_DIRECTORY_NAMES = {
    ".build",
    ".git",
    ".playwright-cli",
    ".runtime-venv",
    ".swiftpm",
    "__pycache__",
    "build",
    "out",
    "output",
    "SwiftProductBuild",
}

GENERATED_PREFIXES = (
    "config-temp/",
    "RuntimeBridge/python/",
    "research/mumu-inspection/apk/",
    "research/mumu-inspection/runtime-libraries/",
)

GENERATED_EXACT_PATHS = {
    "Sources/OrbitApp/Resources/MeoMeoHome.apk",
    "Sources/OrbitApp/Resources/MeoMeoRoot.apk",
}

GENERATED_FILE_SUFFIXES = (".log", "-build-receipt.json", "-source-freeze.json")

RESEARCH_COPY_SUFFIXES = {".pdf", ".png", ".txt"}

ALLOWED_BINARY_PREFIXES = (
    "Sources/OrbitApp/Resources/Phosphor/",
    "GuestTools/MeoMeoHome/res/drawable-nodpi/",
)

ALLOWED_BINARY_SUFFIXES = {".jpeg", ".jpg", ".pdf", ".png", ".webp"}

# Exact user-supplied asset reviewed in Documentation/OpenSource.md. Keep this
# narrow so an unrelated image/archive cannot inherit the staging exception.
REVIEWED_BINARY_ASSETS = {
    "GuestOS/device/meomeo/meomeo_arm64/overlay/frameworks/base/core/res/res/drawable-nodpi/meomeo_default_wallpaper.jpg":
        "1d5afe1c57a9ccb75c59d6fa7dc5727c2cc8f0733a72735ffac9ea5d6518dad1",
}

FORBIDDEN_SUFFIXES = {
    ".aab",
    ".apk",
    ".dmg",
    ".dylib",
    ".img",
    ".ipa",
    ".jks",
    ".keystore",
    ".o",
    ".p12",
    ".qcow",
    ".qcow2",
    ".so",
}

FORBIDDEN_NAMES = {
    "authorized_keys",
    "id_dsa",
    "id_ecdsa",
    "id_ed25519",
    "id_rsa",
    "known_hosts",
}

SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    (
        "private-key-header",
        re.compile(r"-----BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY-----"),
    ),
    (
        "github-token",
        re.compile(r"\b(?:ghp|gho|ghs|ghr|github_pat)_[A-Za-z0-9_\-]{20,}\b"),
    ),
    ("aws-access-key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("google-api-key", re.compile(r"\bAIza[0-9A-Za-z_\-]{35}\b")),
    (
        "slack-token",
        re.compile(r"\bxox[baprs]-[A-Za-z0-9\-]{20,}\b"),
    ),
    (
        "azure-sas-signature",
        re.compile(r"(?:^|[?&])sig=[A-Za-z0-9%+/=]{20,}"),
    ),
    (
        "bearer-token",
        re.compile(r"\bBearer\s+[A-Za-z0-9._~+/=-]{24,}\b"),
    ),
)

PATH_LEAK_PATTERNS: tuple[str, re.Pattern[str]] = (
    (
        "absolute-user-or-host-path",
        re.compile(r"(?<![A-Za-z0-9])/(?:Users|home|srv|mnt)/[^\s\"'`]+"),
    ),
    (
        "windows-user-path",
        re.compile(r"\b[A-Za-z]:\\Users\\[^\s\"'`]+"),
    ),
)

ASSIGNMENT_PATTERN = re.compile(
    r"\b((?:[A-Za-z_][A-Za-z0-9_]*_)?(?:password|passwd|secret|token|api[_-]?key)[A-Za-z0-9_]*)\b"
    r"\s*[:=]\s*(['\"])([^'\"]+)\2",
    re.IGNORECASE,
)

PLACEHOLDER_WORDS = {
    "dummy",
    "example",
    "fixture",
    "placeholder",
    "sample",
    "stale",
    "test",
    "token",
    "value",
}

PUBLIC_EXPORT_PRIVATE_PREFIXES = (
    "Documentation/PrivateRecovery/",
    "research/mumu-inspection/",
    "research/papers/",
    "QA/",
    "qa/",
)
PUBLIC_EXPORT_PRIVATE_EXACT_PATHS = {
    "Documentation/WorkQueue.md",
}
DATED_QA_NAME = re.compile(
    r"(?:qa(?=[-_.]|$)|(?:^|[-_])(?:receipt|source-freeze)(?:[-_.]|$))",
    re.IGNORECASE,
)
DATE_TOKEN = re.compile(r"(?:19|20)\d{6}")


def relative_path(path: Path, root: Path) -> str:
    return path.relative_to(root).as_posix()


def is_generated(relative: str, path: Path) -> tuple[bool, str | None]:
    parts = Path(relative).parts
    if any(part in GENERATED_DIRECTORY_NAMES for part in parts):
        return True, "generated-directory"
    for prefix in GENERATED_PREFIXES:
        if relative == prefix.rstrip("/") or relative.startswith(prefix):
            return True, "external-or-generated-payload"
    if relative in GENERATED_EXACT_PATHS:
        return True, "external-or-generated-payload"
    if any(relative.endswith(suffix) for suffix in GENERATED_FILE_SUFFIXES):
        return True, "local-build-metadata"
    if relative.startswith("research/mumu-inspection/") and path.suffix.lower() != ".py":
        return True, "third-party-inspection-data"
    if relative.startswith("research/papers/") and path.suffix.lower() in RESEARCH_COPY_SUFFIXES:
        return True, "copied-research-material"
    if relative in {
        ".lock",
        "config.log",
        "manifest.pif",
        "workspace-state.json",
    }:
        return True, "local-build-metadata"
    return False, None


def iter_files(root: Path) -> Iterator[tuple[Path, str]]:
    """Yield files that could accidentally be staged, excluding known local trees."""

    for current, directory_names, file_names in os.walk(root):
        current_path = Path(current)
        kept_directories: list[str] = []
        for directory_name in directory_names:
            child = current_path / directory_name
            rel = relative_path(child, root)
            generated, _ = is_generated(rel + "/", child)
            if generated:
                continue
            kept_directories.append(directory_name)
        directory_names[:] = kept_directories

        for file_name in file_names:
            path = current_path / file_name
            if path.name == ".DS_Store":
                continue
            if path.is_symlink() or not path.is_file():
                continue
            rel = relative_path(path, root)
            generated, reason = is_generated(rel, path)
            if generated:
                # Excluded paths are useful to report as a count, but are not
                # scanned because they are intentionally outside the source
                # candidate set.
                continue
            yield path, rel


def tracked_paths(root: Path) -> list[str]:
    """Return repository-relative paths from the Git index, without reading history."""

    result = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return sorted(os.fsdecode(item) for item in result.stdout.split(b"\0") if item)


def public_export_exclusion(relative: str) -> str | None:
    if relative in PUBLIC_EXPORT_PRIVATE_EXACT_PATHS:
        return "private-backlog"
    if any(relative == prefix.rstrip("/") or relative.startswith(prefix) for prefix in PUBLIC_EXPORT_PRIVATE_PREFIXES):
        return "private-or-third-party-research-data"
    parts = Path(relative).parts
    if parts and parts[0] == "Documentation":
        name = Path(relative).name
        if DATED_QA_NAME.search(name) and DATE_TOKEN.search(name):
            return "dated-operational-evidence"
    generated, reason = is_generated(relative, Path(relative))
    if generated:
        return reason or "generated-or-local-data"
    return None


def contains_binary(data: bytes) -> bool:
    return b"\x00" in data[:MAX_BINARY_BYTES]


def allowed_binary_asset(path: Path, relative: str) -> bool:
    expected_hash = REVIEWED_BINARY_ASSETS.get(relative)
    if expected_hash is not None:
        return hashlib.sha256(path.read_bytes()).hexdigest() == expected_hash
    return relative.startswith(ALLOWED_BINARY_PREFIXES) and path.suffix.lower() in ALLOWED_BINARY_SUFFIXES


def likely_placeholder(key: str, value: str) -> bool:
    lowered_key = key.lower()
    lowered_value = value.lower()
    if any(word in lowered_value for word in PLACEHOLDER_WORDS):
        return True
    # Keep a short development password visible for human review. Short
    # values are still credentials when they are used as passwords, even
    # though they are unlikely to be production secrets.
    if "password" in lowered_key or "passwd" in lowered_key:
        return False
    # Uppercase token constants are often protocol fixtures, but a nontrivial
    # value must still be reviewed instead of being silently ignored.
    return len(value) < 16


def scan_text(path: Path, relative: str, text: str) -> tuple[list[dict[str, object]], list[dict[str, object]], list[dict[str, object]]]:
    secrets: list[dict[str, object]] = []
    path_leaks: list[dict[str, object]] = []
    review_assignments: list[dict[str, object]] = []
    for line_number, line in enumerate(text.splitlines(), start=1):
        for rule, pattern in SECRET_PATTERNS:
            if pattern.search(line):
                secrets.append({"path": relative, "line": line_number, "rule": rule})
        for rule, pattern in PATH_LEAK_PATTERNS:
            if pattern.search(line):
                path_leaks.append({"path": relative, "line": line_number, "rule": rule})
        assignment = ASSIGNMENT_PATTERN.search(line)
        if assignment:
            key, value = assignment.group(1), assignment.group(3)
            if not likely_placeholder(key, value):
                review_assignments.append(
                    {
                        "path": relative,
                        "line": line_number,
                        "rule": "credential-like-assignment-review",
                    }
                )
    return secrets, path_leaks, review_assignments


def classify_file(path: Path, relative: str) -> dict[str, object] | None:
    suffix = path.suffix.lower()
    try:
        size = path.stat().st_size
    except OSError:
        return {"path": relative, "rule": "stat-failed", "severity": "error"}

    if path.name in FORBIDDEN_NAMES:
        return {"path": relative, "rule": "private-credential-file", "size": size}
    if suffix in FORBIDDEN_SUFFIXES:
        return {"path": relative, "rule": "generated-or-external-binary", "size": size}
    if size > MAX_TEXT_BYTES:
        return {"path": relative, "rule": "oversized-source-candidate", "size": size}
    return None


def scan(root: Path, *, tracked_only: bool = False) -> dict[str, object]:
    scanned = 0
    blocked: list[dict[str, object]] = []
    secrets: list[dict[str, object]] = []
    path_leaks: list[dict[str, object]] = []
    review_assignments: list[dict[str, object]] = []
    excluded_tracked: list[dict[str, str]] = []
    missing_tracked: list[dict[str, str]] = []
    symlink_tracked: list[dict[str, str]] = []
    license_hints = {"spdx_header_files": 0, "license_files": []}
    excluded = {
        "generated_or_external_trees": [
            ".build/",
            ".git/",
            ".playwright-cli/",
            ".runtime-venv/",
            ".swiftpm/",
            "RuntimeBridge/python/",
            "Sources/OrbitApp/Resources/MeoMeoHome.apk",
            "Sources/OrbitApp/Resources/MeoMeoRoot.apk",
            "SwiftProductBuild/",
            "build/",
            "config-temp/",
            "out/",
            "output/",
            "research/mumu-inspection/apk/",
            "research/mumu-inspection/runtime-libraries/",
            "research/papers/*.{pdf,png,txt}",
            "**/*.log",
            "**/*-build-receipt.json",
            "**/*-source-freeze.json",
        ]
    }

    if tracked_only:
        candidates: list[tuple[Path, str]] = []
        for relative in tracked_paths(root):
            path = root / relative
            exclusion_reason = public_export_exclusion(relative)
            if exclusion_reason:
                excluded_tracked.append({"path": relative, "reason": exclusion_reason})
                continue
            if path.is_symlink():
                symlink_tracked.append({"path": relative, "reason": "tracked-symlink-not-followed"})
                continue
            if not path.is_file():
                missing_tracked.append({"path": relative, "reason": "tracked-file-missing-from-working-tree"})
                continue
            candidates.append((path, relative))
    else:
        candidates = list(iter_files(root))

    for path, relative in candidates:
        scanned += 1
        if path.name.lower().startswith("license") or path.name.lower().startswith("notice"):
            license_hints["license_files"].append(relative)
        try:
            raw = path.read_bytes()
        except OSError:
            blocked.append({"path": relative, "rule": "read-failed"})
            continue
        classification = classify_file(path, relative)
        if classification:
            blocked.append(classification)
            if path.suffix.lower() in FORBIDDEN_SUFFIXES or path.name in FORBIDDEN_NAMES:
                continue
        if contains_binary(raw) and not allowed_binary_asset(path, relative):
            if len(raw) <= MAX_TEXT_BYTES:
                blocked.append({"path": relative, "rule": "binary-source-candidate", "size": len(raw)})
            continue
        if allowed_binary_asset(path, relative):
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            blocked.append({"path": relative, "rule": "non-utf8-source-candidate", "size": len(raw)})
            continue
        if re.search(r"SPDX-License-Identifier", text[:2000]):
            license_hints["spdx_header_files"] += 1
        found_secrets, found_paths, found_assignments = scan_text(path, relative, text)
        secrets.extend(found_secrets)
        path_leaks.extend(found_paths)
        review_assignments.extend(found_assignments)

    # Keep the JSON deterministic and avoid repeated reports when a pattern is
    # present more than once on a single line.
    for collection in (blocked, secrets, path_leaks, review_assignments):
        collection.sort(key=lambda item: (str(item.get("path")), int(item.get("line", 0)), str(item.get("rule"))))
    license_hints["license_files"] = sorted(set(license_hints["license_files"]))
    security_status = "pass" if not blocked and not secrets else "fail"
    report: dict[str, object] = {
        "schema": "meomeoplayer.public-repo-audit.v1",
        "root": str(root),
        "scope": "tracked-working-tree-paths" if tracked_only else "working-tree-source-candidates",
        "scanned_files": scanned,
        "excluded": excluded,
        "blocked_artifacts": blocked,
        "high_confidence_secret_matches": secrets,
        "absolute_path_warnings": path_leaks,
        "credential_assignment_reviews": review_assignments,
        "license_hints": license_hints,
        "security_status": security_status,
        "status": "review_required" if tracked_only else security_status,
    }
    if tracked_only:
        for collection in (excluded_tracked, missing_tracked, symlink_tracked):
            collection.sort(key=lambda item: (item["path"], item["reason"]))
        report.update({
            "public_release_ready": False,
            "public_release_ready_reason": "This audit does not determine license coverage, ownership, upstream notice completeness, binary rights, or history cleanliness.",
            "excluded_tracked_paths": excluded_tracked,
            "missing_tracked_paths": missing_tracked,
            "tracked_symlinks_not_scanned": symlink_tracked,
        })
    return report


def print_summary(report: dict[str, object]) -> None:
    print(f"status: {report['status']}")
    print(f"scanned files: {report['scanned_files']}")
    if report["scope"] == "tracked-working-tree-paths":
        print("public release ready: no; human and rights review is still required")
        print(f"excluded private or generated tracked paths: {len(report['excluded_tracked_paths'])}")
        print(f"tracked symlinks not scanned: {len(report['tracked_symlinks_not_scanned'])}")
        print(f"tracked files missing from working tree: {len(report['missing_tracked_paths'])}")
    for key, label in (
        ("blocked_artifacts", "blocked artifacts"),
        ("high_confidence_secret_matches", "high-confidence secret matches"),
        ("absolute_path_warnings", "absolute-path warnings"),
        ("credential_assignment_reviews", "credential-like assignments for review"),
    ):
        print(f"{label}: {len(report[key])}")
    blocked = report["blocked_artifacts"]
    secrets = report["high_confidence_secret_matches"]
    if blocked or secrets:
        print("findings:")
        for finding in [*blocked, *secrets]:
            location = f"{finding['path']}:{finding.get('line', 0)}"
            print(f"  {location} [{finding['rule']}]")
    print("matched values are intentionally omitted")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.cwd(), help="repository root (default: current directory)")
    parser.add_argument("--json", action="store_true", dest="as_json", help="emit the full machine-readable report")
    parser.add_argument("--tracked-only", action="store_true", help="scan current working-tree contents at paths returned by git ls-files -z; exclude private operational paths and always require human review")
    parser.add_argument("--strict", action="store_true", help="return non-zero for blocked artifacts or high-confidence secrets")
    args = parser.parse_args(argv)
    root = args.root.resolve()
    if not root.is_dir():
        parser.error(f"repository root is not a directory: {root}")
    try:
        report = scan(root, tracked_only=args.tracked_only)
    except subprocess.CalledProcessError as error:
        parser.error(f"could not enumerate tracked paths: {error.stderr.decode(errors='replace').strip()}")
    if args.as_json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_summary(report)
    return 1 if args.strict and report["security_status"] != "pass" else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
