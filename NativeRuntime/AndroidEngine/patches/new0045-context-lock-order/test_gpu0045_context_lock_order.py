#!/usr/bin/env python3
"""Static, source-only checks for the GPU0045 lock-order candidate.

The test intentionally does not build, install, or launch an emulator.  It checks
that a derivation from a supplied gfxstream checkout is deterministic, that the
canonical preimages are unchanged, and that the generated source keeps the
context lock ahead of FrameBuffer state locks while closing the teardown pointer
window.
"""
from __future__ import annotations

import argparse
import difflib
import hashlib
import importlib.util
import json
import sys
from pathlib import Path


FILES = (
    "host/frame_buffer.cpp",
    "host/gl/emulation_gl.cpp",
    "host/gl/emulation_gl.h",
)
EXPECTED_BEFORE = {
    "host/frame_buffer.cpp": "7336a51159be3cd52e24f34448734773163517018620c735322410237cc8d119",
    "host/gl/emulation_gl.cpp": "5000607f991d37c591931dee317169e4fd92385ff973d8872eca3dd74eeda240",
    "host/gl/emulation_gl.h": "050eb680d9e9bfbc0ddf41f98dba06c8e55ceee544cc8a848cd6fa64f06a9443",
}
EXPECTED_AFTER = {
    "host/frame_buffer.cpp": "b51779fb6db6a7766cb962401eb4588d0de614e8150f46b5beb9d8588f184ed3",
    "host/gl/emulation_gl.cpp": "91cc09e66bc026bd08c9343247d898e1e16f83f3c730bd1f64a4dd0c0bdbf9c5",
    "host/gl/emulation_gl.h": "5547641674a7406c8b147461c2a8bbbe0f29f10d84fa72011e2a2b75762552d4",
}
EXPECTED_SOURCE_COMMIT = "04d0287b04f72d908c621a919fa2ea5c563b1a66"


