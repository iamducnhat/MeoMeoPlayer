// Copyright (C) 2026 MeoMeoPlayer contributors
// SPDX-License-Identifier: Apache-2.0

#include <android-base/logging.h>
#include <android-base/properties.h>
#include <cutils/sockets.h>

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <poll.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/system_properties.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "meomeo_root_protocol.h"

namespace {

using meomeo::root::ControlAction;
using meomeo::root::FrameHeader;
using meomeo::root::MakeHeader;
using meomeo::root::RequestType;
using meomeo::root::ResponseType;

constexpr char kRootEnabledProperty[] = "persist.meomeo.root.enabled";
constexpr char kRootUidsProperty[] = "persist.meomeo.root.uids";
constexpr char kUidGrantLockPath[] = "/data/misc/meomeorootd/uid_grants.lock";
constexpr char kConsentLockPath[] = "/data/misc/meomeorootd/consent.lock";
constexpr char kConsentPendingPath[] = "/data/misc/meomeorootd/consent.pending";
constexpr char kConsentDecisionPath[] = "/data/misc/meomeorootd/consent.decision";
constexpr char kRootSocketName[] = "meomeorootd";
constexpr char kRootShellPath[] = "/system/bin/meomeo-root-shell";
constexpr size_t kIoBufferBytes = 32 * 1024;
constexpr size_t kMaxAuditLabelBytes = 256;
constexpr int kClientReadTimeoutSeconds = 30;
constexpr int kClientWriteTimeoutSeconds = 1;
constexpr int kCommandTimeoutSeconds = 10 * 60;
constexpr int kConsentTimeoutSeconds = 45;
constexpr int kConsentWaitTimeoutSeconds = 45;
constexpr int kMaxConnectionWorkers = 32;

// The daemon is fork-per-connection. A non-blocking wake pipe inherited by
// every worker lets a manager's one long-poll connection sleep until consent
// state changes, without asking Java to fork `su` every few hundred
// milliseconds. A full pipe is harmless: the waiter always rechecks the
// root-owned state file before sleeping again.
int g_consent_wake_read_fd = -1;
int g_consent_wake_write_fd = -1;

void WakeConsentWaiters();

struct Peer {
    uid_t uid = static_cast<uid_t>(-1);
    gid_t gid = static_cast<gid_t>(-1);
    pid_t pid = -1;
    std::string security_label;
};

uint64_t MonotonicMillis() {
    timespec time{};
    if (clock_gettime(CLOCK_MONOTONIC, &time) != 0) return 0;
    return static_cast<uint64_t>(time.tv_sec) * 1000ULL
            + static_cast<uint64_t>(time.tv_nsec) / 1000000ULL;
}

bool ReadExact(int fd, void* destination, size_t length) {
    auto* bytes = static_cast<uint8_t*>(destination);
    size_t offset = 0;
    const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::seconds(kClientReadTimeoutSeconds);
    while (offset < length) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) return false;
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - now);
        pollfd descriptor{fd, POLLIN | POLLHUP, 0};
        const int poll_timeout = static_cast<int>(std::min<int64_t>(
                remaining_ms.count(), 1000));
        const int ready = TEMP_FAILURE_RETRY(poll(&descriptor, 1, poll_timeout));
        if (ready <= 0) return false;
        ssize_t count = TEMP_FAILURE_RETRY(read(fd, bytes + offset, length - offset));
        if (count <= 0) return false;
        offset += static_cast<size_t>(count);
    }
    return true;
}

bool WriteExact(int fd, const void* source, size_t length) {
    const auto* bytes = static_cast<const uint8_t*>(source);
    size_t offset = 0;
    const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::seconds(kClientWriteTimeoutSeconds);
    while (offset < length) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) return false;
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - now);
        pollfd descriptor{fd, POLLOUT | POLLHUP, 0};
        const int poll_timeout = static_cast<int>(std::min<int64_t>(
                remaining_ms.count(), 250));
        const int ready = TEMP_FAILURE_RETRY(poll(&descriptor, 1, poll_timeout));
        if (ready <= 0) return false;
        ssize_t count = TEMP_FAILURE_RETRY(write(fd, bytes + offset, length - offset));
        if (count > 0) {
            offset += static_cast<size_t>(count);
            continue;
        }
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            continue;
        }
        return false;
    }
    return true;
}

// Consent state is kept in a root-owned directory because connection workers
// are forked processes. The manager never opens these files directly; it asks
// the daemon to read or update them after the daemon authenticates its UID and
// SELinux domain. Atomic rename prevents a poller from observing a partial
// record if a worker is killed during publication.
bool ReadFileExact(const char* path, void* destination, size_t length) {
    // State files are root-owned and never expected to be symlinks. Refuse
    // them explicitly so a damaged/modified data directory cannot redirect a
    // daemon read outside the consent state directory.
    const int fd = TEMP_FAILURE_RETRY(open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW));
    if (fd < 0) return false;
    auto* bytes = static_cast<uint8_t*>(destination);
    size_t offset = 0;
    while (offset < length) {
        const ssize_t count = TEMP_FAILURE_RETRY(read(fd, bytes + offset, length - offset));
        if (count <= 0) {
            close(fd);
            return false;
        }
        offset += static_cast<size_t>(count);
    }
    uint8_t extra = 0;
    const ssize_t trailing = TEMP_FAILURE_RETRY(read(fd, &extra, sizeof(extra)));
    close(fd);
    return trailing == 0;
}

