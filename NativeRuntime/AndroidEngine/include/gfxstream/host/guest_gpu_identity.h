// Copyright (C) 2026 MeoMeoPlayer contributors
//
// Shared helper for the gfxstream GLES identity boundary.  The candidate
// patch adds this private header next to the host include surface; it does not
// export a new runtime symbol.

#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <string>

#include "gfxstream/system/System.h"

namespace gfxstream::host::guest_gpu_identity {

constexpr size_t kRendererMaximumBytes = 255;
constexpr size_t kVendorMaximumBytes = 128;

namespace {

struct Overrides {
    std::string renderer;
    std::string vendor;
    bool rendererEnabled = false;
    bool vendorEnabled = false;
};

}  // namespace

enum class Label {
    Renderer,
    Vendor,
};

static inline bool isContinuationByte(uint8_t byte) {
    return (byte & 0xc0u) == 0x80u;
}

// GL identity labels are UTF-8 strings.  Keep printable Unicode, but reject
// C0/C1 controls, DEL, Unicode line separators, malformed sequences, and
// values outside the scalar range.  The byte caps are part of the environment
// contract and are intentionally checked before the value reaches snprintf.
static inline bool isPrintableUTF8(const std::string& value, size_t maximumBytes) {
    if (value.empty() || value.size() > maximumBytes) {
        return false;
    }

    size_t index = 0;
    while (index < value.size()) {
        const uint8_t lead = static_cast<uint8_t>(value[index]);
        uint32_t codePoint = 0;
        size_t width = 0;

        if (lead <= 0x7fu) {
            codePoint = lead;
            width = 1;
        } else if (lead >= 0xc2u && lead <= 0xdfu) {
            codePoint = lead & 0x1fu;
            width = 2;
        } else if (lead >= 0xe0u && lead <= 0xefu) {
            codePoint = lead & 0x0fu;
            width = 3;
        } else if (lead >= 0xf0u && lead <= 0xf4u) {
            codePoint = lead & 0x07u;
            width = 4;
        } else {
            return false;
        }

        if (index + width > value.size()) {
            return false;
        }
        for (size_t continuation = 1; continuation < width; ++continuation) {
            const uint8_t byte = static_cast<uint8_t>(value[index + continuation]);
            if (!isContinuationByte(byte)) {
                return false;
            }
            codePoint = (codePoint << 6) | (byte & 0x3fu);
        }

        if ((width == 3 && codePoint < 0x800u) ||
            (width == 4 && codePoint < 0x10000u) ||
            (codePoint >= 0xd800u && codePoint <= 0xdfffu) ||
            codePoint > 0x10ffffu ||
            codePoint <= 0x1fu ||
            (codePoint >= 0x7fu && codePoint <= 0x9fu) ||
            codePoint == 0x2028u ||
            codePoint == 0x2029u) {
            return false;
        }
        index += width;
    }
    return true;
}

static inline Overrides fromValues(const std::string& renderer, const std::string& vendor) {
    Overrides result;
    if (isPrintableUTF8(renderer, kRendererMaximumBytes)) {
        result.renderer = renderer;
        result.rendererEnabled = true;
    }
    if (isPrintableUTF8(vendor, kVendorMaximumBytes)) {
        result.vendor = vendor;
        result.vendorEnabled = true;
    }
    return result;
}

static inline Overrides readFromEnvironment() {
    return fromValues(
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_RENDERER"),
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_VENDOR"));
}

static inline const Overrides& snapshot() {
    static const Overrides overrides = readFromEnvironment();
    return overrides;
}

static inline void apply(Label label, std::string& value, const Overrides& overrides) {
    if (label == Label::Renderer && overrides.rendererEnabled) {
        value = overrides.renderer;
    } else if (label == Label::Vendor && overrides.vendorEnabled) {
        value = overrides.vendor;
    }
}

// This is the exact negative-length / NUL-terminated response contract used
// by rcGetGLString.  Keeping it here lets the candidate probe exercise the
// helper that production code calls, rather than a copy of its behavior.
static inline int copyForGLQuery(const std::string& value, void* buffer, int bufferSize) {
    const int nextBufferSize = static_cast<int>(value.size()) + 1;
    if (!buffer || nextBufferSize > bufferSize) {
        return -nextBufferSize;
    }
    std::snprintf(static_cast<char*>(buffer), nextBufferSize, "%s", value.c_str());
    return nextBufferSize;
}

}  // namespace gfxstream::host::guest_gpu_identity
