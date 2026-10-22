/* Copyright (C) 2011 The Android Open Source Project
**
** This software is licensed under the terms of the GNU General Public
** License version 2, as published by the Free Software Foundation, and
** may be copied, distributed, and modified under those terms.
**
** This program is distributed in the hope that it will be useful,
** but WITHOUT ANY WARRANTY; without even the implied warranty of
** MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
** GNU General Public License for more details.
*/
// SPDX-License-Identifier: GPL-2.0-only
// Portions Copyright (C) 2026 MeoMeoPlayer contributors.
// Backend renderer state derived from AOSP android/opengles.cpp.
// QEMU host startup remains outside this backend bridge.

#include "host-common/opengles.h"

#include <cstdint>

#include "gfxstream/host/address_space_graphics.h"
#include "render-utils/Renderer.h"
#include "render-utils/address_space_graphics_types.h"
#include "android/opengl/GLProcessPipe.h"

namespace {

using gfxstream::host::AddressSpaceGraphicsContext;
using gfxstream::AsgConsumerCreateInfo;
using gfxstream::ConsumerInterface;
using gfxstream::RendererPtr;
using gfxstream::Stream;

// This is the canonical private strong renderer owner from opengles.cpp.
// The backend bridge does not introduce a weak lifetime or an additional
// ownership layer: the process-local renderer remains alive until a waited
// stop releases it.
RendererPtr sRenderer = nullptr;

void installAddressSpaceConsumer() {
    ConsumerInterface interface = {
            // create
            [](const AsgConsumerCreateInfo& info, Stream* loadStream) {
                return sRenderer->addressSpaceGraphicsConsumerCreate(info, loadStream);
            },
            // destroy
            [](void* consumer) {
                sRenderer->addressSpaceGraphicsConsumerDestroy(consumer);
            },
            // pre save
            [](void* consumer) {
                sRenderer->addressSpaceGraphicsConsumerPreSave(consumer);
            },
            // global presave
            []() { sRenderer->pauseAllPreSave(); },
            // save
            [](void* consumer, Stream* stream) {
                sRenderer->addressSpaceGraphicsConsumerSave(consumer, stream);
            },
            // global postsave
            []() { sRenderer->resumeAll(); },
            // postSave
            [](void* consumer) {
                sRenderer->addressSpaceGraphicsConsumerPostSave(consumer);
            },
            // postLoad
            [](void* consumer) {
                sRenderer->addressSpaceGraphicsConsumerRegisterPostLoadRenderThread(
                        consumer);
            },
            // global preload
            []() {
                // ASG-created render threads must be removed from the process
                // pipe registry before the renderer waits for process cleanup.
                // This is the canonical cleanup ordering, expressed directly
                // against the real renderer rather than QEMU's dispatch table.
                android::opengl::forEachProcessPipeIdRunAndErase(
                        [](uint64_t id) {
                            if (sRenderer) {
                                sRenderer->cleanupProcGLObjects(id);
                            }
                        });
                if (sRenderer) {
                    sRenderer->waitForProcessCleanup();
                }
            },
            // reloadRingConfig
            [](void* consumer) {
                sRenderer->addressSpaceGraphicsConsumerReloadRingConfig(consumer);
            },
    };
    AddressSpaceGraphicsContext::setConsumer(interface);
}

}  // namespace

extern "C" {

const gfxstream::RendererPtr& android_getOpenglesRenderer() {
    return sRenderer;
}

void android_setOpenglesRenderer(gfxstream::RendererPtr* ptr) {
    // The backend contract supplies a valid pointer to the process-local
    // strong RendererPtr.  Copying it preserves the canonical shared owner.
    sRenderer = *ptr;
    installAddressSpaceConsumer();
}

}  // extern "C"

void android_stopOpenglesRenderer(bool wait) {
    if (!sRenderer) {
        return;
    }

    // The backend host loader does not run here, so there is no private
    // gfxstream stop hook to invoke.  Preserve canonical stop-before-reset
    // ordering and release the strong owner only for a waited stop.
    sRenderer->stop(wait);
    if (wait) {
        sRenderer.reset();
    }
}
