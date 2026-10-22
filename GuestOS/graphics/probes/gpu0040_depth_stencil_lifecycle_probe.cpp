// GPU0040 source probe: direct clear/blit after a legal texture base-level change.
//
// This is intentionally an API-level GLES probe. It does not construct ANGLE Metal classes or
// duplicate the RenderTargetMtl implementation. The same binary can be run against the old
// GPU0039 and candidate GPU0040 libEGL/libGLESv2 packages by changing the library search path.
//
// The probe uses glFinish and glReadPixels only as bounded diagnostic assertions. This is not
// production rendering code. In particular, depth/stencil correctness is checked by rendering
// into an RGBA8 attachment; GLES3 depth/stencil readback formats are not used as a pass path.

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>

#include <cstdio>
#include <cstring>

#ifndef EGL_OPENGL_ES3_BIT
#    define EGL_OPENGL_ES3_BIT 0x0040
#endif

namespace
{
constexpr GLsizei kTextureWidth   = 32;
constexpr GLsizei kTextureHeight  = 32;
constexpr GLint kAttachedLevel    = 1;
constexpr GLsizei kAttachedWidth  = kTextureWidth >> 1;
constexpr GLsizei kAttachedHeight = kTextureHeight >> 1;

struct CaseResult
{
    bool pass         = false;
    bool inconclusive = false;
};

struct FboBundle
{
    GLuint fbo   = 0;
    GLuint color = 0;
    GLuint depth = 0;
};

struct FullscreenProgram
{
    GLuint program = 0;
    GLint clipZ    = -1;
    GLint color    = -1;
};

GLenum ConsumeFirstError()
{
    GLenum first = GL_NO_ERROR;
    for (;;)
    {
        const GLenum error = glGetError();
        if (error == GL_NO_ERROR)
        {
            return first;
        }
        if (first == GL_NO_ERROR)
        {
            first = error;
        }
    }
}

const char *HexError(GLenum error)
{
    static char buffer[16];
    if (error == GL_NO_ERROR)
    {
        return "0x0000";
    }
    std::snprintf(buffer, sizeof(buffer), "0x%04x", error);
    return buffer;
}

void DestroyFbo(FboBundle *bundle)
{
    if (bundle->fbo != 0)
    {
        glDeleteFramebuffers(1, &bundle->fbo);
    }
    if (bundle->color != 0)
    {
        glDeleteTextures(1, &bundle->color);
    }
    if (bundle->depth != 0)
    {
        glDeleteTextures(1, &bundle->depth);
    }
    *bundle = {};
}

void DestroyProgram(FullscreenProgram *program)
{
    if (program->program != 0)
    {
        glDeleteProgram(program->program);
    }
    *program = {};
}

bool CheckComplete(const FboBundle &bundle, const char *caseName, const char *stage)
{
    glBindFramebuffer(GL_FRAMEBUFFER, bundle.fbo);
    const GLenum bindError = ConsumeFirstError();
    if (bindError != GL_NO_ERROR)
    {
        std::printf("case=%s result=inconclusive_fbo_error stage=%s error=%s\n", caseName, stage,
                    HexError(bindError));
        return false;
    }

    const GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    const GLenum statusError = ConsumeFirstError();
    if (statusError != GL_NO_ERROR)
    {
        std::printf("case=%s result=inconclusive_fbo_error stage=%s error=%s\n", caseName, stage,
                    HexError(statusError));
        return false;
    }
    if (status == GL_FRAMEBUFFER_COMPLETE)
    {
        return true;
    }

    // An incomplete FBO is setup/environment evidence. It is not a GPU0040 regression result.
    std::printf("case=%s result=inconclusive_incomplete_fbo stage=%s status=0x%04x\n", caseName,
                stage, status);
    return false;
}

bool MakeFbo(FboBundle *bundle, const char *caseName)
{
    *bundle = {};
    glGenTextures(1, &bundle->color);
    glBindTexture(GL_TEXTURE_2D, bundle->color);
    glTexStorage2D(GL_TEXTURE_2D, 2, GL_RGBA8, kTextureWidth, kTextureHeight);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, 0);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 1);

    glGenTextures(1, &bundle->depth);
    glBindTexture(GL_TEXTURE_2D, bundle->depth);
    glTexStorage2D(GL_TEXTURE_2D, 2, GL_DEPTH24_STENCIL8, kTextureWidth, kTextureHeight);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, 0);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 1);

    glGenFramebuffers(1, &bundle->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, bundle->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, bundle->color,
                           kAttachedLevel);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_DEPTH_STENCIL_ATTACHMENT, GL_TEXTURE_2D,
                           bundle->depth, kAttachedLevel);
    const GLenum drawBuffers[] = {GL_COLOR_ATTACHMENT0};
    glDrawBuffers(1, drawBuffers);

    const GLenum error = ConsumeFirstError();
    if (error != GL_NO_ERROR || bundle->fbo == 0 || bundle->color == 0 || bundle->depth == 0)
    {
        std::printf("case=%s result=inconclusive_setup_error error=%s\n", caseName,
                    HexError(error));
        DestroyFbo(bundle);
        return false;
    }
    return true;
}