bool WriteFileAtomically(const char* path, const void* source, size_t length) {
    std::string temporary = std::string(path) + ".tmp." + std::to_string(getpid());
    const int fd = TEMP_FAILURE_RETRY(
            open(temporary.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600));
    if (fd < 0) return false;
    bool success = WriteExact(fd, source, length);
    if (success && fsync(fd) != 0) success = false;
    if (close(fd) != 0) success = false;
    if (!success || rename(temporary.c_str(), path) != 0) {
        (void)unlink(temporary.c_str());
        return false;
    }
    return true;
}

int OpenConsentLock() {
    return TEMP_FAILURE_RETRY(
            open(kConsentLockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600));
}

bool LockConsentState(int* lock_fd) {
    *lock_fd = OpenConsentLock();
    if (*lock_fd < 0) return false;
    while (flock(*lock_fd, LOCK_EX) != 0) {
        if (errno == EINTR) continue;
        close(*lock_fd);
        *lock_fd = -1;
        return false;
    }
    return true;
}

void UnlockConsentState(int lock_fd) {
    if (lock_fd < 0) return;
    (void)flock(lock_fd, LOCK_UN);
    close(lock_fd);
}

bool ReadPendingConsent(meomeo::root::ConsentRequest* request) {
    return ReadFileExact(kConsentPendingPath, request, sizeof(*request));
}

bool ReadConsentDecision(meomeo::root::ConsentDecisionPayload* decision) {
    return ReadFileExact(kConsentDecisionPath, decision, sizeof(*decision));
}

bool ConsentRequestMatches(uint64_t request_id, const meomeo::root::ConsentRequest& request) {
    return meomeo::root::IsValidConsentRequestId(request_id)
            && request.request_id == request_id;
}

void ClearConsentStateIfMatches(uint64_t request_id) {
    int lock_fd = -1;
    if (!LockConsentState(&lock_fd)) return;
    bool cleared = false;
    meomeo::root::ConsentRequest request{};
    if (ReadPendingConsent(&request) && ConsentRequestMatches(request_id, request)) {
        cleared = unlink(kConsentPendingPath) == 0;
        (void)unlink(kConsentDecisionPath);
    }
    UnlockConsentState(lock_fd);
    if (cleared) WakeConsentWaiters();
}

bool NewConsentRequestId(uint64_t* value) {
    if (value == nullptr) return false;
    *value = 0;
    const int fd = TEMP_FAILURE_RETRY(open("/dev/urandom", O_RDONLY | O_CLOEXEC));
    if (fd < 0) return false;
    const ssize_t count = TEMP_FAILURE_RETRY(read(fd, value, sizeof(*value)));
    close(fd);
    // A predictable fallback would let a caller guess another request ID and
    // submit a decision. Fail closed if the kernel CSPRNG is unavailable or
    // returns the reserved zero value.
    return count == static_cast<ssize_t>(sizeof(*value))
            && meomeo::root::IsValidConsentRequestId(*value);
}

bool ProcessIsAlive(pid_t pid) {
    if (pid <= 0) return false;
    if (kill(pid, 0) == 0) return true;
    return errno == EPERM;
}

bool ClientConnectionIsLive(int fd, const Peer& peer) {
    if (!ProcessIsAlive(peer.pid)) return false;
    pollfd descriptor{fd, POLLIN | POLLHUP | POLLERR | POLLNVAL, 0};
    int ready;
    do {
        ready = poll(&descriptor, 1, 0);
    } while (ready < 0 && errno == EINTR);
    if (ready < 0) return false;
    return ready == 0
            || (descriptor.revents & (POLLHUP | POLLERR | POLLNVAL)) == 0;
}

void WakeConsentWaiters() {
    if (g_consent_wake_write_fd < 0) return;
    const uint8_t signal = 1;
    const ssize_t result = TEMP_FAILURE_RETRY(
            write(g_consent_wake_write_fd, &signal, sizeof(signal)));
    if (result < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
        LOG(WARNING) << "cannot wake root consent waiter: " << strerror(errno);
    }
}

void DrainConsentWakePipe() {
    if (g_consent_wake_read_fd < 0) return;
    std::array<uint8_t, 64> buffer{};
    for (;;) {
        const ssize_t result = TEMP_FAILURE_RETRY(
                read(g_consent_wake_read_fd, buffer.data(), buffer.size()));
        if (result > 0) continue;
        if (result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            if (errno == EINTR) continue;
            return;
        }
        return;
    }
}

