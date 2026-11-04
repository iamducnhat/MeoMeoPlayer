// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

#include <cstring>

#include "meomeo_root_protocol.h"

int main() {
    using namespace meomeo::root;
    FrameHeader header = MakeHeader(static_cast<uint8_t>(RequestType::kRun), 17);
    if (!HeaderHasMagic(header)) return 1;
    if (header.type != static_cast<uint8_t>(RequestType::kRun)) return 2;
    if (header.payload_size != 17 || header.reserved != 0) return 3;
    if (sizeof(FrameHeader) != 12) return 4;
    if (kMaxCommandBytes != 64 * 1024 || kMaxFramePayloadBytes != 1024 * 1024) return 5;
    if (static_cast<uint8_t>(RequestType::kConsentPoll) != 4
            || static_cast<uint8_t>(RequestType::kConsentDecision) != 5
            || static_cast<uint8_t>(RequestType::kConsentWait) != 6) return 6;
    if (static_cast<uint8_t>(ResponseType::kConsent) != 5) return 7;
    if (sizeof(ConsentRequest) != 24 || sizeof(ConsentDecisionPayload) != 16) return 8;
    ConsentDecisionPayload decision{};
    decision.request_id = 0x1122334455667788ULL;
    decision.decision = static_cast<uint8_t>(ConsentDecision::kAllowAlways);
    if (decision.request_id != 0x1122334455667788ULL
            || decision.decision != 2 || decision.reserved[0] != 0) return 9;

    header.magic[0] = 'X';
    if (HeaderHasMagic(header)) return 10;
    std::memcpy(header.magic, kMagic.data(), kMagic.size());
    header.version = kProtocolVersion;
    header.reserved = 0;
    if (!HeaderHasMagic(header)) return 11;
    if (!IsRootManagerSecurityLabel("u:r:meomeo_root_app:s0")) return 12;
    if (!IsRootManagerSecurityLabel("u:r:meomeo_root_app:s0:c512,c768")) return 13;
    if (IsRootManagerSecurityLabel("u:r:meomeo_root_app_extra:s0")) return 14;
    if (IsRootManagerSecurityLabel("u:r:prefix_meomeo_root_app:s0")) return 15;
    if (IsRootManagerSecurityLabel("u:r:meomeo_root_app")) return 16;
    if (IsRootManagerSecurityLabel("x:r:meomeo_root_app:s0")) return 17;
    if (IsRootManagerSecurityLabel("u:r:meomeo_root_app:s0\nforged")) return 18;
    if (IsValidConsentRequestId(0)) return 19;
    if (!IsValidConsentRequestId(0x1122334455667788ULL)) return 20;
    return 0;
}