bool SetBaseLevel(GLuint texture, GLint level, const char *caseName, const char *attachment)
{
    // The texture is already attached at level 1. This changes only its selected base level and
    // therefore exercises attachment/render-target lifecycle without inserting a draw call.
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, level);
    GLint observedLevel = -1;
    glGetTexParameteriv(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, &observedLevel);
    const GLenum error = ConsumeFirstError();
    if (error == GL_NO_ERROR && observedLevel == level)
    {
        return true;
    }
    std::printf(
        "case=%s result=inconclusive_base_level_error attachment=%s error=%s requested=%d "
        "observed=%d\n",
        caseName, attachment, HexError(error), level, observedLevel);
    return false;
}

bool CompileShader(GLenum type, const char *source, const char *caseName, const char *stage,
                   GLuint *shader)
{
    *shader = glCreateShader(type);
    if (*shader == 0)
    {
        const GLenum error = ConsumeFirstError();
        std::printf("case=%s stage=%s result=inconclusive_shader_create_error error=%s\n",
                    caseName, stage, HexError(error));
        return false;
    }
    glShaderSource(*shader, 1, &source, nullptr);
    glCompileShader(*shader);
    GLint compiled = GL_FALSE;
    glGetShaderiv(*shader, GL_COMPILE_STATUS, &compiled);
    const GLenum statusError = ConsumeFirstError();

    GLint infoLogLength = 0;
    glGetShaderiv(*shader, GL_INFO_LOG_LENGTH, &infoLogLength);
    const GLenum lengthError = ConsumeFirstError();
    char infoLog[4096] = {};
    GLsizei infoLogWritten = 0;
    GLenum infoLogError = GL_NO_ERROR;
    if (lengthError == GL_NO_ERROR && infoLogLength > 0)
    {
        constexpr GLsizei kInfoLogCapacity = static_cast<GLsizei>(sizeof(infoLog) - 1);
        glGetShaderInfoLog(*shader, kInfoLogCapacity, &infoLogWritten, infoLog);
        infoLogError = ConsumeFirstError();
        if (infoLogWritten < 0 || infoLogWritten > kInfoLogCapacity)
        {
            infoLogWritten = 0;
            infoLog[0] = '\0';
        }
        else
        {
            infoLog[infoLogWritten] = '\0';
        }
    }

    const bool compileSucceeded = statusError == GL_NO_ERROR && lengthError == GL_NO_ERROR &&
                                  infoLogError == GL_NO_ERROR && compiled == GL_TRUE;
    std::printf(
        "case=%s stage=%s shader=%u compile_status=%d status_error=%s info_log_length=%d "
        "length_error=%s info_log_error=%s info_log=<%s>\n",
        caseName, stage, *shader, compiled, HexError(statusError), infoLogLength,
        HexError(lengthError), HexError(infoLogError), infoLog[0] == '\0' ? "empty" : infoLog);
    if (!compileSucceeded)
    {
        std::printf("case=%s stage=%s shader_source_begin\n%s\nshader_source_end\n", caseName,
                    stage, source);
        glDeleteShader(*shader);
        *shader = 0;
        return false;
    }
    return true;
}

