// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

#include <cstdint>
#include <cstdlib>
#include <array>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "meomeo_root_protocol.h"

namespace {

using meomeo::root::ControlAction;
using meomeo::root::FrameHeader;
using meomeo::root::MakeHeader;
using meomeo::root::ResponseType;
using meomeo::root::RequestType;

constexpr char kSocketPath[] = "/dev/socket/meomeorootd";

ssize_t RetryRead(int fd, void* destination, size_t length) {
    ssize_t count;
    do {
        count = read(fd, destination, length);
    } while (count < 0 && errno == EINTR);
    return count;
}

ssize_t RetryWrite(int fd, const void* source, size_t length) {
    ssize_t count;
    do {
        count = write(fd, source, length);
    } while (count < 0 && errno == EINTR);
    return count;
}

bool ReadExact(int fd, void* destination, size_t length) {
    auto* bytes = static_cast<uint8_t*>(destination);
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = RetryRead(fd, bytes + offset, length - offset);
        if (count <= 0) return false;
        offset += static_cast<size_t>(count);
    }
    return true;
}

bool WriteExact(int fd, const void* source, size_t length) {
    const auto* bytes = static_cast<const uint8_t*>(source);
    size_t offset = 0;
    while (offset < length) {
        ssize_t count = RetryWrite(fd, bytes + offset, length - offset);
        if (count <= 0) return false;
        offset += static_cast<size_t>(count);
    }
    return true;
}

