#!/usr/bin/env python3
"""Derive GPU0046 from the prepared GPU0045 gfxstream source without editing it."""
from __future__ import annotations

import argparse
import difflib
import hashlib
from pathlib import Path

TARGET = Path("host/gl/glestranslator/gles_v2/gles_v30_imp.cpp")
EXPECTED_PREIMAGE_SHA256 = "c2a6619d203606f0b7467ed36b69b1f1afb247d95009406dd85993b114e9fca4"


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def resolve_target(source: Path) -> Path:
    direct = source / TARGET
    nested = source / "hardware/google/gfxstream" / TARGET
    if direct.is_file():
        return direct
    if nested.is_file():
        return nested
    raise SystemExit(f"cannot find {TARGET} below {source}")


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"{label}: expected one anchor, found {count}")
    return text.replace(old, new, 1)


def derive(preimage: str) -> str:
    postimage = replace_once(
        preimage,
        """static std::vector<GLenum> sGetEmulatedAttachmentList(GLESv2Context* ctx, GLenum target,\n                                                      GLsizei numAttachments, const GLenum* attachments) {\n    std::vector<GLenum> res(numAttachments);\n    memcpy(&res[0], attachments, numAttachments * sizeof(GLenum));\n""",
        """static std::vector<GLenum> sGetEmulatedAttachmentList(GLESv2Context* ctx, GLenum target,\n                                                      GLsizei numAttachments, const GLenum* attachments) {\n    if (numAttachments <= 0) {\n        return {};\n    }\n\n    std::vector<GLenum> res(static_cast<size_t>(numAttachments));\n    memcpy(res.data(), attachments,\n           static_cast<size_t>(numAttachments) * sizeof(GLenum));\n""",
        "shared attachment helper",
    )
    postimage = replace_once(
        postimage,
        """    SET_ERROR_IF(target != GL_FRAMEBUFFER &&\n                 target != GL_READ_FRAMEBUFFER &&\n                 target != GL_DRAW_FRAMEBUFFER, GL_INVALID_ENUM);\n\n    GLint maxColorAttachments;\n""",
        """    SET_ERROR_IF(target != GL_FRAMEBUFFER &&\n                 target != GL_READ_FRAMEBUFFER &&\n                 target != GL_DRAW_FRAMEBUFFER, GL_INVALID_ENUM);\n    SET_ERROR_IF(numAttachments < 0, GL_INVALID_VALUE);\n    if (numAttachments == 0) {\n        return;\n    }\n\n    GLint maxColorAttachments;\n""",
        "glInvalidateFramebuffer count validation",
    )
    postimage = replace_once(
        postimage,
        """    SET_ERROR_IF(target != GL_FRAMEBUFFER &&\n            target != GL_READ_FRAMEBUFFER &&\n            target != GL_DRAW_FRAMEBUFFER, GL_INVALID_ENUM);\n\n    GLint maxColorAttachments;\n""",
        """    SET_ERROR_IF(target != GL_FRAMEBUFFER &&\n            target != GL_READ_FRAMEBUFFER &&\n            target != GL_DRAW_FRAMEBUFFER, GL_INVALID_ENUM);\n    SET_ERROR_IF(numAttachments < 0, GL_INVALID_VALUE);\n    SET_ERROR_IF(width < 0 || height < 0, GL_INVALID_VALUE);\n    if (numAttachments == 0) {\n        return;\n    }\n\n    GLint maxColorAttachments;\n""",
        "glInvalidateSubFramebuffer count/dimension validation",
    )
    if postimage.count("&emulatedAttachments[0]") != 2:
        raise SystemExit("expected both invalidation dispatches to use the empty-vector index")
    return postimage.replace("&emulatedAttachments[0]", "emulatedAttachments.data()")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", "--source-root", dest="source", type=Path, required=True)
    parser.add_argument("--out", "--output-root", dest="out", type=Path, required=True)
    args = parser.parse_args()

    source_target = resolve_target(args.source)
    pre_bytes = source_target.read_bytes()
    if sha256(pre_bytes) != EXPECTED_PREIMAGE_SHA256:
        raise SystemExit(
            f"refusing source preimage {sha256(pre_bytes)}; expected {EXPECTED_PREIMAGE_SHA256}"
        )
    pre_text = pre_bytes.decode()
    post_text = derive(pre_text)
    post_bytes = post_text.encode()
    patch_bytes = "".join(
        difflib.unified_diff(
            pre_text.splitlines(True),
            post_text.splitlines(True),
            fromfile=f"a/{TARGET.as_posix()}",
            tofile=f"b/{TARGET.as_posix()}",
            n=5,
        )
    ).encode()

    overlay = args.out / "source-overlay/hardware/google/gfxstream" / TARGET
    overlay.parent.mkdir(parents=True, exist_ok=True)
    overlay.write_bytes(post_bytes)
    patch_path = args.out / "new0046-empty-invalidation.patch"
    patch_path.parent.mkdir(parents=True, exist_ok=True)
    patch_path.write_bytes(patch_bytes)
    print(f"preimage_sha256={sha256(pre_bytes)}")
    print(f"postimage_sha256={sha256(post_bytes)}")
    print(f"patch_sha256={sha256(patch_bytes)}")
    print(f"native_fbo_branches_preserved={pre_text.count('usesNativeDefaultFramebuffer') == post_text.count('usesNativeDefaultFramebuffer')}")
    print(f"overlay={overlay}")
    print(f"patch={patch_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