bool MakeFullscreenProgram(FullscreenProgram *program, const char *caseName)
{
    // gl_VertexID avoids a VBO/VAO path that could add an unrelated resource lifecycle variable.
    static constexpr const char *vertexSource = R"GLES(
#version 300 es
precision highp float;
uniform float uClipZ;
const vec2 kPositions[3] = vec2[3](
    vec2(-1.0, -1.0),
    vec2( 3.0, -1.0),
    vec2(-1.0,  3.0)
);
void main() {
    gl_Position = vec4(kPositions[gl_VertexID], uClipZ, 1.0);
}
)GLES";
    static constexpr const char *fragmentSource = R"GLES(
#version 300 es
precision mediump float;
uniform vec4 uColor;
out vec4 fragColor;
void main() {
    fragColor = uColor;
}
)GLES";

    *program = {};
    GLuint vertex = 0;
    GLuint fragment = 0;
    if (!CompileShader(GL_VERTEX_SHADER, vertexSource, caseName, "vertex", &vertex) ||
        !CompileShader(GL_FRAGMENT_SHADER, fragmentSource, caseName, "fragment", &fragment))
    {
        if (vertex != 0)
        {
            glDeleteShader(vertex);
        }
        if (fragment != 0)
        {
            glDeleteShader(fragment);
        }
        ConsumeFirstError();
        std::printf("case=%s result=inconclusive_shader_setup_error\n", caseName);
        return false;
    }

    program->program = glCreateProgram();
    if (program->program == 0)
    {
        glDeleteShader(vertex);
        glDeleteShader(fragment);
        ConsumeFirstError();
        std::printf("case=%s result=inconclusive_program_setup_error\n", caseName);
        return false;
    }
    glAttachShader(program->program, vertex);
    glAttachShader(program->program, fragment);
    glLinkProgram(program->program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program->program, GL_LINK_STATUS, &linked);
    const GLenum statusError = ConsumeFirstError();

    GLint infoLogLength = 0;
    glGetProgramiv(program->program, GL_INFO_LOG_LENGTH, &infoLogLength);
    const GLenum lengthError = ConsumeFirstError();
    char infoLog[4096] = {};
    GLsizei infoLogWritten = 0;
    GLenum infoLogError = GL_NO_ERROR;
    if (lengthError == GL_NO_ERROR && infoLogLength > 0)
    {
        constexpr GLsizei kInfoLogCapacity = static_cast<GLsizei>(sizeof(infoLog) - 1);
        glGetProgramInfoLog(program->program, kInfoLogCapacity, &infoLogWritten, infoLog);
        infoLogError = ConsumeFirstError();
        if (infoLogWritten < 0 || infoLogWritten > kInfoLogCapacity)
        {
            infoLogWritten = 0;
            infoLog[0] = '\0';
        }
        else
        {
            infoLog[infoLogWritten] = '\0';
        }
    }

    const bool linkSucceeded = statusError == GL_NO_ERROR && lengthError == GL_NO_ERROR &&
                               infoLogError == GL_NO_ERROR && linked == GL_TRUE;
    std::printf(
        "case=%s stage=program_link program=%u link_status=%d status_error=%s "
        "info_log_length=%d length_error=%s info_log_error=%s info_log=<%s>\n",
        caseName, program->program, linked, HexError(statusError), infoLogLength,
        HexError(lengthError), HexError(infoLogError), infoLog[0] == '\0' ? "empty" : infoLog);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    if (!linkSucceeded)
    {
        std::printf("case=%s result=inconclusive_program_link_error status_error=%s\n", caseName,
                    HexError(statusError));
        DestroyProgram(program);
        return false;
    }

    program->clipZ = glGetUniformLocation(program->program, "uClipZ");
    program->color = glGetUniformLocation(program->program, "uColor");
    const GLenum locationError = ConsumeFirstError();
    if (locationError != GL_NO_ERROR || program->clipZ < 0 || program->color < 0)
    {
        std::printf("case=%s result=inconclusive_program_interface_error error=%s clip_z=%d color=%d\n",
                    caseName, HexError(locationError), program->clipZ, program->color);
        DestroyProgram(program);
        return false;
    }
    return true;
}

bool DrawFullscreen(FullscreenProgram &program, GLfloat clipZ, GLfloat red, GLfloat green,
                    GLfloat blue, const char *caseName, const char *stage)
{
    glUseProgram(program.program);
    glUniform1f(program.clipZ, clipZ);
    glUniform4f(program.color, red, green, blue, 1.0f);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    const GLenum error = ConsumeFirstError();
    if (error == GL_NO_ERROR)
    {
        return true;
    }
    std::printf("case=%s result=fail stage=%s draw_error=%s\n", caseName, stage,
                HexError(error));
    return false;
}

