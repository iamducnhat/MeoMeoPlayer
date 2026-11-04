#!/usr/bin/env python3
"""Apply and attest the RenderEngine context-priority cache patch.

The leaf EGL priority query remains on the RenderEngine thread.  The threaded
wrapper records that one value before publishing initialization, so a
SurfaceFlinger query cannot queue behind a long primeCache operation.  This
helper only accepts the pinned frameworks/native checkout and exact source
bytes; it never changes Java startup ordering, disables shader work, or
loosens a timeout.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile


SCHEMA = "meomeoplayer.renderengine-context-priority-cache-patch.v1"
SOURCE_PROJECT = "frameworks/native"
SOURCE_REVISION = "fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103"
PATCH_SHA256 = "a4838ea0deae0dc4ec2a6292aa8c6e45491d35b32606edf811447038f0bca333"
SOURCE_FILES = {
    "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h": {
        "before_sha256": "b4c335b8f17092a4f0b0265908bb9fe5677556b7853e062e5ff912b867c63d65",
        "after_sha256": "4ffe7593bbd411ebaaad5583fdab85a519c94e5f3e72f93ad7b59a713a4673e2",
    },
    "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.cpp": {
        "before_sha256": "f606f08d3236284161e9985a19e7b2dbc3f7b0b01e2ea48beb9658dad90666c3",
        "after_sha256": "bb43c08e415662cfbef899c5f0e71fbf4826dca021527d604b91b8e9296e2f56",
    },
    "frameworks/native/libs/renderengine/tests/RenderEngineThreadedTest.cpp": {
        "before_sha256": "ee158e40ba813e7564b1182bcac7efed5675424f2f135ff265f5fbadf2ec9302",
        "after_sha256": "7ce28d720e5dd165db01eca082dd6fef738469143dc53fe33300442b4bb027ae",
    },
}


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def fail(message: str) -> None:
    raise SystemExit(f"renderengine-context-priority-cache: {message}")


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
    project = root / SOURCE_PROJECT
    try:
        return subprocess.check_output(
            ["git", "-C", str(project), "rev-parse", "HEAD"],
            text=True,
            stderr=subprocess.STDOUT,
        ).strip()
    except (OSError, subprocess.CalledProcessError) as error:
        fail(f"could not read the frameworks/native source revision: {error}")


def validate_result(paths: dict[str, Path]) -> None:
    header = paths["frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.h"].read_text(
        encoding="utf-8"
    )
    implementation = paths[
        "frameworks/native/libs/renderengine/threaded/RenderEngineThreaded.cpp"
    ].read_text(encoding="utf-8")
    tests = paths["frameworks/native/libs/renderengine/tests/RenderEngineThreadedTest.cpp"].read_text(
        encoding="utf-8"
    )
    required_header = (
        "#include <atomic>",
        "std::atomic<int> mContextPriority = 0;",
        "RenderEngine lifetime so callers never enqueue behind primeCache.",
    )
    missing = [fragment for fragment in required_header if fragment not in header]
    if missing:
        fail("post-application header checks failed: " + ", ".join(missing))
    required_implementation = (
        "mRenderEngine = factory();",
        "mContextPriority.store(mRenderEngine->getContextPriority()",
        "mIsInitialized.store(true, std::memory_order_release)",
        "return mContextPriority.load(std::memory_order_acquire);",
    )
    missing = [fragment for fragment in required_implementation if fragment not in implementation]
    if missing:
        fail("post-application implementation checks failed: " + ", ".join(missing))
    query_at = implementation.index("mContextPriority.store(mRenderEngine->getContextPriority()")
    published_at = implementation.index("mIsInitialized.store(true, std::memory_order_release)")
    if query_at >= published_at:
        fail("context priority is not queried before initialization is published")
    getter_start = implementation.index("int RenderEngineThreaded::getContextPriority()")
    getter_end = implementation.index("bool RenderEngineThreaded::supportsBackgroundBlur()", getter_start)
    getter = implementation[getter_start:getter_end]
    if "mFunctionCalls.push" in getter or "std::promise<int>" in getter:
        fail("getContextPriority still queues a blocking work item")
    required_tests = (
        "getContextPriority_usesInitializationCacheDuringBlockedPrimeCache",
        "releasePrimeFuture.wait();",
        "EXPECT_NE(queryThread, std::this_thread::get_id());",
        "dump is an existing synchronous queue barrier.",
    )
    missing = [fragment for fragment in required_tests if fragment not in tests]
    if missing:
        fail("post-application test checks failed: " + ", ".join(missing))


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
    revision = read_revision(root)
    if revision != SOURCE_REVISION:
        fail(
            f"frameworks/native source revision drifted: observed {revision}, "
            f"expected pinned revision {SOURCE_REVISION}"
        )

    paths: dict[str, Path] = {}
    for relative in SOURCE_FILES:
        path = root / relative
        regular_file(path, relative)
        paths[relative] = path
    current = {relative: sha256(path) for relative, path in paths.items()}
    before = {relative: data["before_sha256"] for relative, data in SOURCE_FILES.items()}
    after = {relative: data["after_sha256"] for relative, data in SOURCE_FILES.items()}
    if current == before:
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
            fail("patch dry-run failed:\n" + dry_run.stdout.decode("utf-8", "replace")[-4000:])
        applied = subprocess.run(
            command,
            input=patch_path.read_bytes(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=False,
        )
        if applied.returncode != 0:
            fail("patch application failed:\n" + applied.stdout.decode("utf-8", "replace")[-4000:])
        status = "applied"
    elif current == after:
        status = "already_applied"
    else:
        details = {
            relative: {
                "observed": current[relative],
                "expected_before": before[relative],
                "expected_after": after[relative],
            }
            for relative in SOURCE_FILES
        }
        fail("source files do not match the reviewed before/after hashes: " + json.dumps(details, sort_keys=True))

    observed_after = {relative: sha256(path) for relative, path in paths.items()}
    if observed_after != after:
        fail("post-application source hashes do not match the reviewed candidate")
    validate_result(paths)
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
                "path": relative,
                "before_sha256": before[relative],
                "after_sha256": after[relative],
            }
            for relative in SOURCE_FILES
        ],
        "design": {
            "leaf_query": "RenderEngineThreaded::threadMain queries the leaf EGL priority once after factory creation",
            "publication": "mContextPriority is stored before mIsInitialized is released",
            "getter": "getContextPriority waits for initialization then reads the immutable cache without queueing",
            "queue_fence": "RenderEngineThreadedTest uses the existing synchronous dump() queue barrier after primeCache and cleanup",
            "java_async": False,
            "shader_disable": False,
            "timeout_change": False,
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
    print(f"changed_file_count={len(SOURCE_FILES)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
