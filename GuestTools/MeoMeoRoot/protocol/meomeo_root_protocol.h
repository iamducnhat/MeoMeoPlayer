// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

#pragma once

#include <stdint.h>

#include <array>
#include <string_view>

namespace meomeo::root {

constexpr uint8_t kProtocolVersion = 1;
constexpr uint32_t kMaxCommandBytes = 64 * 1024;
constexpr uint32_t kMaxControlPayloadBytes = 64;
constexpr uint32_t kMaxFramePayloadBytes = 1024 * 1024;

constexpr std::array<char, 4> kMagic = {'M', 'M', 'R', 'P'};

enum class RequestType : uint8_t {
    kRun = 1,
    kControl = 2,
    kStatus = 3,
    // The manager polls this one-shot queue and submits a decision through
    // the same daemon socket. Both operations are manager-only at runtime;
    // the daemon authenticates the peer with SO_PEERCRED and SO_PEERSEC.
    kConsentPoll = 4,
    kConsentDecision = 5,
    // The manager keeps one authenticated socket open while waiting for a
    // consent state transition. An optional uint64 request ID payload tells
    // the daemon which already-announced request to wait past; this prevents
    // the manager from rediscovering the same pending request in a hot loop.
    // The daemon wakes it when a request is published, decided, cleared, or
    // when the bounded wait expires, avoiding a ProcessBuilder poll loop.
    kConsentWait = 6,
};

enum class ControlAction : uint8_t {
    kEnable = 1,
    kDisable = 2,
    kStatus = 3,
    kGrantUid = 4,
    kRevokeUid = 5,
};

enum class ResponseType : uint8_t {
    kOutput = 1,
    kExit = 2,
    kStatus = 3,
    kError = 4,
    kConsent = 5,
};

enum class ConsentDecision : uint8_t {
    kDeny = 0,
    kAllowOnce = 1,
    kAllowAlways = 2,
};

// Consent payloads are deliberately fixed-width and contain no command text.
// The manager resolves uid to the currently installed package label itself.
// This keeps a potentially sensitive shell command out of the UI transport.
#pragma pack(push, 1)
struct ConsentRequest {
    uint64_t request_id;
    uint32_t uid;
    uint32_t pid;
    uint64_t created_monotonic_ms;
};

struct ConsentDecisionPayload {
    uint64_t request_id;
    uint8_t decision;
    uint8_t reserved[7];
};
#pragma pack(pop)

static_assert(sizeof(ConsentRequest) == 24, "consent request ABI must remain stable");
static_assert(sizeof(ConsentDecisionPayload) == 16,
              "consent decision ABI must remain stable");

// SO_PEERSEC returns a full SELinux context. The MLS range may contain
// additional colon-separated category fields (for example,
// u:r:meomeo_root_app:s0:c512,c768), so authenticate the fixed user/role/type
// fields and require a non-empty range without comparing the whole string.
// In particular, a prefix or substring match would let a future similarly
// named domain inherit manager privileges.
inline bool IsRootManagerSecurityLabel(std::string_view label) {
    const size_t user_end = label.find(':');
    if (user_end != 1 || label[0] != 'u') return false;
    const size_t role_end = label.find(':', user_end + 1);
    if (role_end != 3 || label.substr(user_end + 1, role_end - user_end - 1) != "r") {
        return false;
    }
    const size_t type_end = label.find(':', role_end + 1);
    if (type_end == std::string_view::npos
            || label.substr(role_end + 1, type_end - role_end - 1)
                    != "meomeo_root_app") {
        return false;
    }
    const std::string_view range = label.substr(type_end + 1);
    if (range.empty()) return false;
    for (const char character : range) {
        if (character == '\0' || character == '\n' || character == '\r') return false;
    }
    return true;
}

inline bool IsValidConsentRequestId(uint64_t request_id) {
    return request_id != 0;
}

// All integer fields are little-endian. The fixed header keeps the daemon and
// client independent from C++ struct packing and makes the socket protocol
// straightforward to exercise with an AOSP host test.
struct FrameHeader {
    char magic[4];
    uint8_t version;
    uint8_t type;
    uint16_t reserved;
    uint32_t payload_size;
};

static_assert(sizeof(FrameHeader) == 12, "protocol header must remain 12 bytes");

inline bool HeaderHasMagic(const FrameHeader& header) {
    return header.magic[0] == kMagic[0] && header.magic[1] == kMagic[1]
            && header.magic[2] == kMagic[2] && header.magic[3] == kMagic[3]
            && header.version == kProtocolVersion && header.reserved == 0;
}

inline FrameHeader MakeHeader(uint8_t type, uint32_t payload_size) {
    FrameHeader header = {{kMagic[0], kMagic[1], kMagic[2], kMagic[3]},
                          kProtocolVersion, type, 0, payload_size};
    return header;
}

}  // namespace meomeo::root