CaseResult RunClearCase(bool transition)
{
    const char *caseName = transition ? "clear_after_base_level_transition" : "clear_baseline";
    FboBundle bundle;
    if (!MakeFbo(&bundle, caseName))
    {
        return {false, true};
    }
    if (!CheckComplete(bundle, caseName, "initial"))
    {
        DestroyFbo(&bundle);
        return {false, true};
    }

    glBindFramebuffer(GL_FRAMEBUFFER, bundle.fbo);
    glViewport(0, 0, kAttachedWidth, kAttachedHeight);
    glClearColor(0.08f, 0.16f, 0.24f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    GLenum error = ConsumeFirstError();
    if (error != GL_NO_ERROR)
    {
        std::printf("case=%s result=fail stage=prime_clear error=%s\n", caseName,
                    HexError(error));
        DestroyFbo(&bundle);
        return {false, false};
    }

    if (transition &&
        (!SetBaseLevel(bundle.color, kAttachedLevel, caseName, "color") ||
         !SetBaseLevel(bundle.depth, kAttachedLevel, caseName, "depth_stencil")))
    {
        DestroyFbo(&bundle);
        return {false, true};
    }
    if (!CheckComplete(bundle, caseName, "after_base_level"))
    {
        DestroyFbo(&bundle);
        return {false, true};
    }

    // This is the operation under test: no draw call or setupDraw path is inserted between the
    // storage-generation change and the direct clear entrypoint.
    constexpr GLubyte expectedRed = 186;
    constexpr GLubyte expectedGreen = 28;
    constexpr GLubyte expectedBlue = 125;
    glBindFramebuffer(GL_FRAMEBUFFER, bundle.fbo);
    glClearColor(static_cast<GLfloat>(expectedRed) / 255.0f,
                 static_cast<GLfloat>(expectedGreen) / 255.0f,
                 static_cast<GLfloat>(expectedBlue) / 255.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    glFinish();
    error = ConsumeFirstError();

    GLubyte pixel[4] = {};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    const GLenum readError = ConsumeFirstError();
    const bool sampleMatches = pixel[0] == expectedRed && pixel[1] == expectedGreen &&
                               pixel[2] == expectedBlue && pixel[3] == 255;
    // RGBA8 readback is part of this color correctness contract. A readback error cannot be
    // converted into a pass or an "unavailable" result here.
    const bool pass = error == GL_NO_ERROR && readError == GL_NO_ERROR && sampleMatches;
    std::printf(
        "case=%s result=%s gl_error=%s read_error=%s pixel=%u,%u,%u,%u readback=%s\n", caseName,
        pass ? "pass" : "fail", HexError(error), HexError(readError), pixel[0], pixel[1],
        pixel[2], pixel[3], readError == GL_NO_ERROR ? (sampleMatches ? "match" : "mismatch")
                                                       : "error");

    DestroyFbo(&bundle);
    return {pass, false};
}

CaseResult RunDepthStencilBlitCase(bool transition)
{
    const char *caseName = transition ? "blit_depth_stencil_after_base_level_transition"
                                      : "blit_depth_stencil_baseline";
    FboBundle source;
    FboBundle destination;
    if (!MakeFbo(&source, caseName) || !MakeFbo(&destination, caseName))
    {
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, true};
    }
    if (!CheckComplete(source, caseName, "source_initial") ||
        !CheckComplete(destination, caseName, "destination_initial"))
    {
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, true};
    }

    FullscreenProgram program;
    if (!MakeFullscreenProgram(&program, caseName))
    {
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, true};
    }

    glBindFramebuffer(GL_FRAMEBUFFER, source.fbo);
    glClearBufferfi(GL_DEPTH_STENCIL, 0, 0.25f, 7);
    GLenum error = ConsumeFirstError();
    glBindFramebuffer(GL_FRAMEBUFFER, destination.fbo);
    glClearBufferfi(GL_DEPTH_STENCIL, 0, 1.0f, 0);
    error = error == GL_NO_ERROR ? ConsumeFirstError() : error;
    if (error != GL_NO_ERROR)
    {
        std::printf("case=%s result=fail stage=prime_depth_stencil error=%s\n", caseName,
                    HexError(error));
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }

    if (transition && !SetBaseLevel(source.depth, kAttachedLevel, caseName, "source_depth_stencil"))
    {
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, true};
    }
    if (!CheckComplete(source, caseName, "source_after_base_level") ||
        !CheckComplete(destination, caseName, "destination_after_base_level"))
    {
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, true};
    }

    // The operation under test is a depth/stencil-only blit immediately after the attachment
    // lifecycle change. No draw or setupDraw call is inserted on this path.
    glBindFramebuffer(GL_READ_FRAMEBUFFER, source.fbo);
    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, destination.fbo);
    glBlitFramebuffer(0, 0, kAttachedWidth, kAttachedHeight, 0, 0, kAttachedWidth,
                      kAttachedHeight, GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT, GL_NEAREST);
    glFinish();
    error = ConsumeFirstError();
    if (error != GL_NO_ERROR)
    {
        std::printf("case=%s result=fail stage=depth_stencil_blit error=%s\n", caseName,
                    HexError(error));
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }

    // Verify the copied depth and stencil by their observable effect on an RGBA8 color target.
    // Direct GL_DEPTH_COMPONENT/GL_STENCIL_INDEX readback is deliberately not used: it is not a
    // portable GLES3 correctness contract for this diagnostic.
    glBindFramebuffer(GL_FRAMEBUFFER, destination.fbo);
    glViewport(0, 0, kAttachedWidth, kAttachedHeight);
    glDisable(GL_SCISSOR_TEST);
    glDisable(GL_BLEND);
    glDisable(GL_CULL_FACE);
    glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
    glClearColor(1.0f, 0.0f, 0.0f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    error = ConsumeFirstError();
    if (error != GL_NO_ERROR)
    {
        std::printf("case=%s result=fail stage=color_prime_clear error=%s\n", caseName,
                    HexError(error));
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }

    glEnable(GL_STENCIL_TEST);
    glStencilFunc(GL_EQUAL, 7, 0xff);
    glStencilOp(GL_KEEP, GL_KEEP, GL_KEEP);
    glEnable(GL_DEPTH_TEST);
    glDepthFunc(GL_LESS);
    glDepthMask(GL_FALSE);
    glUseProgram(program.program);
    error = ConsumeFirstError();
    if (error != GL_NO_ERROR)
    {
        std::printf("case=%s result=fail stage=depth_stencil_state error=%s\n", caseName,
                    HexError(error));
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }

    // Source depth=.25 and stencil=7: clipZ=-.75 maps to depth=.125 and must render green.
    if (!DrawFullscreen(program, -0.75f, 0.0f, 1.0f, 0.0f, caseName, "depth_stencil_green"))
    {
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }
    // With depth writes disabled, the copied .25 remains in place. clipZ=0 maps to .5 and must
    // fail GL_LESS, leaving the first green result visible.
    if (!DrawFullscreen(program, 0.0f, 0.0f, 0.0f, 1.0f, caseName, "depth_stencil_blue"))
    {
        DestroyProgram(&program);
        DestroyFbo(&source);
        DestroyFbo(&destination);
        return {false, false};
    }

    glFinish();
    error = ConsumeFirstError();
    GLubyte pixel[4] = {};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    const GLenum readError = ConsumeFirstError();
    const bool sampleMatches = pixel[0] == 0 && pixel[1] == 255 && pixel[2] == 0 && pixel[3] == 255;
    const bool pass = error == GL_NO_ERROR && readError == GL_NO_ERROR && sampleMatches;
    std::printf(
        "case=%s result=%s blit_error=%s read_error=%s pixel=%u,%u,%u,%u expected=green\n",
        caseName, pass ? "pass" : "fail", HexError(error), HexError(readError), pixel[0],
        pixel[1], pixel[2], pixel[3]);

    glDepthMask(GL_TRUE);
    glDisable(GL_DEPTH_TEST);
    glDisable(GL_STENCIL_TEST);
    DestroyProgram(&program);
    DestroyFbo(&source);
    DestroyFbo(&destination);
    return {pass, false};
}

