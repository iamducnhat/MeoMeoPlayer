#!/usr/bin/env python3
"""Derive the GPU0045 context-lock-order patch without touching the source checkout.

The source and output directories are deliberately required arguments.  This keeps
the derivation reproducible on another build host and avoids embedding a developer
machine path in the build recipe.
"""
from __future__ import annotations
import argparse, difflib, hashlib, json, shutil
from pathlib import Path

FILES = ("host/frame_buffer.cpp", "host/gl/emulation_gl.cpp", "host/gl/emulation_gl.h")


def replace_once(text: str, old: str, new: str, label: str) -> str:
    if text.count(old) != 1:
        raise SystemExit(f"{label}: expected one match, got {text.count(old)}")
    return text.replace(old, new, 1)


def derive_file(rel: str, text: str) -> str:
    if rel == "host/gl/emulation_gl.h":
        text = replace_once(text, """    HandleType createEmulatedEglContext(uint32_t emulatedConfigIndex, HandleType shareContextHandle,\n                                        GLESApi api);\n\n    void destroyEmulatedEglContext(HandleType contextHandle);\n""", """    HandleType createEmulatedEglContext(uint32_t emulatedConfigIndex, HandleType shareContextHandle,\n                                        GLESApi api);\n\n    // The Locked variants require the context-structure write lock to be held by the caller.\n    // FrameBuffer uses them after acquiring the context lock and before its own state locks so\n    // render-thread readers cannot form an inverse lock-order cycle.\n    HandleType createEmulatedEglContextLocked(uint32_t emulatedConfigIndex,\n                                              HandleType shareContextHandle, GLESApi api);\n\n    void destroyEmulatedEglContext(HandleType contextHandle);\n    void destroyEmulatedEglContextLocked(HandleType contextHandle);\n""", rel)
        text = replace_once(text, """    void drainRenderThreadContexts();\n    void drainRenderThreadSurfaces();\n""", """    void drainRenderThreadContexts();\n    void drainRenderThreadContextsLocked();\n    void drainRenderThreadSurfaces();\n""", rel)
        text = replace_once(text, """    void lockContextStructureRead() { mContextStructureLock.lockRead(); }\n    void unlockContextStructureRead() { mContextStructureLock.unlockRead(); }\n\n    void createTrivialContext(HandleType shared, HandleType* contextOut, HandleType* surfOut);\n""", """    void lockContextStructureRead() { mContextStructureLock.lockRead(); }\n    void unlockContextStructureRead() { mContextStructureLock.unlockRead(); }\n    void lockContextStructureWrite() { mContextStructureLock.lockWrite(); }\n    void unlockContextStructureWrite() { mContextStructureLock.unlockWrite(); }\n\n    void createTrivialContext(HandleType shared, HandleType* contextOut, HandleType* surfOut);\n    void createTrivialContextLocked(HandleType shared, HandleType* contextOut, HandleType* surfOut);\n""", rel)
        return text

    if rel == "host/gl/emulation_gl.cpp":
        text = replace_once(text, """HandleType EmulationGl::createEmulatedEglContext(uint32_t emulatedConfigIndex,\n                                                 HandleType shareContextHandle, GLESApi api) {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    HandleType handle = mGlobalState->genHandleLocked();\n""", """HandleType EmulationGl::createEmulatedEglContext(uint32_t emulatedConfigIndex,\n                                                 HandleType shareContextHandle, GLESApi api) {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    return createEmulatedEglContextLocked(emulatedConfigIndex, shareContextHandle, api);\n}\n\nHandleType EmulationGl::createEmulatedEglContextLocked(uint32_t emulatedConfigIndex,\n                                                       HandleType shareContextHandle, GLESApi api) {\n    HandleType handle = mGlobalState->genHandleLocked();\n""", rel)
        text = replace_once(text, """void EmulationGl::destroyEmulatedEglContext(HandleType contextHandle) {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    auto it = mContexts.find(contextHandle);\n""", """void EmulationGl::destroyEmulatedEglContext(HandleType contextHandle) {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    destroyEmulatedEglContextLocked(contextHandle);\n}\n\nvoid EmulationGl::destroyEmulatedEglContextLocked(HandleType contextHandle) {\n    auto it = mContexts.find(contextHandle);\n""", rel)
        text = replace_once(text, """void EmulationGl::drainRenderThreadContexts() {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    RenderThreadInfoGl* const tinfo = RenderThreadInfoGl::get();\n""", """void EmulationGl::drainRenderThreadContexts() {\n    gfxstream::base::AutoWriteLock contextLock(mContextStructureLock);\n    drainRenderThreadContextsLocked();\n}\n\nvoid EmulationGl::drainRenderThreadContextsLocked() {\n    RenderThreadInfoGl* const tinfo = RenderThreadInfoGl::get();\n""", rel)
        text = replace_once(text, """void EmulationGl::createTrivialContext(HandleType shared, HandleType* contextOut,\n                                       HandleType* surfOut) {\n    assert(contextOut);\n    assert(surfOut);\n\n    *contextOut = createEmulatedEglContext(0, shared, GLESApi_2);\n    *surfOut = createEmulatedEglWindowSurface(0, 1, 1);\n}\n""", """void EmulationGl::createTrivialContext(HandleType shared, HandleType* contextOut,\n                                       HandleType* surfOut) {\n    assert(contextOut);\n    assert(surfOut);\n\n    *contextOut = createEmulatedEglContext(0, shared, GLESApi_2);\n    *surfOut = createEmulatedEglWindowSurface(0, 1, 1);\n}\n\nvoid EmulationGl::createTrivialContextLocked(HandleType shared, HandleType* contextOut,\n                                              HandleType* surfOut) {\n    assert(contextOut);\n    assert(surfOut);\n\n    *contextOut = createEmulatedEglContextLocked(0, shared, GLESApi_2);\n    *surfOut = createEmulatedEglWindowSurface(0, 1, 1);\n}\n""", rel)
        return text

    if rel == "host/frame_buffer.cpp":
        text = replace_once(text, """using gfxstream::host::gl::TextureDraw;
#endif
using gfxstream::host::vk::AstcEmulationMode;
""", """using gfxstream::host::gl::TextureDraw;

// Context-structure writers must run before FrameBuffer::Impl::m_lock.
// RenderThread holds the read side while dispatching GLES commands, some of which
// acquire m_lock. Acquiring m_lock first lets a context create/destroy operation
// wait on the reader while the reader waits on m_lock.
//
// The operation gate closes the pointer-to-lock window during teardown. A scope
// enters the gate before reading m_emulationGl and keeps the context object alive
// through context-lock acquisition; the destructor marks shutdown under the same
// gate and does not reset m_emulationGl until existing scopes have drained.
class ContextStructureWriteScope {
   public:
    ContextStructureWriteScope(
            gfxstream::base::Lock& operationLock,
            const std::atomic_bool& shuttingDown,
            const std::function<EmulationGl*()>& emulationGlProvider)
        : m_emulationGl(nullptr) {
        operationLock.lock();
        if (!shuttingDown.load(std::memory_order_acquire)) {
            m_emulationGl = emulationGlProvider();
            if (m_emulationGl) {
                m_emulationGl->lockContextStructureWrite();
            }
        }
        operationLock.unlock();
    }

    ContextStructureWriteScope(const ContextStructureWriteScope&) = delete;
    ContextStructureWriteScope& operator=(const ContextStructureWriteScope&) = delete;

    ~ContextStructureWriteScope() {
        if (m_emulationGl) {
            m_emulationGl->unlockContextStructureWrite();
        }
    }

    bool hasEmulationGl() const { return m_emulationGl != nullptr; }

   private:
    EmulationGl* m_emulationGl;
};
#endif
using gfxstream::host::vk::AstcEmulationMode;
""", rel)

        text = replace_once(text, """    void lockContextStructureRead() {
        if (m_emulationGl) {
            m_emulationGl->lockContextStructureRead();
        }
    }
    void unlockContextStructureRead() {
        if (m_emulationGl) {
            m_emulationGl->unlockContextStructureRead();
        }
    }
""", """    void lockContextStructureRead() {
        m_emulationGlOperationLock.lock();
        // Keep lock/unlock pairing intact for readers that race shutdown. The
        // teardown fence acquires the same gate before resetting the pointer,
        // then waits for these readers to release the context read lock.
        if (m_emulationGl) {
            m_emulationGl->lockContextStructureRead();
        }
        m_emulationGlOperationLock.unlock();
    }
    void unlockContextStructureRead() {
        if (m_emulationGl) {
            m_emulationGl->unlockContextStructureRead();
        }
    }
""", rel)

        # Context lifecycle calls are also reachable while FrameBuffer::finalize()
        # is closing the global singleton. The existing callback lifetime gate
        # already provides the object lease and makes finalization wait for the
        # complete call. Keep this lease outside the context-write scope so the
        # scope unlocks before the lease is released.
        text = replace_once(text, """class FrameBufferCallbackLease {
   public:
    FrameBufferCallbackLease() {
        std::lock_guard<std::mutex> lock(sFrameBufferCallbackLifetimeMutex);
        if (sFrameBufferCallbackFinalizing || !sFrameBuffer) {
            return;
        }
        m_framebuffer = sFrameBuffer;
        m_generation = sFrameBufferGeneration;
        ++sFrameBufferCallbackLeases;
        ++sFrameBufferCallbackLeaseDepth;
    }
""", """class FrameBufferCallbackLease {
   public:
    FrameBufferCallbackLease() {
        std::lock_guard<std::mutex> lock(sFrameBufferCallbackLifetimeMutex);
        if (sFrameBufferCallbackFinalizing || !sFrameBuffer) {
            return;
        }
        m_framebuffer = sFrameBuffer;
        m_generation = sFrameBufferGeneration;
        ++sFrameBufferCallbackLeases;
        ++sFrameBufferCallbackLeaseDepth;
    }

    // Context lifecycle entry points operate on an Impl belonging to one
    // FrameBuffer. Require that exact singleton to still be live; this rejects
    // the call during global finalization before touching GL state.
    explicit FrameBufferCallbackLease(FrameBuffer* expected) {
        std::lock_guard<std::mutex> lock(sFrameBufferCallbackLifetimeMutex);
        if (sFrameBufferCallbackFinalizing || !sFrameBuffer ||
            (expected && sFrameBuffer != expected)) {
            return;
        }
        m_framebuffer = sFrameBuffer;
        m_generation = sFrameBufferGeneration;
        ++sFrameBufferCallbackLeases;
        ++sFrameBufferCallbackLeaseDepth;
    }
""", rel)

        text = replace_once(text, """    gfxstream::base::Lock m_lock;
""", """    // Serializes the pointer-to-context-lock handoff with FrameBuffer teardown.
    // Lifecycle scopes release this gate only after they own the EmulationGl lock.
    gfxstream::base::Lock m_emulationGlOperationLock;
    gfxstream::base::Lock m_lock;
""", rel)

        text = replace_once(text, """FrameBuffer::Impl::~Impl() {
    AutoLock fbLock(m_lock);
    m_shuttingDown.store(true, std::memory_order_release);
""", """FrameBuffer::Impl::~Impl() {
    // Close new context operations before taking m_lock. Existing scopes that
    // entered the gate before shutdown are allowed to drain at the reset fence
    // below, so a raw EmulationGl pointer cannot outlive its owner.
    m_emulationGlOperationLock.lock();
    m_shuttingDown.store(true, std::memory_order_release);
    m_emulationGlOperationLock.unlock();

    AutoLock fbLock(m_lock);
""", rel)

        text = replace_once(text, """    if (m_emulationGl) {
        m_emulationGl.reset();
    }
    if (m_emulationVk) {
""", """    // The gate prevents new context readers/writers while the context write
    // lock drains pre-shutdown scopes. Release m_lock first so a scope that
    // already owns the context lock can finish its body.
    fbLock.unlock();
    m_emulationGlOperationLock.lock();
    EmulationGl* emulationGl = m_emulationGl.get();
    if (emulationGl) {
        emulationGl->lockContextStructureWrite();
    }
    fbLock.lock();
    if (emulationGl) {
        // Keep m_lock held while releasing the context lock and resetting the
        // owner. The shutdown gate remains held, so no new scope can observe
        // the pointer between these operations.
        emulationGl->unlockContextStructureWrite();
    }
    if (m_emulationGl) {
        m_emulationGl.reset();
    }
    m_emulationGlOperationLock.unlock();
    if (m_emulationVk) {
""", rel)

        void_write_scope = """    FrameBufferCallbackLease callbackLease(m_framebuffer);
    if (!callbackLease.get()) {
        return;
    }
    ContextStructureWriteScope contextStructureWrite(
            m_emulationGlOperationLock, m_shuttingDown,
            [this]() { return m_emulationGl.get(); });
    if (!contextStructureWrite.hasEmulationGl()) {
        return;
    }
"""
        value_write_scope = """    FrameBufferCallbackLease callbackLease(m_framebuffer);
    if (!callbackLease.get()) {
        return 0;
    }
    ContextStructureWriteScope contextStructureWrite(
            m_emulationGlOperationLock, m_shuttingDown,
            [this]() { return m_emulationGl.get(); });
    if (!contextStructureWrite.hasEmulationGl()) {
        return 0;
    }
"""
        text = replace_once(text, """    AutoLock mutex(m_lock);
    if (m_emulationGl) {
        m_emulationGl->createTrivialContext(shared, contextOut, surfOut);
    }
""", void_write_scope + """    AutoLock mutex(m_lock);
    if (m_emulationGl) {
        m_emulationGl->createTrivialContextLocked(shared, contextOut, surfOut);
    }
""", rel)
        text = replace_once(text, """    ENSURE_GL_EMULATION_VALUE(0);
    AutoLock mutex(m_lock);
    AutoLock colorBufferMapLock(m_colorBufferMapLock);

    return m_emulationGl->createEmulatedEglContext(config, shareContextHandle, version);
""", value_write_scope + """    AutoLock mutex(m_lock);
    AutoLock colorBufferMapLock(m_colorBufferMapLock);

    return m_emulationGl->createEmulatedEglContextLocked(config, shareContextHandle, version);
""", rel)
        text = replace_once(text, """    ENSURE_GL_EMULATION_VOID();
    AutoLock mutex(m_lock);
    sweepColorBuffersLocked();

    m_emulationGl->destroyEmulatedEglContext(contextHandle);
""", void_write_scope + """    AutoLock mutex(m_lock);
    sweepColorBuffersLocked();

    m_emulationGl->destroyEmulatedEglContextLocked(contextHandle);
""", rel)
        text = replace_once(text, """    AutoLock mutex(m_lock);
    if (m_emulationGl) {
        m_emulationGl->drainRenderThreadContexts();
    }
""", void_write_scope + """    AutoLock mutex(m_lock);
    if (m_emulationGl) {
        m_emulationGl->drainRenderThreadContextsLocked();
    }
""", rel)

        # The public FrameBuffer wrappers must hold the same lease before
        # dereferencing mImpl. The Impl lease above then covers its context
        # write scope; keeping both layers makes the boundary explicit for
        # callers that race FrameBuffer::finalize().
        text = replace_once(text, """void FrameBuffer::createTrivialContext(HandleType shared, HandleType* contextOut,
                                       HandleType* surfOut) {
    mImpl->createTrivialContext(shared, contextOut, surfOut);
}
""", """void FrameBuffer::createTrivialContext(HandleType shared, HandleType* contextOut,
                                       HandleType* surfOut) {
    FrameBufferCallbackLease callbackLease(this);
    if (!callbackLease.get()) {
        return;
    }
    mImpl->createTrivialContext(shared, contextOut, surfOut);
}
""", rel)
        text = replace_once(text, """HandleType FrameBuffer::createEmulatedEglContext(int p_config, HandleType p_share,
                                                 GLESApi version) {
    return mImpl->createEmulatedEglContext(p_config, p_share, version);
}
""", """HandleType FrameBuffer::createEmulatedEglContext(int p_config, HandleType p_share,
                                                 GLESApi version) {
    FrameBufferCallbackLease callbackLease(this);
    if (!callbackLease.get()) {
        return 0;
    }
    return mImpl->createEmulatedEglContext(p_config, p_share, version);
}
""", rel)
        text = replace_once(text, """void FrameBuffer::destroyEmulatedEglContext(HandleType p_context) {
    mImpl->destroyEmulatedEglContext(p_context);
}
""", """void FrameBuffer::destroyEmulatedEglContext(HandleType p_context) {
    FrameBufferCallbackLease callbackLease(this);
    if (!callbackLease.get()) {
        return;
    }
    mImpl->destroyEmulatedEglContext(p_context);
}
""", rel)
        text = replace_once(text, """void FrameBuffer::drainGlRenderThreadContexts() { mImpl->drainGlRenderThreadContexts(); }
""", """void FrameBuffer::drainGlRenderThreadContexts() {
    FrameBufferCallbackLease callbackLease(this);
    if (!callbackLease.get()) {
        return;
    }
    mImpl->drainGlRenderThreadContexts();
}
""", rel)
        return text
    raise SystemExit(rel)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument(
        '--source', type=Path, required=True,
        help='gfxstream source root containing host/frame_buffer.cpp',
    )
    ap.add_argument(
        '--out', type=Path, required=True,
        help='empty or disposable directory for overlays, patch, and provenance',
    )
    ap.add_argument(
        '--baseline-gpu0043', type=Path,
        help='optional external GPU0043 candidate directory recorded in provenance',
    )
    ap.add_argument(
        '--support-archive', type=Path,
        help='optional external GL-server archive recorded in provenance',
    )
    args = ap.parse_args()
    if not args.source.is_dir():
        ap.error(f'--source is not a directory: {args.source}')
    if not (args.source / FILES[0]).is_file():
        ap.error(f'--source does not contain the expected gfxstream files: {args.source}')
    args.out.mkdir(parents=True, exist_ok=True)
    patch_lines = []
    manifest = []
    for rel in FILES:
        before = (args.source / rel).read_text()
        after = derive_file(rel, before)
        target = args.out / 'source-overlay' / 'hardware/google/gfxstream' / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(after)
        patch_lines.extend(difflib.unified_diff(
            before.splitlines(True), after.splitlines(True),
            fromfile='a/hardware/google/gfxstream/' + rel,
            tofile='b/hardware/google/gfxstream/' + rel,
            n=3,
        ))
        manifest.append({
            'path': rel,
            'before_sha256': hashlib.sha256(before.encode()).hexdigest(),
            'after_sha256': hashlib.sha256(after.encode()).hexdigest(),
            'changed_lines': sum(1 for _ in difflib.unified_diff(before.splitlines(), after.splitlines(), n=0)),
        })
    patch = args.out / 'gpu0045-context-lock-order.patch'
    patch.write_text(''.join(patch_lines))
    data = {
        'schema': 'meomeoplayer.android-engine.gpu0045-context-lock-order-provenance.v1',
        'candidate': 'GPU0045',
        'purpose': 'Acquire EmulationGl context-structure write lock before FrameBuffer m_lock for context lifecycle operations, eliminating the observed reader/writer inversion while retaining Host GPU rendering.',
        'source_commit': '04d0287b04f72d908c621a919fa2ea5c563b1a66',
        'source_root': str(args.source),
        'files': manifest,
        'patch': {'path': str(patch), 'sha256': hashlib.sha256(patch.read_bytes()).hexdigest()},
        'baseline': {
            'gpu0043_candidate': str(args.baseline_gpu0043) if args.baseline_gpu0043 else None,
            'support_archive': str(args.support_archive) if args.support_archive else None,
        },
        'lock_graph': {
            'writer_before': 'FrameBuffer::Impl::createEmulatedEglContext -> m_lock -> m_colorBufferMapLock -> EmulationGl::createEmulatedEglContext -> mContextStructureLock(write)',
            'writer_after': 'ContextStructureWriteScope -> mContextStructureLock(write) -> m_lock -> m_colorBufferMapLock -> EmulationGl::*Locked',
            'reader_observed': 'RenderThread::main -> mContextStructureLock(read) -> GLES decoder -> FrameBuffer::Impl::readColorBuffer -> m_lock',
            'post_worker_observed': 'PostWorker::composeImpl -> FrameBuffer::Impl::findColorBuffer -> m_colorBufferMapLock',
            'screenshot_observed': 'FrameBuffer::Impl::getScreenshot -> m_lock',
            'wait_scope': 'getScreenshot unlocks m_lock before completeFuture.wait; composeWithCallback releases m_lock before compose waits its callback future',
            'teardown_gate': 'm_emulationGlOperationLock serializes pointer handoff; shutdown closes new entrants, and the context write lock drains existing readers before m_emulationGl.reset()',
        },
        'host_gpu_policy': 'No software-rendering fallback is introduced; this candidate only changes lock ordering and GL context lifecycle wrappers.',
    }
    (args.out / 'gpu0045-context-lock-order.provenance.json').write_text(json.dumps(data, indent=2) + '\n')
    print(json.dumps({'patch': str(patch), 'patch_sha256': data['patch']['sha256'], 'manifest': manifest}, indent=2))

if __name__ == '__main__':
    main()