bool PublishConsentRequest(const Peer& peer, meomeo::root::ConsentRequest* request,
                           std::string* error) {
    int lock_fd = -1;
    if (!LockConsentState(&lock_fd)) {
        *error = "cannot lock root consent state\n";
        return false;
    }
    meomeo::root::ConsentRequest existing{};
    if (ReadPendingConsent(&existing)) {
        const uint64_t now = MonotonicMillis();
        const bool fresh = now >= existing.created_monotonic_ms
                && now - existing.created_monotonic_ms
                        < static_cast<uint64_t>(kConsentTimeoutSeconds) * 1000ULL;
        if (fresh && ProcessIsAlive(static_cast<pid_t>(existing.pid))) {
            *error = "another root request is already waiting for approval\n";
            UnlockConsentState(lock_fd);
            return false;
        }
        (void)unlink(kConsentPendingPath);
        (void)unlink(kConsentDecisionPath);
    }
    if (!NewConsentRequestId(&request->request_id)) {
        *error = "cannot allocate a secure root request ID\n";
        UnlockConsentState(lock_fd);
        return false;
    }
    request->uid = static_cast<uint32_t>(peer.uid);
    request->pid = static_cast<uint32_t>(peer.pid);
    request->created_monotonic_ms = MonotonicMillis();
    const bool success = WriteFileAtomically(kConsentPendingPath, request, sizeof(*request));
    UnlockConsentState(lock_fd);
    if (success) WakeConsentWaiters();
    if (!success) *error = "cannot publish root consent request\n";
    return success;
}

bool PendingConsentIsLive(meomeo::root::ConsentRequest* request) {
    if (!ReadPendingConsent(request)) return false;
    const uint64_t now = MonotonicMillis();
    if (now < request->created_monotonic_ms
            || now - request->created_monotonic_ms
                    >= static_cast<uint64_t>(kConsentTimeoutSeconds) * 1000ULL
            || !ProcessIsAlive(static_cast<pid_t>(request->pid))) {
        ClearConsentStateIfMatches(request->request_id);
        return false;
    }
    return true;
}

// Wait for a manager request or a transition away from its known request
// without making the manager repeatedly create a short-lived `su` process.
// The wake pipe is an optimization only; every loop re-reads the root-owned
// pending record, and the bounded deadline guarantees that a lost wake or
// daemon restart cannot hold the manager forever.
bool WaitForConsentAvailability(int client_fd, const Peer& peer, uint64_t known_request_id,
                                meomeo::root::ConsentRequest* request,
                                std::string* error) {
    const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::seconds(kConsentWaitTimeoutSeconds);
    DrainConsentWakePipe();
    for (;;) {
        if (!ClientConnectionIsLive(client_fd, peer)) {
            *error = "the MeoMeoRoot manager disconnected while waiting for root requests\n";
            return false;
        }
        const bool has_live_request = PendingConsentIsLive(request);
        if (has_live_request && (known_request_id == 0
                || request->request_id != known_request_id)) {
            return true;
        }
        if (!has_live_request && known_request_id != 0) {
            // The request previously shown by the manager was completed,
            // denied, timed out, or disconnected. Return NONE immediately so
            // the service can start waiting for the next request.
            error->clear();
            return false;
        }

        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            // An empty error marks the normal long-poll expiry. The handler
            // re-reads the state and returns either the still-live request or
            // an explicit NONE response, so the Java service can reopen one
            // bounded wait without treating it as a failure.
            error->clear();
            return false;
        }
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - now);
        pollfd descriptors[2] = {};
        descriptors[0] = {client_fd, POLLIN | POLLHUP | POLLERR | POLLNVAL, 0};
        nfds_t descriptor_count = 1;
        if (g_consent_wake_read_fd >= 0) {
            descriptors[1] = {g_consent_wake_read_fd, POLLIN | POLLHUP | POLLERR, 0};
            descriptor_count = 2;
        }
        const int poll_timeout = static_cast<int>(std::min<int64_t>(
                remaining_ms.count(), 1000));
        const int ready = TEMP_FAILURE_RETRY(
                poll(descriptors, descriptor_count, poll_timeout));
        if (ready < 0) {
            *error = "root consent wait failed\n";
            return false;
        }
        if (descriptors[0].revents & (POLLHUP | POLLERR | POLLNVAL)) {
            *error = "the MeoMeoRoot manager disconnected while waiting for root requests\n";
            return false;
        }
        if (descriptor_count == 2
                && (descriptors[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            DrainConsentWakePipe();
        }
    }
}

bool SubmitConsentDecision(const meomeo::root::ConsentDecisionPayload& decision) {
    if (decision.request_id == 0
            || (decision.decision != static_cast<uint8_t>(meomeo::root::ConsentDecision::kDeny)
                && decision.decision != static_cast<uint8_t>(meomeo::root::ConsentDecision::kAllowOnce)
                && decision.decision != static_cast<uint8_t>(meomeo::root::ConsentDecision::kAllowAlways))) {
        return false;
    }
    for (uint8_t byte : decision.reserved) {
        if (byte != 0) return false;
    }
    int lock_fd = -1;
    if (!LockConsentState(&lock_fd)) return false;
    meomeo::root::ConsentRequest request{};
    const bool valid = ReadPendingConsent(&request)
            && ConsentRequestMatches(decision.request_id, request)
            && ProcessIsAlive(static_cast<pid_t>(request.pid));
    bool success = false;
    if (valid) {
        // A single decision file is enough because the pending queue is
        // deliberately limited to one request. O_EXCL is not used here: the
        // manager may repeat a decision after a transient socket failure, and
        // replacing the same request's decision is deterministic.
        (void)unlink(kConsentDecisionPath);
        success = WriteFileAtomically(kConsentDecisionPath, &decision, sizeof(decision));
    }
    UnlockConsentState(lock_fd);
    if (success) WakeConsentWaiters();
    return success;
}

