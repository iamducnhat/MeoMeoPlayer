#!/usr/bin/env python3
"""Static and extracted-source regression checks for the prepared GPU0046 patch."""
from __future__ import annotations

import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

EXPECTED_PREIMAGE_SHA256 = "c2a6619d203606f0b7467ed36b69b1f1afb247d95009406dd85993b114e9fca4"
EXPECTED_POSTIMAGE_SHA256 = "8eb64f72fa36f3ee03593b8d2b22fb7020f5d05136cd92fc84c5fb5b7537614c"
EXPECTED_PATCH_SHA256 = "b21b6ea1e6e975844f3d455f46ceceb52484d69b2b802ee2d368b5b595fefb76"
TARGET = Path("host/gl/glestranslator/gles_v2/gles_v30_imp.cpp")
SOURCE_ROOT = Path(
    os.environ.get(
        "MEOMEO_GFXSTREAM_SOURCE",
        "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/source/hardware/google/gfxstream",
    )
)
CANDIDATE_ROOT = Path(
    os.environ.get(
        "MEOMEO_GPU0046_CANDIDATE",
        "/Users/nguyenducnhat/Library/Developer/MeoMeoPlayer/AndroidEngine/candidates/new0046-empty-invalidation-20261029",
    )
)
PATCH_DIR = Path(__file__).resolve().parent.parent
PATCH_PATH = PATCH_DIR / "new0046-empty-invalidation.patch"
OVERLAY_PATH = CANDIDATE_ROOT / "source-overlay/hardware/google/gfxstream" / TARGET
SOURCE_PATH = SOURCE_ROOT / TARGET


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def usable_clang() -> str | None:
    candidates = (
        "/usr/bin/clang++",
        "/Applications/Xcode-beta.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++",
        shutil.which("clang++"),
    )
    for candidate in candidates:
        if candidate and Path(candidate).is_file():
            probe = subprocess.run(
                [candidate, "--version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE
            )
            if probe.returncode == 0:
                return candidate
    return None


def extract_function(text: str, signature: str) -> str:
    start = text.find(signature)
    if start < 0:
        raise AssertionError(f"missing function signature: {signature}")
    brace = text.find("{", start)
    if brace < 0:
        raise AssertionError(f"missing opening brace: {signature}")
    depth = 0
    for index in range(brace, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[start : index + 1]
    raise AssertionError(f"unterminated function: {signature}")


def git_run(args: list[str], cwd: Path) -> None:
    subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


class GPU0046Regression(unittest.TestCase):
    def test_prepared_lineage_and_overlay_inventory(self) -> None:
        preimage = SOURCE_PATH.read_bytes()
        postimage = OVERLAY_PATH.read_bytes()
        self.assertEqual(sha256(preimage), EXPECTED_PREIMAGE_SHA256)
        self.assertEqual(sha256(postimage), EXPECTED_POSTIMAGE_SHA256)
        self.assertEqual(sha256(PATCH_PATH.read_bytes()), EXPECTED_PATCH_SHA256)

        pre_text = preimage.decode()
        post_text = postimage.decode()
        self.assertEqual(
            pre_text.count("usesNativeDefaultFramebuffer"),
            post_text.count("usesNativeDefaultFramebuffer"),
        )
        self.assertEqual(post_text.count("SET_ERROR_IF(numAttachments < 0, GL_INVALID_VALUE);"), 2)
        self.assertEqual(post_text.count("if (numAttachments == 0) {"), 2)
        self.assertEqual(post_text.count("emulatedAttachments.data()"), 2)
        self.assertIn("SET_ERROR_IF(width < 0 || height < 0, GL_INVALID_VALUE);", post_text)
        self.assertNotIn("&emulatedAttachments[0]", post_text)
        self.assertNotIn("memcpy(&res[0]", post_text)

    def test_patch_forward_and_reverse_in_prepared_fixture(self) -> None:
        preimage = SOURCE_PATH.read_bytes()
        with tempfile.TemporaryDirectory(prefix="gpu0046-patch-") as td:
            fixture = Path(td)
            target = fixture / TARGET
            target.parent.mkdir(parents=True)
            target.write_bytes(preimage)
            git_run(["init", "-q"], fixture)
            git_run(["config", "user.email", "gpu0046-test@example.invalid"], fixture)
            git_run(["config", "user.name", "GPU0046 test"], fixture)
            git_run(["add", TARGET.as_posix()], fixture)
            git_run(["commit", "-qm", "prepared GPU0045 fixture"], fixture)
            subprocess.run(
                ["git", "apply", "--check", "--whitespace=error", str(PATCH_PATH)],
                cwd=fixture,
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            git_run(["apply", "--whitespace=error", str(PATCH_PATH)], fixture)
            self.assertEqual(target.read_bytes(), OVERLAY_PATH.read_bytes())
            subprocess.run(
                ["git", "apply", "--check", "--whitespace=error", "-R", str(PATCH_PATH)],
                cwd=fixture,
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )

    def test_actual_patched_functions_with_shims(self) -> None:
        """Compile the exact helper and two public functions extracted from the overlay."""
        clang = usable_clang()
        if clang is None:
            self.skipTest("usable clang++ unavailable; extracted-source test not compiled")
        text = OVERLAY_PATH.read_text()
        helper = extract_function(text, "static std::vector<GLenum> sGetEmulatedAttachmentList")
        framebuffer = extract_function(text, "GL_APICALL void GL_APIENTRY glInvalidateFramebuffer")
        subframebuffer = extract_function(text, "GL_APICALL void GL_APIENTRY glInvalidateSubFramebuffer")

        shim = f"""
#include <cassert>
#include <cstddef>
#include <cstring>
#include <vector>
using GLenum = unsigned int;
using GLsizei = int;
using GLint = int;
#define GL_APICALL
#define GL_APIENTRY
#define GL_FRAMEBUFFER 0x8D40u
#define GL_READ_FRAMEBUFFER 0x8CA8u
#define GL_DRAW_FRAMEBUFFER 0x8CA9u
#define GL_COLOR_ATTACHMENT0 0x8CE0u
#define GL_COLOR_ATTACHMENT15 (GL_COLOR_ATTACHMENT0 + 15u)
#define GL_DEPTH_ATTACHMENT 0x8D00u
#define GL_STENCIL_ATTACHMENT 0x8D20u
#define GL_MAX_COLOR_ATTACHMENTS 0x8CDFu
#define GL_COLOR 0x1800u
#define GL_DEPTH 0x1801u
#define GL_STENCIL 0x1802u
#define GL_INVALID_ENUM 0x0500u
#define GL_INVALID_VALUE 0x0501u
#define GL_INVALID_OPERATION 0x0502u
#define GL_NO_ERROR 0u

struct CapturedDispatch {{
    int framebufferCalls = 0;
    int subframebufferCalls = 0;
    GLsizei count = -1;
    std::vector<GLenum> attachments;
}};
static CapturedDispatch gCaptured;
static void captureFramebuffer(GLenum, GLsizei count, const GLenum* attachments) {{
    ++gCaptured.framebufferCalls;
    gCaptured.count = count;
    gCaptured.attachments.assign(attachments, attachments + count);
}}
static void captureSubFramebuffer(GLenum, GLsizei count, const GLenum* attachments,
                                  GLint, GLint, GLsizei, GLsizei) {{
    ++gCaptured.subframebufferCalls;
    gCaptured.count = count;
    gCaptured.attachments.assign(attachments, attachments + count);
}}
struct Dispatcher {{
    void (*glInvalidateFramebuffer)(GLenum, GLsizei, const GLenum*) = nullptr;
    void (*glInvalidateSubFramebuffer)(GLenum, GLsizei, const GLenum*, GLint, GLint, GLsizei, GLsizei) = nullptr;
}};
struct GLESv2Context {{
    GLenum error = GL_NO_ERROR;
    Dispatcher dispatch;
    bool emulatedDefaultFBO = true;
    bool defaultFBOBound = true;
    bool hasEmulatedDefaultFBO() const {{ return emulatedDefaultFBO; }}
    bool isDefaultFBOBound(GLenum) const {{ return defaultFBOBound; }}
    Dispatcher& dispatcher() {{ return dispatch; }}
    void setGLerror(GLenum value) {{ error = value; }}
}};
static GLESv2Context gContext;
#define GET_CTX_V2() GLESv2Context* ctx = &gContext
#define SET_ERROR_IF(condition, errorValue) do {{ if (condition) {{ ctx->setGLerror(errorValue); return; }} }} while (false)
static void glGetIntegerv(GLenum, GLint* value) {{ *value = 8; }}

{helper}

{framebuffer}

{subframebuffer}

static void reset() {{
    gContext.error = GL_NO_ERROR;
    gCaptured = CapturedDispatch{{}};
}}

int main() {{
    gContext.dispatch.glInvalidateFramebuffer = captureFramebuffer;
    gContext.dispatch.glInvalidateSubFramebuffer = captureSubFramebuffer;

    reset();
    glInvalidateFramebuffer(GL_FRAMEBUFFER, 0, nullptr);
    assert(gContext.error == GL_NO_ERROR && gCaptured.framebufferCalls == 0);

    reset();
    glInvalidateFramebuffer(GL_FRAMEBUFFER, -1, nullptr);
    assert(gContext.error == GL_INVALID_VALUE && gCaptured.framebufferCalls == 0);

    reset();
    glInvalidateFramebuffer(0u, 0, nullptr);
    assert(gContext.error == GL_INVALID_ENUM && gCaptured.framebufferCalls == 0);

    reset();
    const GLenum input[] = {{GL_COLOR, GL_DEPTH}};
    glInvalidateFramebuffer(GL_FRAMEBUFFER, 2, input);
    assert(gContext.error == GL_NO_ERROR && gCaptured.framebufferCalls == 1);
    assert((gCaptured.attachments == std::vector<GLenum>{{GL_COLOR_ATTACHMENT0, GL_DEPTH_ATTACHMENT}}));

    reset();
    glInvalidateSubFramebuffer(GL_FRAMEBUFFER, 0, nullptr, 0, 0, 20, 20);
    assert(gContext.error == GL_NO_ERROR && gCaptured.subframebufferCalls == 0);

    reset();
    glInvalidateSubFramebuffer(GL_FRAMEBUFFER, 0, nullptr, 0, 0, -1, 20);
    assert(gContext.error == GL_INVALID_VALUE && gCaptured.subframebufferCalls == 0);

    reset();
    glInvalidateSubFramebuffer(GL_FRAMEBUFFER, -1, nullptr, 0, 0, 20, 20);
    assert(gContext.error == GL_INVALID_VALUE && gCaptured.subframebufferCalls == 0);

    reset();
    glInvalidateSubFramebuffer(GL_FRAMEBUFFER, 1, input, 0, 0, 20, 20);
    assert(gContext.error == GL_NO_ERROR && gCaptured.subframebufferCalls == 1);
}}
"""
        with tempfile.TemporaryDirectory(prefix="gpu0046-extracted-") as td:
            root = Path(td)
            source = root / "extracted.cpp"
            executable = root / "extracted"
            source.write_text(shim)
            compile_result = subprocess.run(
                [clang, "-std=c++17", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(executable)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stderr)
            subprocess.run([str(executable)], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


if __name__ == "__main__":
    unittest.main(verbosity=2)
