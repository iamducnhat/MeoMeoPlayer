// Candidate-only contract probe for new0041-guest-gpu-model.
//
// This probe includes the same shared helper used by the candidate's actual
// gfxstream rcGetGLString translation unit.  It does not duplicate the
// validation, selection, or negative-length response algorithm.

#include "gfxstream/host/guest_gpu_identity.h"

#include <array>
#include <iostream>
#include <string>

namespace {

using gfxstream::host::guest_gpu_identity::Label;
using gfxstream::host::guest_gpu_identity::apply;
using gfxstream::host::guest_gpu_identity::copyForGLQuery;
using gfxstream::host::guest_gpu_identity::fromValues;

bool expect(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL " << message << '\n';
        return false;
    }
    return true;
}

std::string selectedRenderer(const std::string& actual, const std::string& candidate) {
    std::string selected = actual;
    const auto overrides = fromValues(candidate, "Qualcomm");
    apply(Label::Renderer, selected, overrides);
    return selected;
}

std::string selectedVendor(const std::string& actual, const std::string& candidate) {
    std::string selected = actual;
    const auto overrides = fromValues("Adreno 850", candidate);
    apply(Label::Vendor, selected, overrides);
    return selected;
}

}  // namespace

int main() {
    bool pass = true;
    const std::string actualRenderer = "Android Emulator OpenGL ES Translator";
    const std::string actualVendor = "Google";

    auto defaults = fromValues("", "");
    std::string defaultRenderer = actualRenderer;
    std::string defaultVendor = actualVendor;
    apply(Label::Renderer, defaultRenderer, defaults);
    apply(Label::Vendor, defaultVendor, defaults);
    pass &= expect(defaultRenderer == actualRenderer && defaultVendor == actualVendor,
                   "empty profile keeps actual labels");

    const std::string customRenderer = "Immortalis-G925 \xC3\x97 Pro";
    const std::string customVendor = "ARM \xE2\x84\xA2";
    pass &= expect(selectedRenderer(actualRenderer, customRenderer) == customRenderer,
                   "valid UTF-8 custom renderer is selected");
    pass &= expect(selectedVendor(actualVendor, customVendor) == customVendor,
                   "valid UTF-8 custom vendor is selected");

    pass &= expect(selectedRenderer(actualRenderer, "bad\nrenderer") == actualRenderer,
                   "ASCII control rejects renderer override");
    pass &= expect(selectedRenderer(actualRenderer, "bad\xC0\xAF") == actualRenderer,
                   "invalid UTF-8 rejects renderer override");
    pass &= expect(selectedRenderer(actualRenderer, "bad\x7Frenderer") == actualRenderer,
                   "DEL rejects renderer override");
    pass &= expect(selectedVendor(actualVendor, "bad\xC2\x80vendor") == actualVendor,
                   "C1 control rejects vendor override");
    pass &= expect(selectedRenderer(actualRenderer, "GPU\xE2\x80\xA8Name") == actualRenderer,
                   "Unicode line separator rejects renderer override");
    pass &= expect(selectedRenderer(actualRenderer, std::string(256, 'r')) == actualRenderer,
                   "renderer byte limit is enforced");
    pass &= expect(selectedVendor(actualVendor, std::string(129, 'v')) == actualVendor,
                   "vendor byte limit is enforced");

    std::array<char, 64> buffer{};
    const int required = copyForGLQuery(customRenderer, nullptr, 0);
    pass &= expect(required == -static_cast<int>(customRenderer.size() + 1),
                   "first query returns negative required length");
    pass &= expect(copyForGLQuery(customRenderer, buffer.data(), -required) == -required,
                   "exact protocol length is accepted");
    pass &= expect(std::string(buffer.data()) == customRenderer &&
                       buffer[customRenderer.size()] == '\0',
                   "result is NUL terminated");
    pass &= expect(copyForGLQuery(customRenderer, buffer.data(), -required - 1) == required,
                   "too-small buffer reports the same negative length");

    std::cout << (pass ? "GPU_MODEL_CONTRACT_PASS" : "GPU_MODEL_CONTRACT_FAIL") << '\n';
    return pass ? 0 : 1;
}