def load_deriver(path: Path):
    spec = importlib.util.spec_from_file_location("gpu0045_deriver", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot import derivation script: {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(condition: bool, message: str, failures: list[str]) -> None:
    if condition:
        print(f"PASS {message}")
    else:
        print(f"FAIL {message}")
        failures.append(message)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path, required=True,
                        help="gfxstream source root containing host/frame_buffer.cpp")
    parser.add_argument("--candidate", type=Path, required=True,
                        help="directory produced by derive-gpu0045-context-lock-order.py")
    args = parser.parse_args()

    root = Path(__file__).resolve().parent
    deriver_path = root / "derive-gpu0045-context-lock-order.py"
    failures: list[str] = []

    check(args.source.is_dir(), "source directory exists", failures)
    check(args.candidate.is_dir(), "candidate directory exists", failures)
    if failures:
        return 1

    deriver = load_deriver(deriver_path)
    manifest: dict[str, dict[str, str]] = {}
    patch_lines: list[str] = []
    for rel in FILES:
        source_file = args.source / rel
        overlay_file = args.candidate / "source-overlay" / "hardware/google/gfxstream" / rel
        check(source_file.is_file(), f"canonical source exists {rel}", failures)
        check(overlay_file.is_file(), f"overlay exists {rel}", failures)
        if not source_file.is_file() or not overlay_file.is_file():
            continue
        before = source_file.read_text()
        after = overlay_file.read_text()
        manifest[rel] = {
            "before_sha256": sha256(source_file),
            "after_sha256": sha256(overlay_file),
        }
        check(manifest[rel]["before_sha256"] == EXPECTED_BEFORE[rel],
              f"canonical preimage hash {rel}", failures)
        check(manifest[rel]["after_sha256"] == EXPECTED_AFTER[rel],
              f"candidate overlay hash {rel}", failures)
        expected = deriver.derive_file(rel, before)
        check(after == expected, f"overlay derives deterministically {rel}", failures)
        patch_lines.extend(difflib.unified_diff(
            before.splitlines(True), after.splitlines(True),
            fromfile="a/hardware/google/gfxstream/" + rel,
            tofile="b/hardware/google/gfxstream/" + rel,
            n=3,
        ))

    patch_path = args.candidate / "gpu0045-context-lock-order.patch"
    check(patch_path.is_file(), "candidate patch exists", failures)
    if patch_path.is_file():
        expected_patch = "".join(patch_lines)
        check(patch_path.read_text() == expected_patch, "patch is reproducible", failures)
        patch_text = patch_path.read_text().lower()
        for forbidden in ("swiftshader", "software rendering", "software-rendering"):
            check(forbidden not in patch_text, f"patch does not add {forbidden}", failures)
        check(not patch_text.rstrip("\n").endswith(" "), "patch has no trailing-space sentinel", failures)

    frame = (args.candidate / "source-overlay/hardware/google/gfxstream/host/frame_buffer.cpp").read_text()
    header = (args.candidate / "source-overlay/hardware/google/gfxstream/host/gl/emulation_gl.h").read_text()
    check("gfxstream::base::Lock m_emulationGlOperationLock;" in frame,
          "teardown operation gate is declared", failures)
    check("m_emulationGlOperationLock.lock();" in frame and
          "m_shuttingDown.store(true, std::memory_order_release);" in frame,
          "shutdown closes the operation gate", failures)
    check("ContextStructureWriteScope contextStructureWrite(" in frame and
          "m_emulationGlOperationLock, m_shuttingDown" in frame,
          "lifecycle methods use the gated context scope", failures)
    check("explicit FrameBufferCallbackLease(FrameBuffer* expected)" in frame,
          "context lifecycle lease rejects finalization races", failures)
    lifecycle_signatures = (
        "FrameBuffer::Impl::createTrivialContext(",
        "FrameBuffer::Impl::createEmulatedEglContext(",
        "FrameBuffer::Impl::destroyEmulatedEglContext(",
        "FrameBuffer::Impl::drainGlRenderThreadContexts(",
    )
    for signature in lifecycle_signatures:
        start = frame.find(signature)
        check(start >= 0, f"lifecycle implementation exists {signature}", failures)
        if start < 0:
            continue
        body = frame[start:]
        end = body.find("\n}\n", body.find("{") + 1)
        body = body if end < 0 else body[:end]
        lease_at = body.find("FrameBufferCallbackLease callbackLease(m_framebuffer);")
        scope_at = body.find("ContextStructureWriteScope contextStructureWrite(")
        check(lease_at >= 0 and scope_at > lease_at,
              f"lease precedes context scope {signature}", failures)
    check("EmulationGl* emulationGl = m_emulationGl.get();" in frame and
          "emulationGl->lockContextStructureWrite();" in frame and
          "emulationGl->unlockContextStructureWrite();" in frame and
          "m_emulationGl.reset();" in frame,
          "teardown drains context readers before reset", failures)
    check("createTrivialContextLocked" in header and
          "createEmulatedEglContextLocked" in header and
          "destroyEmulatedEglContextLocked" in header and
          "drainRenderThreadContextsLocked" in header,
          "locked helper declarations are present", failures)

    provenance_path = args.candidate / "gpu0045-context-lock-order.provenance.json"
    check(provenance_path.is_file(), "provenance exists", failures)
    if provenance_path.is_file():
        provenance = json.loads(provenance_path.read_text())
        check(provenance.get("schema") ==
              "meomeoplayer.android-engine.gpu0045-context-lock-order-provenance.v1",
              "provenance schema", failures)
        check(provenance.get("source_commit") == EXPECTED_SOURCE_COMMIT,
              "provenance source revision", failures)
        check(provenance.get("baseline", {}).get("gpu0043_candidate") is None and
              provenance.get("baseline", {}).get("support_archive") is None,
              "default provenance has no machine-specific baseline paths", failures)
        check("writer_after" in provenance.get("lock_graph", {}) and
              "teardown_gate" in provenance.get("lock_graph", {}),
              "provenance records repaired lock order and teardown gate", failures)

    binary_suffixes = {".a", ".dylib", ".o", ".so", ".dylib"}
    repo_files = [p for p in root.rglob("*") if p.is_file()]
    check(not any(p.suffix in binary_suffixes for p in repo_files),
          "repository candidate directory contains no binary artifacts", failures)

    if failures:
        print(f"{len(failures)} static check(s) failed", file=sys.stderr)
        return 1
    print("ALL GPU0045 static checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
