// Candidate-only diagnostics for the hardware IOSurface presentation path.
//
// This header is intentionally opt-in.  The counters are compiled into the
// candidate host renderer, but every operation is a no-op unless
// MEOMEOPLAYER_GPU_DIAGNOSTICS=1 is present in the candidate process
// environment.  It never reads pixels, waits for the GPU, changes GL state,
// or selects a software renderer.

#pragma once

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#include "gfxstream/common/logging.h"

namespace gfxstream {
namespace host {
namespace gl {

class MeoMeoGpuDiagnostics final {
  public:
    enum class Event : size_t {
        kComposeEnter,
        kComposeTargetMissing,
        kComposeTargetNonGl,
        kComposeTargetFboComplete,
        kComposeTargetFboIncomplete,
        kComposeLayerDevice,
        kComposeLayerClient,
        kComposeLayerMissing,
        kComposeLayerNonGl,
        kDrawEnter,
        kDrawInvalidComposition,
        kDrawInvalidBlend,
        kDrawGlError,
        kBlitEnter,
        kBlitMissingEntrypoint,
        kBlitContextFailure,
        kBlitPreviousContextFailure,
        kBlitSourceFboIncomplete,
        kBlitDestinationFboComplete,
        kBlitDestinationFboIncomplete,
        kBlitGlError,
        kBlitGlError506,
        kBlitFenceFailure,
        kBlitSuccess,
        kAngleReadTarget,
        kAngleReadTargetNone,
        kAngleReadTargetOutOfBounds,
        kAngleReadTargetDrawableFailure,
        kAngleReadTargetAttachmentMissing,
        kAngleReadTargetUnusable,
        kAngleBlitWithDraw,
        kEventCount,
    };

    static bool enabled() {
        static const bool value = [] {
            const char *raw = std::getenv("MEOMEOPLAYER_GPU_DIAGNOSTICS");
            return raw != nullptr && std::strcmp(raw, "1") == 0;
        }();
        return value;
    }

    static void record(Event event) {
        if (!enabled()) {
            return;
        }
        counters().events[static_cast<size_t>(event)].fetch_add(1, std::memory_order_relaxed);
        reportIfDue();
    }

    static void recordGlError(Event event, uint32_t error) {
        if (!enabled()) {
            return;
        }
        if (error != 0u) {
            record(event);
        }
        auto &state = counters();
        state.lastGlError.store(error, std::memory_order_relaxed);
        if (error == 0x0506u) {
            state.glError506.fetch_add(1, std::memory_order_relaxed);
            record(Event::kBlitGlError506);
        }
    }

    // The source format is the gfxstream ColorBuffer format and its mapped GL
    // internal format.  The destination values are the implementation read
    // format/type reported by the currently bound native default framebuffer.
    // They are metadata queries only; they do not bind, draw, or read pixels.
    static void recordFormats(uint32_t sourceFormat,
                              uint32_t sourceInternalFormat,
                              uint32_t destinationReadFormat,
                              uint32_t destinationReadType) {
        if (!enabled()) {
            return;
        }
        auto &state = counters();
        state.sourceFormat.store(sourceFormat, std::memory_order_relaxed);
        state.sourceInternalFormat.store(sourceInternalFormat, std::memory_order_relaxed);
        state.destinationReadFormat.store(destinationReadFormat, std::memory_order_relaxed);
        state.destinationReadType.store(destinationReadType, std::memory_order_relaxed);
        reportIfDue();
    }

  private:
    struct State {
        std::atomic<uint64_t> events[static_cast<size_t>(Event::kEventCount)]{};
        std::atomic<uint64_t> nextReportNs{0};
        std::atomic<uint32_t> lastGlError{0};
        std::atomic<uint64_t> glError506{0};
        std::atomic<uint32_t> sourceFormat{0};
        std::atomic<uint32_t> sourceInternalFormat{0};
        std::atomic<uint32_t> destinationReadFormat{0};
        std::atomic<uint32_t> destinationReadType{0};
    };

    static State &counters() {
        static State state;
        return state;
    }

    static uint64_t count(Event event) {
        return counters().events[static_cast<size_t>(event)].load(std::memory_order_relaxed);
    }