void RejectPendingConsent() {
    int lock_fd = -1;
    if (!LockConsentState(&lock_fd)) return;
    bool changed = false;
    meomeo::root::ConsentRequest request{};
    if (ReadPendingConsent(&request)) {
        meomeo::root::ConsentDecisionPayload decision{};
        decision.request_id = request.request_id;
        decision.decision = static_cast<uint8_t>(meomeo::root::ConsentDecision::kDeny);
        (void)unlink(kConsentDecisionPath);
        changed = WriteFileAtomically(kConsentDecisionPath, &decision, sizeof(decision));
    }
    UnlockConsentState(lock_fd);
    if (changed) WakeConsentWaiters();
}

bool WaitForConsent(int client_fd, const Peer& peer,
                    const meomeo::root::ConsentRequest& request,
                    meomeo::root::ConsentDecision* decision,
                    std::string* error) {
    const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::seconds(kConsentTimeoutSeconds);
    for (;;) {
        // Check the requesting socket before looking at a decision. This
        // ordering matters when an app exits at the same moment the manager
        // presses Allow: a disconnected client must never turn into an
        // allow-always UID grant.
        if (!ClientConnectionIsLive(client_fd, peer)) {
            *error = "the requesting app disconnected before root access was decided\n";
            ClearConsentStateIfMatches(request.request_id);
            return false;
        }
        meomeo::root::ConsentDecisionPayload response{};
        if (ReadConsentDecision(&response)
                && response.request_id == request.request_id
                && response.decision <= static_cast<uint8_t>(
                        meomeo::root::ConsentDecision::kAllowAlways)
                && std::all_of(std::begin(response.reserved), std::end(response.reserved),
                               [](uint8_t byte) { return byte == 0; })) {
            // Recheck after reading the atomically published decision to
            // close the common HUP/decision race from the other direction.
            if (!ClientConnectionIsLive(client_fd, peer)) {
                *error = "the requesting app disconnected before root access was decided\n";
                ClearConsentStateIfMatches(request.request_id);
                return false;
            }
            *decision = static_cast<meomeo::root::ConsentDecision>(response.decision);
            ClearConsentStateIfMatches(request.request_id);
            return true;
        }
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            *error = "root access request timed out without a decision\n";
            ClearConsentStateIfMatches(request.request_id);
            return false;
        }
        pollfd descriptor{client_fd, POLLIN | POLLHUP | POLLERR | POLLNVAL, 0};
        const int ready = TEMP_FAILURE_RETRY(poll(&descriptor, 1, 100));
        if (ready > 0 && (descriptor.revents & (POLLHUP | POLLERR | POLLNVAL))) {
            *error = "the requesting app disconnected before root access was decided\n";
            ClearConsentStateIfMatches(request.request_id);
            return false;
        }
    }
}

bool ReadFrame(int fd, FrameHeader* header, std::vector<uint8_t>* payload) {
    if (!ReadExact(fd, header, sizeof(*header))) return false;
    if (!meomeo::root::HeaderHasMagic(*header)) return false;
    if (header->payload_size > meomeo::root::kMaxFramePayloadBytes) return false;
    payload->assign(header->payload_size, 0);
    if (header->payload_size == 0) return true;
    return ReadExact(fd, payload->data(), payload->size());
}

bool SendFrame(int fd, ResponseType type, const void* payload, uint32_t payload_size) {
    if (payload_size > meomeo::root::kMaxFramePayloadBytes) return false;
    FrameHeader header = MakeHeader(static_cast<uint8_t>(type), payload_size);
    if (!WriteExact(fd, &header, sizeof(header))) return false;
    return payload_size == 0 || WriteExact(fd, payload, payload_size);
}

bool SendText(int fd, ResponseType type, const std::string& text) {
    return SendFrame(fd, type, text.data(), static_cast<uint32_t>(text.size()));
}

bool SendExit(int fd, int status) {
    int32_t result = status;
    return SendFrame(fd, ResponseType::kExit, &result, sizeof(result));
}

bool ReadPeer(int fd, Peer* peer) {
    ucred credentials{};
    socklen_t credentials_length = sizeof(credentials);
    if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &credentials_length) != 0
            || credentials_length != sizeof(credentials)) {
        return false;
    }
    peer->uid = credentials.uid;
    peer->gid = credentials.gid;
    peer->pid = credentials.pid;

#if defined(SO_PEERSEC)
    std::array<char, kMaxAuditLabelBytes> label{};
    socklen_t label_length = static_cast<socklen_t>(label.size());
    if (getsockopt(fd, SOL_SOCKET, SO_PEERSEC, label.data(), &label_length) == 0
            && label_length > 0) {
        if (label_length > label.size()) label_length = static_cast<socklen_t>(label.size());
        peer->security_label.assign(label.data(), strnlen(label.data(), label_length));
    }
#endif
    return true;
}

