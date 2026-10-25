// Copyright (C) 2026 MeoMeoPlayer contributors
//
// Candidate-only process-scoped GLES identity selector for GPU0043.
// This file is intentionally staged outside the product source tree until
// the parent review and native build gates are complete.

#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <limits>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include "gfxstream/system/System.h"

namespace gfxstream::host::guest_gpu_identity {

constexpr size_t kRendererMaximumBytes = 255;
constexpr size_t kVendorMaximumBytes = 128;
constexpr size_t kProcessNameMaximumBytes = 255;
constexpr size_t kTargetPackageMaximumNameBytes = 255;
constexpr size_t kTargetPackagesMaximumCount = 32;
constexpr size_t kTargetPackagesMaximumBytes = 4096;
constexpr std::string_view kIdentityScopeValue = "android-package-list";

enum class Label {
    Renderer,
    Vendor,
};

struct Overrides {
    std::string renderer;
    std::string vendor;
    bool rendererEnabled = false;
    bool vendorEnabled = false;
};

struct Registry {
    Overrides custom;
    std::vector<std::string> targetPackages;
};

struct ProcessIdentity {
    uint64_t puid = 0;
    std::string rawName;
    std::string packageName;
};

struct Selection {
    bool custom = false;
    Overrides values;
};

struct SelectionLatch {
    bool latched = false;
    Overrides selected;

    void reset() {
        latched = false;
        selected = {};
    }