    static void reportIfDue() {
        auto &state = counters();
        const uint64_t now = static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                                        std::chrono::steady_clock::now().time_since_epoch())
                                                        .count());
        uint64_t next = state.nextReportNs.load(std::memory_order_relaxed);
        if (now < next ||
            !state.nextReportNs.compare_exchange_weak(next, now + 1000000000ull,
                                                       std::memory_order_relaxed,
                                                       std::memory_order_relaxed)) {
            return;
        }

        GFXSTREAM_INFO(
            "MEOMEOPLAYER_GPU_DIAGNOSTICS compose=%llu target_missing=%llu target_non_gl=%llu "
            "target_fbo_ok=%llu target_fbo_bad=%llu layers_device=%llu layers_client=%llu "
            "layers_missing=%llu layers_non_gl=%llu draws=%llu draw_bad_mode=%llu "
            "draw_bad_blend=%llu draw_errors=%llu blits=%llu missing_entrypoint=%llu "
            "context_fail=%llu previous_context_fail=%llu source_fbo_bad=%llu "
            "destination_fbo_ok=%llu destination_fbo_bad=%llu blit_errors=%llu "
            "blit_506=%llu fence_fail=%llu blit_ok=%llu angle_read=%llu angle_none=%llu "
            "angle_oob=%llu angle_drawable_fail=%llu angle_attachment_missing=%llu "
            "angle_unusable=%llu angle_blit_draw=%llu last_gl_error=0x%x "
            "source_format=%u source_internal=0x%x destination_read_format=0x%x "
            "destination_read_type=0x%x",
            static_cast<unsigned long long>(count(Event::kComposeEnter)),
            static_cast<unsigned long long>(count(Event::kComposeTargetMissing)),
            static_cast<unsigned long long>(count(Event::kComposeTargetNonGl)),
            static_cast<unsigned long long>(count(Event::kComposeTargetFboComplete)),
            static_cast<unsigned long long>(count(Event::kComposeTargetFboIncomplete)),
            static_cast<unsigned long long>(count(Event::kComposeLayerDevice)),
            static_cast<unsigned long long>(count(Event::kComposeLayerClient)),
            static_cast<unsigned long long>(count(Event::kComposeLayerMissing)),
            static_cast<unsigned long long>(count(Event::kComposeLayerNonGl)),
            static_cast<unsigned long long>(count(Event::kDrawEnter)),
            static_cast<unsigned long long>(count(Event::kDrawInvalidComposition)),
            static_cast<unsigned long long>(count(Event::kDrawInvalidBlend)),
            static_cast<unsigned long long>(count(Event::kDrawGlError)),
            static_cast<unsigned long long>(count(Event::kBlitEnter)),
            static_cast<unsigned long long>(count(Event::kBlitMissingEntrypoint)),
            static_cast<unsigned long long>(count(Event::kBlitContextFailure)),
            static_cast<unsigned long long>(count(Event::kBlitPreviousContextFailure)),
            static_cast<unsigned long long>(count(Event::kBlitSourceFboIncomplete)),
            static_cast<unsigned long long>(count(Event::kBlitDestinationFboComplete)),
            static_cast<unsigned long long>(count(Event::kBlitDestinationFboIncomplete)),
            static_cast<unsigned long long>(count(Event::kBlitGlError)),
            static_cast<unsigned long long>(state.glError506.load(std::memory_order_relaxed)),
            static_cast<unsigned long long>(count(Event::kBlitFenceFailure)),
            static_cast<unsigned long long>(count(Event::kBlitSuccess)),
            static_cast<unsigned long long>(count(Event::kAngleReadTarget)),
            static_cast<unsigned long long>(count(Event::kAngleReadTargetNone)),
            static_cast<unsigned long long>(count(Event::kAngleReadTargetOutOfBounds)),
            static_cast<unsigned long long>(count(Event::kAngleReadTargetDrawableFailure)),
            static_cast<unsigned long long>(count(Event::kAngleReadTargetAttachmentMissing)),
            static_cast<unsigned long long>(count(Event::kAngleReadTargetUnusable)),
            static_cast<unsigned long long>(count(Event::kAngleBlitWithDraw)),
            state.lastGlError.load(std::memory_order_relaxed),
            state.sourceFormat.load(std::memory_order_relaxed),
            state.sourceInternalFormat.load(std::memory_order_relaxed),
            state.destinationReadFormat.load(std::memory_order_relaxed),
            state.destinationReadType.load(std::memory_order_relaxed));
    }
};

}  // namespace gl
}  // namespace host
}  // namespace gfxstream