bool RootIsEnabled() {
    return android::base::GetBoolProperty(kRootEnabledProperty, false);
}

bool IsRootManager(const Peer& peer);

std::vector<uid_t> GrantedUids() {
    std::vector<uid_t> result;
    const std::string value = android::base::GetProperty(kRootUidsProperty, "");
    size_t start = 0;
    while (start < value.size()) {
        size_t end = value.find(',', start);
        if (end == std::string::npos) end = value.size();
        const std::string token = value.substr(start, end - start);
        if (!token.empty()) {
            char* parsed_end = nullptr;
            errno = 0;
            unsigned long parsed = strtoul(token.c_str(), &parsed_end, 10);
            if (errno == 0 && parsed_end != token.c_str() && *parsed_end == '\0'
                    && parsed <= static_cast<unsigned long>(INT32_MAX)) {
                result.push_back(static_cast<uid_t>(parsed));
            }
        }
        start = end + 1;
    }
    std::sort(result.begin(), result.end());
    result.erase(std::unique(result.begin(), result.end()), result.end());
    return result;
}

bool CallerMayRunRoot(const Peer& peer) {
    if (peer.uid == 0 || peer.uid == 1000 || IsRootManager(peer)) return true;
    const std::vector<uid_t> granted = GrantedUids();
    return std::find(granted.begin(), granted.end(), peer.uid) != granted.end();
}

std::string UidListValue(const std::vector<uid_t>& uids) {
    std::string value;
    for (uid_t uid : uids) {
        const std::string token = std::to_string(static_cast<unsigned int>(uid));
        if (!value.empty()) value.push_back(',');
        value += token;
    }
    return value;
}

bool UpdateUidGrant(uid_t uid, bool grant) {
    // Connection workers are forked processes. The property service gives us
    // an atomic set operation, but the read-modify-write sequence would still
    // lose a concurrent grant/revoke without an interprocess lock. Each
    // worker opens the same dedicated data-file independently so flock() is a
    // real process-level exclusion rather than a copied pthread mutex.
    const int lock_fd = TEMP_FAILURE_RETRY(
            open(kUidGrantLockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600));
    if (lock_fd < 0) {
        LOG(ERROR) << "cannot open UID grant lock " << kUidGrantLockPath << ": "
                   << strerror(errno);
        return false;
    }
    while (flock(lock_fd, LOCK_EX) != 0) {
        if (errno == EINTR) continue;
        LOG(ERROR) << "cannot lock UID grant state: " << strerror(errno);
        close(lock_fd);
        return false;
    }

    std::vector<uid_t> uids = GrantedUids();
    const auto found = std::find(uids.begin(), uids.end(), uid);
    if (grant) {
        if (found == uids.end()) uids.push_back(uid);
    } else if (found != uids.end()) {
        uids.erase(found);
    }
    std::sort(uids.begin(), uids.end());
    const std::string value = UidListValue(uids);
    bool success = value.size() < PROP_VALUE_MAX
            && android::base::SetProperty(kRootUidsProperty, value);
    if (flock(lock_fd, LOCK_UN) != 0) {
        LOG(ERROR) << "cannot unlock UID grant state: " << strerror(errno);
        success = false;
    }
    close(lock_fd);
    return success;
}

std::string StatusJson() {
    const std::vector<uid_t> uids = GrantedUids();
    std::string json = std::string("{\"daemon\":\"meomeorootd\",\"enabled\":")
            + (RootIsEnabled() ? "true" : "false")
            + ",\"root_only\":true,\"root_visible\":true,\"granted_uids\":[";
    for (size_t index = 0; index < uids.size(); ++index) {
        if (index > 0) json.push_back(',');
        json += std::to_string(static_cast<unsigned int>(uids[index]));
    }
    json += "]}\n";
    return json;
}

bool IsRootManager(const Peer& peer) {
    // UID 1000 is the trusted Android system identity. The product manager is
    // intentionally installed without a shared UID, so its SELinux type is
    // the primary package boundary. The protocol helper validates the fixed
    // u:r:<type> fields while preserving any MLS range suffix; it does not
    // use a substring or prefix match.
    return peer.uid == 0 || peer.uid == 1000
            || meomeo::root::IsRootManagerSecurityLabel(peer.security_label);
}

bool HandleConsentWait(int fd, const Peer& peer, const std::vector<uint8_t>& payload) {
    if (!IsRootManager(peer)) {
        (void)SendText(fd, ResponseType::kError,
                       "root consent waiting requires the MeoMeoRoot manager\n");
        return false;
    }
    if (payload.size() != 0 && payload.size() != sizeof(uint64_t)) {
        (void)SendText(fd, ResponseType::kError, "invalid root consent wait request\n");
        return false;
    }
    uint64_t known_request_id = 0;
    if (payload.size() == sizeof(known_request_id)) {
        memcpy(&known_request_id, payload.data(), sizeof(known_request_id));
    }
    meomeo::root::ConsentRequest request{};
    std::string error;
    if (!WaitForConsentAvailability(fd, peer, known_request_id, &request, &error)) {
        if (!error.empty()) {
            (void)SendText(fd, ResponseType::kError, error);
            return false;
        }
        // Normal bounded expiry: preserve a still-live request in the
        // response. This matters when the manager's 45-second wait expires a
        // few milliseconds before the requester's own 45-second deadline;
        // returning NONE would make the service rediscover the same request
        // immediately. A known request is returned only as a keep-alive; the
        // service compares the ID and does not reopen the dialog.
        if (PendingConsentIsLive(&request)) {
            if (!SendFrame(fd, ResponseType::kConsent, &request, sizeof(request))) {
                return false;
            }
        } else if (!SendFrame(fd, ResponseType::kConsent, nullptr, 0)) {
            return false;
        }
        return SendExit(fd, 0);
    }
    if (!SendFrame(fd, ResponseType::kConsent, &request, sizeof(request))) return false;
    return SendExit(fd, 0);
}