    const Overrides& latch(const Registry& registry,
                            uint64_t puid,
                            std::string_view processName);
};

static inline bool isContinuationByte(uint8_t byte) {
    return (byte & 0xc0u) == 0x80u;
}

// GL identity labels are UTF-8 strings. Keep printable Unicode, but reject
// C0/C1 controls, DEL, Unicode line separators, malformed sequences, and
// values outside the scalar range.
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

static inline bool isNameChar(char value) {
    return (value >= 'a' && value <= 'z') ||
           (value >= 'A' && value <= 'Z') ||
           (value >= '0' && value <= '9') ||
           value == '_';
}

static inline bool isNameSegment(std::string_view value, bool requireLetterFirst = false) {
    if (value.empty()) {
        return false;
    }
    const char first = value.front();
    const bool letterFirst =
            (first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z');
    if (requireLetterFirst ? !letterFirst : !isNameChar(first)) {
        return false;
    }
    for (char current : value) {
        if (!isNameChar(current)) {
            return false;
        }
    }
    return true;
}

// The guest process name is treated as an Android process identifier. The
// base package is matched exactly; an optional single ":service" suffix is
// allowed and is removed only for matching.
static inline bool isValidBasePackage(std::string_view value) {
    if (value.empty() || value.size() > kTargetPackageMaximumNameBytes) {
        return false;
    }

    const size_t firstSeparator = value.find('.');
    if (firstSeparator == std::string_view::npos ||
        !isNameSegment(value.substr(0, firstSeparator), true)) {
        return false;
    }

    size_t start = firstSeparator + 1;
    while (start <= value.size()) {
        const size_t end = value.find('.', start);
        const size_t length = end == std::string_view::npos ? value.size() - start
                                                             : end - start;
        if (!isNameSegment(value.substr(start, length))) {
            return false;
        }
        if (end == std::string_view::npos) {
            return true;
        }
        start = end + 1;
    }
    return false;
}

static inline bool isValidProcessName(std::string_view value) {
    if (value.empty() || value.size() > kProcessNameMaximumBytes) {
        return false;
    }

    const size_t separator = value.find(':');
    const std::string_view base =
        separator == std::string_view::npos ? value : value.substr(0, separator);
    if (!isValidBasePackage(base)) {
        return false;
    }
    if (separator == std::string_view::npos) {
        return true;
    }

    const std::string_view suffix = value.substr(separator + 1);
    return !suffix.empty() && suffix.find(':') == std::string_view::npos &&
           isNameSegment(suffix);
}

// The wire parser only validates the bounded NUL-terminated transport value.
// Android also reports non-package render clients such as system_server and
// surfaceflinger. Package grammar is applied later by parseProcessIdentity so
// those names remain available for RenderThreadInfo diagnostics but cannot
// select a package-scoped profile.
static inline std::optional<std::string> parseWireProcessName(
        const char* value, size_t valueSize) {
    if (!value || valueSize < 2 || valueSize > kProcessNameMaximumBytes + 1 ||
        value[valueSize - 1] != '\0') {
        return std::nullopt;
    }

    for (size_t index = 0; index + 1 < valueSize; ++index) {
        if (value[index] == '\0') {
            return std::nullopt;
        }
    }

    std::string name(value, valueSize - 1);
    if (!isPrintableUTF8(name, kProcessNameMaximumBytes)) {
        return std::nullopt;
    }
    return name;
}

static inline std::optional<ProcessIdentity> parseProcessIdentity(
        uint64_t puid, std::string_view processName) {
    if (puid == 0 || puid == std::numeric_limits<uint64_t>::max() ||
        !isValidProcessName(processName)) {
        return std::nullopt;
    }

    const size_t separator = processName.find(':');
    const std::string_view packageName =
        separator == std::string_view::npos ? processName : processName.substr(0, separator);

    ProcessIdentity identity;
    identity.puid = puid;
    identity.rawName = std::string(processName);
    identity.packageName = std::string(packageName);
    return identity;
}

static inline std::vector<std::string> parseTargetPackages(
        const std::string& encodedTargets) {
    std::vector<std::string> targets;
    if (encodedTargets.empty()) {
        return targets;
    }
    if (encodedTargets.size() > kTargetPackagesMaximumBytes) {
        return {};
    }

    std::string_view previous;
    size_t start = 0;
    while (start <= encodedTargets.size()) {
        if (targets.size() >= kTargetPackagesMaximumCount) {
            return {};
        }
        const size_t end = encodedTargets.find(':', start);
        const size_t length = end == std::string::npos ? encodedTargets.size() - start
                                                        : end - start;
        const std::string_view target(encodedTargets.data() + start, length);
        if (!isValidBasePackage(target) ||
            (!previous.empty() && target <= previous)) {
            return {};
        }
        targets.emplace_back(target);
        previous = targets.back();
        if (end == std::string::npos) {
            break;
        }
        start = end + 1;
    }
    return targets;
}

static inline Registry registryFromValues(
        const std::string& renderer,
        const std::string& vendor,
        const std::string& encodedTargets,
        std::string_view identityScope = kIdentityScopeValue) {
    Registry registry;
    registry.custom = fromValues(renderer, vendor);
    if (identityScope == kIdentityScopeValue) {
        registry.targetPackages = parseTargetPackages(encodedTargets);
    }
    return registry;
}

static inline Registry registryFromEnvironment() {
    return registryFromValues(
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_RENDERER"),
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_VENDOR"),
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_TARGET_PACKAGES"),
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_IDENTITY_SCOPE"));
}

// Compatibility helper for the GPU0041 isolated contract probe. Production
// GPU0043 code must use registryFromEnvironment and selectForProcess.
static inline const Overrides& snapshot() {
    static const Overrides overrides = fromValues(
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_RENDERER"),
        gfxstream::base::getEnvironmentVariable("MEOMEOPLAYER_GUEST_GPU_VENDOR"));
    return overrides;
}

static inline const Registry& registrySnapshot() {
    static const Registry registry = registryFromEnvironment();
    return registry;
}

static inline Selection selectForProcess(const Registry& registry,
                                         uint64_t puid,
                                         std::string_view processName) {
    Selection result;
    const auto identity = parseProcessIdentity(puid, processName);
    if (!identity.has_value()) {
        return result;
    }

    for (const std::string& target : registry.targetPackages) {
        if (target == identity->packageName) {
            result.values = registry.custom;
            result.custom = result.values.rendererEnabled || result.values.vendorEnabled;
            return result;
        }
    }
    return result;
}

inline const Overrides& SelectionLatch::latch(const Registry& registry,
                                              uint64_t puid,
                                              std::string_view processName) {
    if (!latched) {
        latched = true;
        const Selection selection = selectForProcess(registry, puid, processName);
        if (selection.custom) {
            selected = selection.values;
        }
    }
    return selected;
}

static inline void apply(Label label, std::string& value, const Overrides& overrides) {
    if (label == Label::Renderer && overrides.rendererEnabled) {
        value = overrides.renderer;
    } else if (label == Label::Vendor && overrides.vendorEnabled) {
        value = overrides.vendor;
    }
}

// This is the exact negative-length / NUL-terminated response contract used
// by rcGetGLString.
static inline int copyForGLQuery(const std::string& value, void* buffer, int bufferSize) {
    const int nextBufferSize = static_cast<int>(value.size()) + 1;
    if (!buffer || nextBufferSize > bufferSize) {
        return -nextBufferSize;
    }
    std::snprintf(static_cast<char*>(buffer), nextBufferSize, "%s", value.c_str());
    return nextBufferSize;
}

}  // namespace gfxstream::host::guest_gpu_identity