int Connect() {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0) {
        close(fd);
        return -1;
    }
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    if (strlen(kSocketPath) >= sizeof(address.sun_path)) {
        close(fd);
        return -1;
    }
    strcpy(address.sun_path, kSocketPath);
    if (connect(fd, reinterpret_cast<const sockaddr*>(&address), sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

bool SendRequest(int fd, RequestType type, const void* payload, uint32_t payload_size) {
    if (payload_size > meomeo::root::kMaxFramePayloadBytes) return false;
    FrameHeader header = MakeHeader(static_cast<uint8_t>(type), payload_size);
    if (!WriteExact(fd, &header, sizeof(header))) return false;
    return payload_size == 0 || WriteExact(fd, payload, payload_size);
}

bool ReadResponse(int fd, int* exit_code) {
    bool saw_exit = false;
    for (;;) {
        FrameHeader header{};
        if (!ReadExact(fd, &header, sizeof(header))) return false;
        if (!meomeo::root::HeaderHasMagic(header)
                || header.payload_size > meomeo::root::kMaxFramePayloadBytes) {
            return false;
        }
        std::vector<uint8_t> payload(header.payload_size);
        if (header.payload_size > 0 && !ReadExact(fd, payload.data(), payload.size())) return false;
        const auto type = static_cast<ResponseType>(header.type);
        if (type == ResponseType::kOutput) {
            if (!payload.empty()) {
                (void)WriteExact(STDOUT_FILENO, payload.data(), payload.size());
            }
        } else if (type == ResponseType::kStatus) {
            if (!payload.empty()) {
                (void)WriteExact(STDOUT_FILENO, payload.data(), payload.size());
            }
        } else if (type == ResponseType::kError) {
            if (!payload.empty()) {
                (void)WriteExact(STDERR_FILENO, payload.data(), payload.size());
            }
            return false;
        } else if (type == ResponseType::kExit) {
            if (payload.size() != sizeof(int32_t)) return false;
            int32_t result = 125;
            memcpy(&result, payload.data(), sizeof(result));
            *exit_code = result;
            saw_exit = true;
            break;
        }
    }
    return saw_exit;
}

bool ReadConsentPollResponse(int fd) {
    bool saw_consent = false;
    bool saw_exit = false;
    for (;;) {
        FrameHeader header{};
        if (!ReadExact(fd, &header, sizeof(header))) return false;
        if (!meomeo::root::HeaderHasMagic(header)
                || header.payload_size > meomeo::root::kMaxFramePayloadBytes) {
            return false;
        }
        std::vector<uint8_t> payload(header.payload_size);
        if (header.payload_size > 0 && !ReadExact(fd, payload.data(), payload.size())) return false;
        const auto type = static_cast<ResponseType>(header.type);
        if (type == ResponseType::kConsent) {
            if (saw_consent || (payload.size() != 0
                    && payload.size() != sizeof(meomeo::root::ConsentRequest))) {
                return false;
            }
            if (payload.empty()) {
                dprintf(STDOUT_FILENO, "NONE\n");
            } else {
                meomeo::root::ConsentRequest request{};
                memcpy(&request, payload.data(), sizeof(request));
                dprintf(STDOUT_FILENO, "PENDING %llu %u %u\n",
                        static_cast<unsigned long long>(request.request_id),
                        request.uid, request.pid);
            }
            saw_consent = true;
        } else if (type == ResponseType::kError) {
            if (!payload.empty()) (void)WriteExact(STDERR_FILENO, payload.data(), payload.size());
            return false;
        } else if (type == ResponseType::kExit) {
            if (payload.size() != sizeof(int32_t)) return false;
            saw_exit = true;
            break;
        }
    }
    return saw_consent && saw_exit;
}

void Usage(const char* argv0) {
    dprintf(STDERR_FILENO,
            "usage: %s -c COMMAND | --status | --consent-poll | "
            "--consent-wait [REQUEST_ID] | "
            "--rootctl enable|disable|grant UID|revoke UID|status | "
            "--root-consent REQUEST_ID allow-once|allow-always|deny\n",
            argv0);
}

int RunRequest(RequestType type, const void* payload, uint32_t payload_size) {
    int fd = Connect();
    if (fd < 0) {
        dprintf(STDERR_FILENO, "meomeo-su: cannot connect to meomeorootd: %s\n", strerror(errno));
        return 125;
    }
    if (!SendRequest(fd, type, payload, payload_size)) {
        dprintf(STDERR_FILENO, "meomeo-su: cannot send request\n");
        close(fd);
        return 125;
    }
    int exit_code = 125;
    bool ok = ReadResponse(fd, &exit_code);
    close(fd);
    return ok ? exit_code : 125;
}

int RunStatus() {
    return RunRequest(RequestType::kStatus, nullptr, 0);
}

int RunConsentQuery(RequestType request_type, const void* payload = nullptr,
                    uint32_t payload_size = 0) {
    int fd = Connect();
    if (fd < 0) {
        dprintf(STDERR_FILENO, "meomeo-su: cannot connect to meomeorootd: %s\n", strerror(errno));
        return 125;
    }
    if (!SendRequest(fd, request_type, payload, payload_size)) {
        dprintf(STDERR_FILENO, "meomeo-su: cannot send consent query\n");
        close(fd);
        return 125;
    }
    const bool ok = ReadConsentPollResponse(fd);
    close(fd);
    return ok ? 0 : 125;
}

int RunConsentPoll() {
    return RunConsentQuery(RequestType::kConsentPoll);
}

bool ParseRequestId(const char* text, uint64_t* value);

int RunConsentWait(const char* known_request_id_text = nullptr) {
    if (known_request_id_text == nullptr) {
        return RunConsentQuery(RequestType::kConsentWait);
    }
    uint64_t known_request_id = 0;
    if (!ParseRequestId(known_request_id_text, &known_request_id)) {
        dprintf(STDERR_FILENO, "meomeo-su: invalid consent request id\n");
        return 2;
    }
    return RunConsentQuery(RequestType::kConsentWait, &known_request_id,
                           sizeof(known_request_id));
}

bool ParseRequestId(const char* text, uint64_t* value) {
    if (text == nullptr || *text == '\0') return false;
    char* end = nullptr;
    errno = 0;
    const unsigned long long parsed = strtoull(text, &end, 10);
    if (errno != 0 || end == text || *end != '\0' || parsed == 0) return false;
    *value = static_cast<uint64_t>(parsed);
    return true;
}

int RunConsentDecision(const char* request_id_text, const char* decision_text) {
    uint64_t request_id = 0;
    if (!ParseRequestId(request_id_text, &request_id)) {
        dprintf(STDERR_FILENO, "meomeo-rootctl: invalid consent request id\n");
        return 2;
    }
    meomeo::root::ConsentDecision decision;
    if (strcmp(decision_text, "deny") == 0) {
        decision = meomeo::root::ConsentDecision::kDeny;
    } else if (strcmp(decision_text, "allow-once") == 0) {
        decision = meomeo::root::ConsentDecision::kAllowOnce;
    } else if (strcmp(decision_text, "allow-always") == 0) {
        decision = meomeo::root::ConsentDecision::kAllowAlways;
    } else {
        dprintf(STDERR_FILENO, "meomeo-rootctl: unknown consent decision: %s\n", decision_text);
        return 2;
    }
    meomeo::root::ConsentDecisionPayload payload{};
    payload.request_id = request_id;
    payload.decision = static_cast<uint8_t>(decision);
    return RunRequest(RequestType::kConsentDecision, &payload, sizeof(payload));
}

int RunControl(const char* action, const char* uid_text = nullptr) {
    ControlAction control_action;
    if (strcmp(action, "enable") == 0) {
        control_action = ControlAction::kEnable;
    } else if (strcmp(action, "disable") == 0) {
        control_action = ControlAction::kDisable;
    } else if (strcmp(action, "status") == 0) {
        control_action = ControlAction::kStatus;
    } else if (strcmp(action, "grant") == 0) {
        control_action = ControlAction::kGrantUid;
    } else if (strcmp(action, "revoke") == 0) {
        control_action = ControlAction::kRevokeUid;
    } else {
        dprintf(STDERR_FILENO, "meomeo-su: unknown root control action: %s\n", action);
        return 2;
    }
    const uint8_t value = static_cast<uint8_t>(control_action);
    if (control_action != ControlAction::kGrantUid && control_action != ControlAction::kRevokeUid) {
        return RunRequest(RequestType::kControl, &value, sizeof(value));
    }
    if (uid_text == nullptr || *uid_text == '\0') {
        dprintf(STDERR_FILENO, "meomeo-rootctl: %s needs a numeric UID\n", action);
        return 2;
    }
    char* end = nullptr;
    errno = 0;
    unsigned long parsed = strtoul(uid_text, &end, 10);
    if (errno != 0 || end == uid_text || *end != '\0' || parsed > UINT32_MAX) {
        dprintf(STDERR_FILENO, "meomeo-rootctl: invalid UID: %s\n", uid_text);
        return 2;
    }
    std::array<uint8_t, sizeof(uint8_t) + sizeof(uint32_t)> request{};
    request[0] = value;
    const uint32_t uid = static_cast<uint32_t>(parsed);
    memcpy(request.data() + sizeof(uint8_t), &uid, sizeof(uid));
    return RunRequest(RequestType::kControl, &request, sizeof(request));
}

}  // namespace

int main(int argc, char** argv) {
    const char* executable = strrchr(argv[0], '/');
    executable = executable == nullptr ? argv[0] : executable + 1;
    if (strcmp(executable, "meomeo-rootctl") == 0) {
        if (argc == 2) return RunControl(argv[1]);
        if (argc == 3 && (strcmp(argv[1], "grant") == 0 || strcmp(argv[1], "revoke") == 0)) {
            return RunControl(argv[1], argv[2]);
        }
        Usage(argv[0]);
        return 2;
    }
    if (argc == 2 && strcmp(argv[1], "--status") == 0) return RunStatus();
    if (argc == 2 && strcmp(argv[1], "--consent-poll") == 0) return RunConsentPoll();
    if (argc == 2 && strcmp(argv[1], "--consent-wait") == 0) return RunConsentWait();
    if (argc == 3 && strcmp(argv[1], "--consent-wait") == 0) {
        return RunConsentWait(argv[2]);
    }
    if (argc == 4 && strcmp(argv[1], "--root-consent") == 0) {
        return RunConsentDecision(argv[2], argv[3]);
    }
    if (argc == 3 && strcmp(argv[1], "--rootctl") == 0) return RunControl(argv[2]);
    if (argc == 4 && strcmp(argv[1], "--rootctl") == 0
            && (strcmp(argv[2], "grant") == 0 || strcmp(argv[2], "revoke") == 0)) {
        return RunControl(argv[2], argv[3]);
    }
    if (argc == 3 && strcmp(argv[1], "-c") == 0) {
        const size_t length = strlen(argv[2]);
        if (length == 0 || length > meomeo::root::kMaxCommandBytes) {
            dprintf(STDERR_FILENO, "meomeo-su: command is empty or too large\n");
            return 2;
        }
        return RunRequest(RequestType::kRun, argv[2], static_cast<uint32_t>(length));
    }
    // Android tools commonly pass `su -c command`; support the long spelling
    // as well while refusing an interactive shell because this protocol is
    // intentionally output-only and cannot safely fake a TTY.
    if (argc == 2 && strncmp(argv[1], "-c", 2) == 0 && argv[1][2] != '\0') {
        const char* command = argv[1] + 2;
        const size_t length = strlen(command);
        if (length == 0 || length > meomeo::root::kMaxCommandBytes) return 2;
        return RunRequest(RequestType::kRun, command, static_cast<uint32_t>(length));
    }
    Usage(argv[0]);
    return 2;
}