bool HandleConsentPoll(int fd, const Peer& peer) {
    if (!IsRootManager(peer)) {
        (void)SendText(fd, ResponseType::kError,
                       "root consent polling requires the MeoMeoRoot manager\n");
        return false;
    }
    meomeo::root::ConsentRequest request{};
    if (PendingConsentIsLive(&request)) {
        if (!SendFrame(fd, ResponseType::kConsent, &request, sizeof(request))) return false;
    } else if (!SendFrame(fd, ResponseType::kConsent, nullptr, 0)) {
        return false;
    }
    return SendExit(fd, 0);
}

bool HandleConsentDecision(int fd, const Peer& peer, const std::vector<uint8_t>& payload) {
    if (!IsRootManager(peer)) {
        (void)SendText(fd, ResponseType::kError,
                       "root consent decisions require the MeoMeoRoot manager\n");
        return false;
    }
    if (payload.size() != sizeof(meomeo::root::ConsentDecisionPayload)) {
        (void)SendText(fd, ResponseType::kError, "invalid root consent decision\n");
        return false;
    }
    meomeo::root::ConsentDecisionPayload decision{};
    memcpy(&decision, payload.data(), sizeof(decision));
    if (!SubmitConsentDecision(decision)) {
        (void)SendText(fd, ResponseType::kError,
                       "root consent request is no longer pending\n");
        return false;
    }
    return SendExit(fd, 0);
}

bool IsSafeCommand(const std::vector<uint8_t>& payload, std::string* command) {
    if (payload.empty() || payload.size() > meomeo::root::kMaxCommandBytes) return false;
    if (std::find(payload.begin(), payload.end(), 0) != payload.end()) return false;
    command->assign(reinterpret_cast<const char*>(payload.data()), payload.size());
    return !command->empty();
}

void KillCommandProcessGroup(pid_t child) {
    if (child > 0) {
        // The shell helper creates the group before exec. Kill the group first
        // so `sh -c` children cannot survive a cancelled or timed-out request;
        // the direct kill covers the small fork/setpgid race.
        (void)kill(-child, SIGKILL);
        (void)kill(child, SIGKILL);
    }
}

int WaitForCommand(pid_t child, int* wait_status) {
    while (waitpid(child, wait_status, 0) < 0) {
        if (errno == EINTR) continue;
        return -1;
    }
    return 0;
}

int ExecuteAsRoot(const std::string& command, int output_fd) {
    int pipe_fds[2] = {-1, -1};
    if (pipe(pipe_fds) != 0) return 125;

    pid_t child = fork();
    if (child < 0) {
        close(pipe_fds[0]);
        close(pipe_fds[1]);
        return 125;
    }
    if (child == 0) {
        close(pipe_fds[0]);
        (void)prctl(PR_SET_PDEATHSIG, SIGKILL);
        (void)setpgid(0, 0);
        // The daemon is launched by init as UID 0. Set all credential slots
        // explicitly so a future init configuration cannot accidentally make
        // this path run with a partial credential set.
        (void)setgroups(0, nullptr);
        (void)setresgid(0, 0, 0);
        (void)setresuid(0, 0, 0);
        (void)dup2(pipe_fds[1], STDOUT_FILENO);
        (void)dup2(pipe_fds[1], STDERR_FILENO);
        close(pipe_fds[1]);
        int dev_null = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (dev_null >= 0) {
            (void)dup2(dev_null, STDIN_FILENO);
            close(dev_null);
        }
        execl(kRootShellPath, "meomeo-root-shell", "-c", command.c_str(),
              static_cast<char*>(nullptr));
        _exit(127);
    }

    close(pipe_fds[1]);
    (void)setpgid(child, child);
    std::array<uint8_t, kIoBufferBytes> buffer{};
    const auto deadline = std::chrono::steady_clock::now()
            + std::chrono::seconds(kCommandTimeoutSeconds);
    bool timed_out = false;
    for (;;) {
        const auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            timed_out = true;
            KillCommandProcessGroup(child);
            break;
        }
        const auto remaining_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                deadline - now);
        pollfd descriptor{pipe_fds[0], POLLIN | POLLHUP, 0};
        const int poll_timeout = static_cast<int>(std::min<int64_t>(
                remaining_ms.count(), 1000));
        const int ready = TEMP_FAILURE_RETRY(poll(&descriptor, 1, poll_timeout));
        if (ready == 0) continue;
        if (ready < 0) {
            KillCommandProcessGroup(child);
            break;
        }
        ssize_t count = TEMP_FAILURE_RETRY(read(pipe_fds[0], buffer.data(), buffer.size()));
        if (count > 0) {
            if (!SendFrame(output_fd, ResponseType::kOutput, buffer.data(),
                           static_cast<uint32_t>(count))) {
                KillCommandProcessGroup(child);
                close(pipe_fds[0]);
                int ignored_status = 0;
                (void)WaitForCommand(child, &ignored_status);
                return 125;
            }
            continue;
        }
        if (count == 0) break;
        if (errno == EINTR) continue;
        KillCommandProcessGroup(child);
        break;
    }
    close(pipe_fds[0]);

    int wait_status = 125;
    if (timed_out) {
        (void)WaitForCommand(child, &wait_status);
        (void)SendText(output_fd, ResponseType::kOutput,
                       "root command exceeded the 600-second execution limit\n");
        return 124;
    }
    if (WaitForCommand(child, &wait_status) != 0) return 125;
    if (WIFEXITED(wait_status)) return WEXITSTATUS(wait_status);
    if (WIFSIGNALED(wait_status)) return 128 + WTERMSIG(wait_status);
    return 125;
}