class EglSession
{
  public:
    bool initialize()
    {
        mDisplay = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (mDisplay == EGL_NO_DISPLAY || !eglInitialize(mDisplay, nullptr, nullptr))
        {
            return false;
        }
        if (!eglBindAPI(EGL_OPENGL_ES_API))
        {
            return false;
        }

        const EGLint configAttributes[] = {
            EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
            EGL_RED_SIZE, 8,
            EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8,
            EGL_ALPHA_SIZE, 8,
            EGL_DEPTH_SIZE, 24,
            EGL_STENCIL_SIZE, 8,
            EGL_NONE,
        };
        EGLint configCount = 0;
        if (!eglChooseConfig(mDisplay, configAttributes, &mConfig, 1, &configCount) ||
            configCount != 1)
        {
            return false;
        }

        const EGLint surfaceAttributes[] = {EGL_WIDTH, kTextureWidth, EGL_HEIGHT, kTextureHeight,
                                            EGL_NONE};
        mSurface = eglCreatePbufferSurface(mDisplay, mConfig, surfaceAttributes);
        const EGLint contextAttributes[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
        mContext = eglCreateContext(mDisplay, mConfig, EGL_NO_CONTEXT, contextAttributes);
        if (mSurface == EGL_NO_SURFACE || mContext == EGL_NO_CONTEXT ||
            !eglMakeCurrent(mDisplay, mSurface, mSurface, mContext))
        {
            return false;
        }
        return true;
    }

    ~EglSession()
    {
        if (mDisplay != EGL_NO_DISPLAY)
        {
            eglMakeCurrent(mDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
            if (mContext != EGL_NO_CONTEXT)
            {
                eglDestroyContext(mDisplay, mContext);
            }
            if (mSurface != EGL_NO_SURFACE)
            {
                eglDestroySurface(mDisplay, mSurface);
            }
            eglTerminate(mDisplay);
        }
    }

  private:
    EGLDisplay mDisplay = EGL_NO_DISPLAY;
    EGLConfig mConfig   = nullptr;
    EGLSurface mSurface = EGL_NO_SURFACE;
    EGLContext mContext = EGL_NO_CONTEXT;
};
}  // namespace

int main(int argc, char **argv)
{
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    bool runClear = true;
    bool runBlit  = true;
    if (argc > 1 && std::strcmp(argv[1], "--clear") == 0)
    {
        runBlit = false;
    }
    else if (argc > 1 && std::strcmp(argv[1], "--blit") == 0)
    {
        runClear = false;
    }

    EglSession session;
    if (!session.initialize())
    {
        std::printf("result=inconclusive reason=egl_initialization_failed\n");
        return 77;
    }
    const GLubyte *renderer = glGetString(GL_RENDERER);
    const GLubyte *vendor = glGetString(GL_VENDOR);
    const GLubyte *version = glGetString(GL_VERSION);
    std::printf("renderer=%s\nvendor=%s\nversion=%s\n",
                renderer ? reinterpret_cast<const char *>(renderer) : "unavailable",
                vendor ? reinterpret_cast<const char *>(vendor) : "unavailable",
                version ? reinterpret_cast<const char *>(version) : "unavailable");
    std::fflush(stdout);

    int failures = 0;
    int inconclusive = 0;
    if (runClear)
    {
        const CaseResult baseline = RunClearCase(false);
        const CaseResult transition = RunClearCase(true);
        failures += (!baseline.pass && !baseline.inconclusive) ? 1 : 0;
        failures += (!transition.pass && !transition.inconclusive) ? 1 : 0;
        inconclusive += baseline.inconclusive ? 1 : 0;
        inconclusive += transition.inconclusive ? 1 : 0;
    }
    if (runBlit)
    {
        const CaseResult baseline = RunDepthStencilBlitCase(false);
        const CaseResult transition = RunDepthStencilBlitCase(true);
        failures += (!baseline.pass && !baseline.inconclusive) ? 1 : 0;
        failures += (!transition.pass && !transition.inconclusive) ? 1 : 0;
        inconclusive += baseline.inconclusive ? 1 : 0;
        inconclusive += transition.inconclusive ? 1 : 0;
    }

    const char *summary = failures != 0 ? "fail" : (inconclusive != 0 ? "inconclusive" : "pass");
    std::printf("summary=result_%s failures=%d inconclusive=%d\n", summary, failures, inconclusive);
    if (failures != 0)
    {
        return 1;
    }
    return inconclusive != 0 ? 77 : 0;
}
