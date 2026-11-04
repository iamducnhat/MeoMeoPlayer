#include "gfxstream/host/guest_gpu_identity.h"

#include <array>
#include <iostream>
#include <limits>
#include <string>

namespace identity = gfxstream::host::guest_gpu_identity;

namespace {
bool expect(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL " << message << '\n';
        return false;
    }
    return true;
}

bool remainsAutomatic(const identity::Overrides& overrides) {
    return !overrides.rendererEnabled && !overrides.vendorEnabled;
}

bool remainsAutomatic(const identity::Selection& selection) {
    return !selection.custom &&
           !selection.values.rendererEnabled &&
           !selection.values.vendorEnabled;
}
}  // namespace

int main() {
    bool pass = true;

    const auto registry = identity::registryFromValues(
            "Adreno (TM) 830", "Qualcomm",
            "com.example.game:dev.meomeoplayer.performanceprobe");

    auto probe = identity::selectForProcess(
            registry, 101, "dev.meomeoplayer.performanceprobe");
    pass &= expect(probe.custom, "exact PerformanceProbe target selects custom profile");
    pass &= expect(probe.values.renderer == "Adreno (TM) 830" &&
                   probe.values.vendor == "Qualcomm",
                   "selected profile retains immutable renderer and vendor");

    auto gameService = identity::selectForProcess(
            registry, 102, "com.example.game:render");
    pass &= expect(gameService.custom,
                   "validated service suffix matches its exact base package");

    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 103, "com.example.gameevil")),
                   "near-match package does not select custom profile");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 104, "dev.meomeoplayer.home")),
                   "owned Home remains Automatic by default");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 105, "com.android.systemui")),
                   "SystemUI remains Automatic by default");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 106, "com.android.settings")),
                   "Settings remains Automatic by default");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 0, "com.example.game")),
                   "zero PUID fails closed");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, std::numeric_limits<uint64_t>::max(),
                             "com.example.game")),
                   "invalid PUID fails closed");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 107, "")),
                   "missing process name fails closed");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 108, "com.example.game:one:two")),
                   "multiple process suffix separators fail closed");

    const auto duplicateTargets = identity::registryFromValues(
            "Adreno 830", "Qualcomm",
            "com.example.game:com.example.game");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             duplicateTargets, 109, "com.example.game")),
                   "duplicate target configuration disables matching");

    const auto wildcardTarget = identity::registryFromValues(
            "Adreno 830", "Qualcomm", "*");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             wildcardTarget, 110, "com.example.game")),
                   "wildcard target configuration cannot broaden scope");

    const auto unsortedTargets = identity::registryFromValues(
            "Adreno 830", "Qualcomm",
            "dev.meomeoplayer.performanceprobe:com.example.game");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             unsortedTargets, 110, "com.example.game")),
                   "unsorted target configuration fails closed");

    const auto wrongScope = identity::registryFromValues(
            "Adreno 830", "Qualcomm", "com.example.game", "wrong-scope");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             wrongScope, 111, "com.example.game")),
                   "unknown identity scope fails closed");

    std::string tooManyTargets = "com.example.a";
    for (int index = 0; index < 32; ++index) {
        tooManyTargets += ":com.example.target" + std::to_string(index + 10);
    }
    const auto overlongTargetCount = identity::registryFromValues(
            "Adreno 830", "Qualcomm", tooManyTargets);
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             overlongTargetCount, 112, "com.example.a")),
                   "target count beyond the native contract fails closed");

    const std::string oversizedPackage = "a." + std::string(254, 'b');
    const auto oversizedTarget = identity::registryFromValues(
            "Adreno 830", "Qualcomm", oversizedPackage);
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             oversizedTarget, 113, oversizedPackage)),
                   "target package beyond 255 bytes fails closed");

    const std::string validWire = "dev.meomeoplayer.rootprobe:root_target";
    auto parsedWire = identity::parseWireProcessName(
            validWire.c_str(), validWire.size() + 1);
    pass &= expect(parsedWire.has_value() && *parsedWire == validWire,
                   "bounded NUL-terminated application metadata parses");

    const std::string systemWire = "system_server";
    auto parsedSystemWire = identity::parseWireProcessName(
            systemWire.c_str(), systemWire.size() + 1);
    pass &= expect(parsedSystemWire.has_value() && *parsedSystemWire == systemWire,
                   "bounded non-package metadata remains available to diagnostics");
    pass &= expect(remainsAutomatic(identity::selectForProcess(
                             registry, 114, systemWire)),
                   "non-package metadata cannot select a package profile");

    std::string embeddedNul = "com.example.game";
    embeddedNul.push_back('\0');
    embeddedNul += "tail";
    pass &= expect(!identity::parseWireProcessName(
                             embeddedNul.data(), embeddedNul.size() + 1)
                       .has_value(),
                   "embedded NUL metadata is rejected");

    std::string missingTerminator = "com.example.game";
    pass &= expect(!identity::parseWireProcessName(
                             missingTerminator.data(), missingTerminator.size())
                       .has_value(),
                   "missing metadata terminator is rejected");

    identity::SelectionLatch automaticFirst;
    const auto& firstAutomatic = automaticFirst.latch(
            registry, 115, "dev.meomeoplayer.home");
    pass &= expect(remainsAutomatic(firstAutomatic),
                   "first unknown connection query remains Automatic");
    const auto& laterTarget = automaticFirst.latch(
            registry, 116, "com.example.game");
    pass &= expect(remainsAutomatic(laterTarget),
                   "latched Automatic connection cannot switch to a later target");

    identity::SelectionLatch latch;
    const auto& first = latch.latch(
            registry, 117, "com.example.game:render");
    const auto firstValues = first;
    pass &= expect(first.renderer == "Adreno (TM) 830",
                   "latch selects first connection identity");
    const auto& later = latch.latch(
            registry, 118, "dev.meomeoplayer.home");
    pass &= expect(later.renderer == "Adreno (TM) 830",
                   "latched identity cannot switch on a later query");
    latch.reset();
    const auto& reset = latch.latch(
            registry, 113, "dev.meomeoplayer.home");
    pass &= expect(reset.renderer.empty() && !reset.rendererEnabled,
                   "connection reset returns to Automatic");

    std::string actualRenderer = "ANGLE Metal";
    identity::apply(identity::Label::Renderer, actualRenderer, firstValues);
    pass &= expect(actualRenderer == "Adreno (TM) 830",
                   "renderer replacement remains at the GL string boundary");
    std::string actualVendor = "Apple";
    identity::apply(identity::Label::Vendor, actualVendor, firstValues);
    pass &= expect(actualVendor == "Qualcomm",
                   "vendor replacement remains at the GL string boundary");

    std::array<char, 64> buffer{};
    const int required = identity::copyForGLQuery(actualRenderer, nullptr, 0);
    pass &= expect(required == -static_cast<int>(actualRenderer.size() + 1),
                   "GL query length contract remains negative-first");
    pass &= expect(identity::copyForGLQuery(
                             actualRenderer, buffer.data(), -required) == -required &&
                   std::string(buffer.data()) == actualRenderer,
                   "GL query response remains NUL terminated");

    std::cout << (pass ? "GPU_IDENTITY_SCOPE_PASS" : "GPU_IDENTITY_SCOPE_FAIL")
              << '\n';
    return pass ? 0 : 1;
}