void HandleConnection(int fd) {
    Peer peer;
    if (!ReadPeer(fd, &peer)) {
        (void)SendText(fd, ResponseType::kError, "cannot identify caller\n");
        return;
    }
    FrameHeader header{};
    std::vector<uint8_t> payload;
    if (!ReadFrame(fd, &header, &payload)) {
        (void)SendText(fd, ResponseType::kError, "invalid MeoMeo root protocol frame\n");
        return;
    }

    const auto request_type = static_cast<RequestType>(header.type);
    if (request_type == RequestType::kStatus) {
        (void)SendText(fd, ResponseType::kStatus, StatusJson());
        (void)SendExit(fd, 0);
        return;
    }

    if (request_type == RequestType::kConsentPoll) {
        (void)HandleConsentPoll(fd, peer);
        return;
    }

    if (request_type == RequestType::kConsentWait) {
        (void)HandleConsentWait(fd, peer, payload);
        return;
    }

    if (request_type == RequestType::kConsentDecision) {
        (void)HandleConsentDecision(fd, peer, payload);
        return;
    }

    if (request_type == RequestType::kControl) {
        if (!IsRootManager(peer)) {
            (void)SendText(fd, ResponseType::kError,
                           "root control requires the MeoMeoRoot manager\n");
            return;
        }
        if (payload.empty()) {
            (void)SendText(fd, ResponseType::kError, "invalid root control request\n");
            return;
        }
        const auto action = static_cast<ControlAction>(payload[0]);
        const bool uid_action = action == ControlAction::kGrantUid || action == ControlAction::kRevokeUid;
        if ((!uid_action && payload.size() != 1)
                || (uid_action && payload.size() != sizeof(uint8_t) + sizeof(uint32_t))) {
            (void)SendText(fd, ResponseType::kError, "invalid root control request\n");
            return;
        }
        bool success = false;
        if (action == ControlAction::kEnable) {
            success = android::base::SetProperty(kRootEnabledProperty, "1");
        } else if (action == ControlAction::kDisable) {
            success = android::base::SetProperty(kRootEnabledProperty, "0");
            if (success) RejectPendingConsent();
        } else if (action == ControlAction::kStatus) {
            success = true;
        } else if (action == ControlAction::kGrantUid || action == ControlAction::kRevokeUid) {
            uint32_t raw_uid = 0;
            memcpy(&raw_uid, payload.data() + sizeof(uint8_t), sizeof(raw_uid));
            if (raw_uid > static_cast<uint32_t>(INT32_MAX)) {
                (void)SendText(fd, ResponseType::kError, "UID is outside Android's range\n");
                return;
            }
            success = UpdateUidGrant(static_cast<uid_t>(raw_uid),
                                     action == ControlAction::kGrantUid);
        }
        if (!success) {
            (void)SendText(fd, ResponseType::kError, "root property update was rejected\n");
            return;
        }
        (void)SendText(fd, ResponseType::kStatus, StatusJson());
        (void)SendExit(fd, 0);
        return;
    }

    if (request_type != RequestType::kRun) {
        (void)SendText(fd, ResponseType::kError, "unsupported MeoMeo root request\n");
        return;
    }
    if (!RootIsEnabled()) {
        (void)SendText(fd, ResponseType::kError,
                       "root is disabled; open MeoMeoRoot and enable root access\n");
        return;
    }
    std::string command;
    if (!IsSafeCommand(payload, &command)) {
        (void)SendText(fd, ResponseType::kError, "invalid root command\n");
        return;
    }
    if (!CallerMayRunRoot(peer)) {
        meomeo::root::ConsentRequest request{};
        std::string publish_error;
        if (!PublishConsentRequest(peer, &request, &publish_error)) {
            if (publish_error.empty()) {
                publish_error = "cannot publish root consent request\n";
            }
            (void)SendText(fd, ResponseType::kError, publish_error);
            return;
        }
        meomeo::root::ConsentDecision decision = meomeo::root::ConsentDecision::kDeny;
        std::string consent_error;
        if (!WaitForConsent(fd, peer, request, &decision, &consent_error)) {
            (void)SendText(fd, ResponseType::kError, consent_error);
            return;
        }
        if (decision == meomeo::root::ConsentDecision::kDeny) {
            (void)SendText(fd, ResponseType::kError,
                           "root access was denied by the MeoMeoRoot manager\n");
            return;
        }
        if (!ClientConnectionIsLive(fd, peer)) {
            (void)SendText(fd, ResponseType::kError,
                           "the requesting app disconnected before root access could start\n");
            return;
        }
        if (decision == meomeo::root::ConsentDecision::kAllowAlways
                && !UpdateUidGrant(peer.uid, true)) {
            (void)SendText(fd, ResponseType::kError,
                           "root access was approved, but the UID grant could not be saved\n");
            return;
        }
        if (!ClientConnectionIsLive(fd, peer)) {
            if (decision == meomeo::root::ConsentDecision::kAllowAlways) {
                (void)UpdateUidGrant(peer.uid, false);
            }
            (void)SendText(fd, ResponseType::kError,
                           "the requesting app disconnected before root access could start\n");
            return;
        }
        // Root may have been switched off while the consent dialog was open.
        // Recheck the property immediately before running the command.
        if (!RootIsEnabled()) {
            if (decision == meomeo::root::ConsentDecision::kAllowAlways) {
                (void)UpdateUidGrant(peer.uid, false);
            }
            (void)SendText(fd, ResponseType::kError,
                           "root was disabled before the approved command could start\n");
            return;
        }
    }
    LOG(INFO) << "MeoMeo root request uid=" << peer.uid << " pid=" << peer.pid
              << " command_bytes=" << command.size();
    int status = ExecuteAsRoot(command, fd);
    (void)SendExit(fd, status);
}

