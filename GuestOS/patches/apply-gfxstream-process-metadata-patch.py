#!/usr/bin/env python3
"""Apply and attest the guest gfxstream process metadata patch.

The patch is deliberately narrow: it adds the Android process name to the
existing render-control connection after the PUID is sent.  The PUID remains
the lifecycle identity and a missing or malformed process name is omitted.
This helper only accepts the pinned AOSP gfxstream checkout and exact source
bytes, and is safe to rerun on a resumed build.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


SCHEMA = "meomeoplayer.gfxstream-process-metadata-patch.v1"
SOURCE_PROJECT = "hardware/google/gfxstream"
SOURCE_REVISION = "7e9d595b097b23f5fa5c114088245c819e29a9af"
SOURCE_RELATIVE = (
    "hardware/google/gfxstream/guest/OpenglSystemCommon/HostConnection.cpp"
)
PATCH_SHA256 = "6221778acbcc3301e1a0b27e4f51ab7504af2dcb8243d2a6d9ce72674bd2b87d"
BEFORE_SHA256 = "63f95b3cc56085a35dc1736639dc7aacd7dda2c76d29d727e84a90e941eb08b3"
AFTER_SHA256 = "6c849f26d9f20fc1e96af44a0b289a0b6d3450b77012c3d3681685e01acbdb07"
METADATA_KEY = "process_name"
METADATA_MAX_BYTES = 255


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def fail(message: str) -> None:
    raise SystemExit(f"gfxstream-process-metadata: {message}")


def regular_file(path: Path, label: str) -> None:
    if path.is_symlink() or not path.is_file():
        fail(f"{label} is missing, not a regular file, or is a symlink: {path}")


def write_receipt(path: Path, record: dict) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.is_symlink():
        fail(f"refusing a symlink at receipt path: {path}")
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", dir=path.parent, delete=False
    ) as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
        temporary = Path(stream.name)
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


def read_revision(root: Path) -> str:
    try:
        return subprocess.check_output(
            ["git", "-C", str(root / SOURCE_PROJECT), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.STDOUT,
        ).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f"could not read the gfxstream source revision: {error}")


def validate_result(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    required = (
        '#include "aemu/base/Process.h"',
        "static bool isValidProcessMetadataName",
        "value.size() > 255",
        "rcEnc->rcSetPuid(rcEnc, getPuid());",
        'kRcMetadataKeyProcessName[] = "process_name"',
        "rcEnc->rcSetProcessMetadata",
        "gfxstream::guest::getProcessName()",
    )
    missing = [fragment for fragment in required if fragment not in text]
    if missing:
        fail("post-application structural checks failed: " + ", ".join(missing))
    if text.index("rcEnc->rcSetPuid(rcEnc, getPuid());") >= text.index(
        "rcEnc->rcSetProcessMetadata"
    ):
        fail("process metadata is not sent after the PUID packet")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--aosp-root", required=True, type=Path)
    parser.add_argument("--patch", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()

    root_input = args.aosp_root
    patch_input = args.patch
    report_input = args.report
    if root_input.is_symlink() or not root_input.is_dir():
        fail(f"AOSP root is not a directory or is a symlink: {root_input}")
    if patch_input.is_symlink() or not patch_input.is_file():
        fail(f"patch is missing, not a regular file, or is a symlink: {patch_input}")
    if report_input.is_symlink():
        fail(f"refusing a symlink at receipt path: {report_input}")
    root = root_input.resolve()
    patch_path = patch_input.resolve()
    report_path = report_input.resolve()
    if sha256(patch_path) != PATCH_SHA256:
        fail("patch SHA-256 changed after the shell preflight")

    source_path = root / SOURCE_RELATIVE
    regular_file(source_path, "HostConnection source")
    revision = read_revision(root)
    if revision != SOURCE_REVISION:
        fail(
            f"gfxstream source revision drifted: observed {revision}, "
            f"expected Android 16 r4 {SOURCE_REVISION}"
        )

    observed_before = sha256(source_path)
    if observed_before == BEFORE_SHA256:
        command = [
            "patch",
            "--batch",
            "--forward",
            "--fuzz=0",
            "--no-backup-if-mismatch",
            "-p1",
            "-d",
            str(root),
        ]
        dry_run = subprocess.run(
            command + ["--dry-run"],
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
        if dry_run.returncode != 0:
            fail(
                "patch dry-run failed:\n"
                + dry_run.stdout.decode("utf-8", "replace")[-4000:]
            )
        applied = subprocess.run(
            command,
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
        if applied.returncode != 0:
            fail(
                "patch application failed:\n"
                + applied.stdout.decode("utf-8", "replace")[-4000:]
            )
        status = "applied"
    elif observed_before == AFTER_SHA256:
        status = "already_applied"
    else:
        fail(
            "source bytes do not match the reviewed before/after hashes: "
            + json.dumps(
                {
                    "observed": observed_before,
                    "expected_before": BEFORE_SHA256,
                    "expected_after": AFTER_SHA256,
                },
                sort_keys=True,
            )
        )

    observed_after = sha256(source_path)
    if observed_after != AFTER_SHA256:
        fail(
            f"post-application HostConnection SHA-256 is {observed_after}; "
            f"expected {AFTER_SHA256}"
        )
    validate_result(source_path)

    record = {
        "schema": SCHEMA,
        "status": status,
        "patch": {"path": str(patch_path), "sha256": PATCH_SHA256},
        "source_project": SOURCE_PROJECT,
        "source_revision": revision,
        "expected_source_revision": SOURCE_REVISION,
        "source_revision_match": True,
        "changed_files": [
            {
                "path": SOURCE_RELATIVE,
                "before_sha256": BEFORE_SHA256,
                "after_sha256": AFTER_SHA256,
            }
        ],
        "metadata": {
            "key": METADATA_KEY,
            "source": "gfxstream::guest::getProcessName()",
            "max_utf8_bytes": METADATA_MAX_BYTES,
            "rejects": ["empty", "NUL", "invalid UTF-8", "overlong UTF-8", "surrogates"],
            "packet_order": "after_rcSetPuid_before_first_GL_string_query",
            "puid_zero_remains_failure_sentinel": True,
            "vulkan_device_name_override": False,
        },
        "verification": {
            "source_sha256": observed_after,
            "structural_checks": "passed",
            "runtime_verified": False,
        },
    }
    write_receipt(report_path, record)
    print(f"status={status}")
    print(f"source_revision={revision}")
    print(f"source_sha256={observed_after}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