void SetClientTimeouts(int fd) {
    timeval receive_timeout{};
    receive_timeout.tv_sec = kClientReadTimeoutSeconds;
    timeval send_timeout{};
    send_timeout.tv_sec = kClientWriteTimeoutSeconds;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receive_timeout, sizeof(receive_timeout));
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send_timeout, sizeof(send_timeout));
}

void ReapWorkers(int* active_workers) {
    for (;;) {
        const pid_t result = waitpid(-1, nullptr, WNOHANG);
        if (result > 0) {
            if (*active_workers > 0) *active_workers -= 1;
            continue;
        }
        if (result < 0 && errno == EINTR) continue;
        break;
    }
}

}  // namespace

int main() {
    android::base::InitLogging(nullptr);
    signal(SIGPIPE, SIG_IGN);
    int consent_wake_pipe[2] = {-1, -1};
    if (pipe2(consent_wake_pipe, O_CLOEXEC | O_NONBLOCK) == 0) {
        g_consent_wake_read_fd = consent_wake_pipe[0];
        g_consent_wake_write_fd = consent_wake_pipe[1];
    } else {
        // The consent wait still falls back to a bounded file check if the
        // optional wake pipe cannot be created; this is fail-safe, only less
        // eager to wake the manager.
        LOG(WARNING) << "cannot create root consent wake pipe: " << strerror(errno);
    }
    int server_fd = android_get_control_socket(kRootSocketName);
    if (server_fd < 0) {
        LOG(ERROR) << "init did not provide " << kRootSocketName << " socket";
        return 2;
    }
    if (fcntl(server_fd, F_SETFD, FD_CLOEXEC) < 0) {
        LOG(ERROR) << "cannot mark root socket close-on-exec: " << strerror(errno);
        return 2;
    }
    LOG(INFO) << "MeoMeo root daemon ready; root is " << (RootIsEnabled() ? "enabled" : "disabled");
    int active_workers = 0;
    for (;;) {
        ReapWorkers(&active_workers);
        int client_fd = TEMP_FAILURE_RETRY(accept4(server_fd, nullptr, nullptr, SOCK_CLOEXEC));
        if (client_fd < 0) {
            if (errno == EINTR) continue;
            LOG(ERROR) << "accept failed: " << strerror(errno);
            return 3;
        }
        SetClientTimeouts(client_fd);
        if (active_workers >= kMaxConnectionWorkers) {
            (void)SendText(client_fd, ResponseType::kError,
                           "root daemon is at its connection-worker limit\n");
            close(client_fd);
            continue;
        }
        const pid_t worker = fork();
        if (worker < 0) {
            LOG(ERROR) << "cannot fork root connection worker: " << strerror(errno);
            (void)SendText(client_fd, ResponseType::kError,
                           "root daemon is temporarily out of workers\n");
            close(client_fd);
            continue;
        }
        if (worker == 0) {
            close(server_fd);
            (void)prctl(PR_SET_PDEATHSIG, SIGKILL);
            HandleConnection(client_fd);
            close(client_fd);
            if (g_consent_wake_read_fd >= 0) close(g_consent_wake_read_fd);
            if (g_consent_wake_write_fd >= 0) close(g_consent_wake_write_fd);
            _exit(0);
        }
        close(client_fd);
        ++active_workers;
    }
}
