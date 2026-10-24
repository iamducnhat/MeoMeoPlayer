#include "MeoMeoSurfaceTransport.h"

#include <bsm/libbsm.h>
#include <servers/bootstrap.h>

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_error.h>
#include <mach/message.h>
#include <mach/mach_time.h>
#include <libproc.h>

#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MM_SURFACE_MSG_REQUEST ((mach_msg_id_t)0x4d4d5351) /* MMSQ */
#define MM_SURFACE_MSG_REPLY ((mach_msg_id_t)0x4d4d5352)   /* MMSR */
#define MM_SURFACE_MSG_REQUEST_CURRENT ((mach_msg_id_t)0x4d4d5353) /* MMSS */
#define MM_SURFACE_MSG_CAPABILITY ((mach_msg_id_t)0x4d4d5343) /* MMSC */
#define MM_SURFACE_MSG_CAPABILITY_REPLY ((mach_msg_id_t)0x4d4d5344) /* MMCD */
#define MM_SURFACE_MSG_ACK ((mach_msg_id_t)0x4d4d5341)     /* M M S A */
#define MM_SURFACE_MSG_ABANDON ((mach_msg_id_t)0x4d4d5342) /* M M S B */

#define MM_SURFACE_DEFAULT_SEND_TIMEOUT_MS 100u

typedef struct mm_surface_request_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    uint64_t session_nonce;
    uint64_t request_id;
} mm_surface_request_message_t;

typedef struct mm_surface_capability_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    uint64_t session_nonce;
    uint64_t request_id;
    uint64_t requested_features;
} mm_surface_capability_message_t;

typedef struct mm_surface_capability_reply_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    int32_t status;
    uint32_t reserved;
    uint64_t session_nonce;
    uint64_t request_id;
    uint64_t supported_features;
} mm_surface_capability_reply_message_t;

typedef struct mm_surface_ack_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    uint64_t session_nonce;
    uint64_t request_id;
    uint32_t slot;
    uint32_t reserved;
    uint64_t generation;
    uint64_t sequence;
} mm_surface_ack_message_t;

typedef struct mm_surface_abandon_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    uint64_t session_nonce;
    uint64_t request_id;
} mm_surface_abandon_message_t;

typedef struct mm_surface_reply_message {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t surface;
    uint32_t protocol_version;
    uint32_t message_type;
    int32_t status;
    uint32_t reserved;
    uint64_t request_id;
    mm_surface_metadata_t metadata;
} mm_surface_reply_message_t;

typedef union mm_surface_receive_storage {
    uint8_t bytes[MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE + sizeof(mach_msg_max_trailer_t) + 16u];
    max_align_t alignment;
} mm_surface_receive_storage_t;

struct mm_surface_server {
    mach_port_t receive_port;
    mach_port_t bootstrap_port;
    uid_t expected_client_euid;
    pid_t expected_client_pid;
    uint32_t expected_client_pidversion;
    atomic_bool registered;
    bool has_send_right;
    char service_name[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME];
};

struct mm_surface_client {
    mach_port_t server_port;
    mach_port_t bootstrap_port;
    uid_t expected_server_euid;
    pid_t expected_server_pid;
    uint32_t expected_server_pidversion;
    uint64_t request_nonce;
    uint64_t session_nonce;
    atomic_uint_fast64_t request_counter;
    struct mm_surface_abandon_entry {
        uint64_t request_id;
        mach_port_t reply_port;
        bool active;
    } abandon_ledger[MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER];
    size_t abandon_count;
    /* The request lock protects the bounded abandon ledger and serializes
       request calls without putting ACK on the request's receive timeout. */
    pthread_mutex_t request_lock;
    /* Current-frame requests have bounded priority over normal demand.  The
       gate is separate from request_lock so a current caller can run while a
       normal caller is blocked in its Mach receive; later normal callers wait
       until both have completed. */
    pthread_mutex_t request_gate_lock;
    pthread_cond_t request_gate_condition;
    size_t current_request_waiters;
    bool current_request_active;
    bool normal_request_active;
    /* Lifetime synchronization keeps destroy from reclaiming the client
       while a bounded Mach operation is still using its immutable ports. */
    pthread_mutex_t lifetime_lock;
    pthread_cond_t lifetime_condition;
    size_t active_operations;
    bool destroying;
    /* Protected by request_lock; only a valid v3 reply sets known=true. */
    bool capabilities_known;
    uint64_t capabilities;
};

static void mm_client_destroy_sync_primitives(mm_surface_client_t *client) {
    if (client == NULL) {
        return;
    }
    (void)pthread_mutex_destroy(&client->request_lock);
    (void)pthread_cond_destroy(&client->request_gate_condition);
    (void)pthread_mutex_destroy(&client->request_gate_lock);
    (void)pthread_cond_destroy(&client->lifetime_condition);
    (void)pthread_mutex_destroy(&client->lifetime_lock);
}

static mm_surface_result_t mm_client_request_gate_enter(
    mm_surface_client_t *client,
    bool current) {
    if (client == NULL || pthread_mutex_lock(&client->request_gate_lock) != 0) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    if (current) {
        client->current_request_waiters += 1u;
        while (client->current_request_active) {
            if (pthread_cond_wait(
                    &client->request_gate_condition,
                    &client->request_gate_lock) != 0) {
                client->current_request_waiters -= 1u;
                (void)pthread_mutex_unlock(&client->request_gate_lock);
                return MM_SURFACE_RESULT_INTERNAL_ERROR;
            }
        }
        client->current_request_waiters -= 1u;
        client->current_request_active = true;
        (void)pthread_mutex_unlock(&client->request_gate_lock);
        return MM_SURFACE_RESULT_OK;
    }

    while (client->normal_request_active || client->current_request_active ||
           client->current_request_waiters != 0) {
        if (pthread_cond_wait(
                &client->request_gate_condition,
                &client->request_gate_lock) != 0) {
            (void)pthread_mutex_unlock(&client->request_gate_lock);
            return MM_SURFACE_RESULT_INTERNAL_ERROR;
        }
    }
    client->normal_request_active = true;
    (void)pthread_mutex_unlock(&client->request_gate_lock);
    return MM_SURFACE_RESULT_OK;
}

static void mm_client_request_gate_leave(mm_surface_client_t *client, bool current) {
    if (client == NULL || pthread_mutex_lock(&client->request_gate_lock) != 0) {
        return;
    }
    if (current) {
        client->current_request_active = false;
        (void)pthread_cond_broadcast(&client->request_gate_condition);
    } else {
        client->normal_request_active = false;
        (void)pthread_cond_broadcast(&client->request_gate_condition);
    }
    (void)pthread_mutex_unlock(&client->request_gate_lock);
}

static mm_surface_result_t mm_client_operation_begin(mm_surface_client_t *client) {
    if (client == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    if (pthread_mutex_lock(&client->lifetime_lock) != 0) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    if (client->destroying || client->server_port == MACH_PORT_NULL) {
        (void)pthread_mutex_unlock(&client->lifetime_lock);
        return MM_SURFACE_RESULT_DISCONNECTED;
    }
    client->active_operations += 1u;
    (void)pthread_mutex_unlock(&client->lifetime_lock);
    return MM_SURFACE_RESULT_OK;
}

static void mm_client_operation_end(mm_surface_client_t *client) {
    if (client == NULL || pthread_mutex_lock(&client->lifetime_lock) != 0) {
        return;
    }
    if (client->active_operations > 0) {
        client->active_operations -= 1u;
    }
    if (client->destroying && client->active_operations == 0) {
        (void)pthread_cond_broadcast(&client->lifetime_condition);
    }
    (void)pthread_mutex_unlock(&client->lifetime_lock);
}

static bool mm_service_name_copy(
    const char *source,
    char destination[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME]) {
    if (source == NULL || destination == NULL || source[0] == '\0') {
        return false;
    }

    size_t length = strnlen(source, MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME);
    if (length == 0 || length >= MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME) {
        return false;
    }

    memcpy(destination, source, length);
    destination[length] = '\0';
    return true;
}

static mach_port_t mm_effective_bootstrap_port(mach_port_t configured) {
    return configured == MACH_PORT_NULL ? bootstrap_port : configured;
}

static uid_t mm_effective_euid(uid_t configured) {
    return configured == MM_SURFACE_EUID_CURRENT ? geteuid() : configured;
}

static uint64_t mm_next_request_id(mm_surface_client_t *client) {
    uint64_t counter = atomic_fetch_add_explicit(
        &client->request_counter, 1u, memory_order_relaxed) + 1u;
    uint64_t value = client->request_nonce ^ counter;
    if (value == 0) {
        value = counter == 0 ? 1 : counter;
    }
    return value;
}

static size_t mm_message_aligned_size(mach_msg_size_t size) {
    return ((size_t)size + 3u) & ~((size_t)3u);
}

static bool mm_receive_audit(
    const mm_surface_receive_storage_t *storage,
    mach_msg_size_t message_size,
    uid_t *out_euid,
    pid_t *out_pid,
    uint32_t *out_pidversion,
    audit_token_t *out_audit_token) {
    if (storage == NULL || out_euid == NULL || out_pid == NULL ||
        out_pidversion == NULL || out_audit_token == NULL) {
        return false;
    }

    size_t offset = mm_message_aligned_size(message_size);
    if (offset + sizeof(mach_msg_audit_trailer_t) > sizeof(*storage)) {
        return false;
    }

    const mach_msg_audit_trailer_t *trailer =
        (const mach_msg_audit_trailer_t *)(storage->bytes + offset);
    if (trailer->msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 ||
        trailer->msgh_trailer_size < sizeof(mach_msg_audit_trailer_t)) {
        return false;
    }

    *out_euid = audit_token_to_euid(trailer->msgh_audit);
    *out_pid = audit_token_to_pid(trailer->msgh_audit);
    int pidversion = audit_token_to_pidversion(trailer->msgh_audit);
    if (pidversion <= 0) {
        return false;
    }
    *out_pidversion = (uint32_t)pidversion;
    *out_audit_token = trailer->msgh_audit;
    return true;
}

static bool mm_message_body_is_bounded(const mach_msg_header_t *header) {
    if (header == NULL) {
        return false;
    }
    if ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) == 0) {
        return true;
    }
    if (header->msgh_size < sizeof(mach_msg_header_t) + sizeof(mach_msg_body_t)) {
        return false;
    }

    const mach_msg_body_t *body =
        (const mach_msg_body_t *)((const uint8_t *)header + sizeof(mach_msg_header_t));
    size_t body_bytes = header->msgh_size - sizeof(mach_msg_header_t) - sizeof(mach_msg_body_t);
    if (body->msgh_descriptor_count > MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE /
            sizeof(mach_msg_type_descriptor_t)) {
        return false;
    }

    /*
     * mach_msg_descriptor_t is a 16-byte union in the arm64 user ABI, while
     * a port descriptor is only 12 bytes.  Counting every descriptor as the
     * union size rejects valid messages containing a compact port descriptor.
     * Walk the actual descriptor type and use its ABI size instead.  The
     * payload following the descriptor list is intentionally permitted: the
     * surface reply places its fixed metadata after the port descriptor.
     */
    const uint8_t *descriptor_bytes =
        (const uint8_t *)body + sizeof(mach_msg_body_t);
    size_t offset = 0;
    for (mach_msg_size_t index = 0; index < body->msgh_descriptor_count; index++) {
        if (offset + sizeof(mach_msg_type_descriptor_t) > body_bytes) {
            return false;
        }

        const mach_msg_type_descriptor_t *descriptor =
            (const mach_msg_type_descriptor_t *)(descriptor_bytes + offset);
        size_t descriptor_size = 0;
        switch (descriptor->type) {
            case MACH_MSG_PORT_DESCRIPTOR:
                descriptor_size = sizeof(mach_msg_port_descriptor_t);
                break;
            case MACH_MSG_OOL_DESCRIPTOR:
                descriptor_size = sizeof(mach_msg_ool_descriptor_t);
                break;
            case MACH_MSG_OOL_PORTS_DESCRIPTOR:
                descriptor_size = sizeof(mach_msg_ool_ports_descriptor_t);
                break;
            case MACH_MSG_GUARDED_PORT_DESCRIPTOR:
                descriptor_size = sizeof(mach_msg_guarded_port_descriptor_t);
                break;
            default:
                return false;
        }
        if (offset + descriptor_size > body_bytes) {
            return false;
        }
        offset += descriptor_size;
    }
    return true;
}

static void mm_destroy_received_message(
    mm_surface_receive_storage_t *storage,
    bool message_size_is_bounded) {
    if (storage == NULL) {
        return;
    }

    mach_msg_header_t *header = (mach_msg_header_t *)storage->bytes;
    if (message_size_is_bounded &&
        header->msgh_size >= sizeof(mach_msg_header_t) &&
        header->msgh_size <= MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE &&
        mm_message_body_is_bounded(header)) {
        mach_msg_destroy(header);
        return;
    }

    /*
     * An oversized or structurally unbounded message is never handed to
     * mach_msg_destroy(), because it could make that routine walk beyond our
     * fixed receive buffer.  The local header port is the destination receive
     * port and must never be released here.  Only the received remote right
     * (normally a send-once reply right) belongs to this message.
     */
    if (header->msgh_remote_port != MACH_PORT_NULL &&
        MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_NONE) {
        (void)mach_port_deallocate(mach_task_self(), header->msgh_remote_port);
    }
}

static mm_surface_result_t mm_send_result(kern_return_t result) {
    switch (result) {
        case KERN_SUCCESS:
            return MM_SURFACE_RESULT_OK;
        case MACH_SEND_TIMED_OUT:
            return MM_SURFACE_RESULT_TIMEOUT;
        case MACH_SEND_INTERRUPTED:
            return MM_SURFACE_RESULT_INTERRUPTED;
        case MACH_SEND_INVALID_DEST:
        case MACH_SEND_INVALID_REPLY:
        case MACH_SEND_INVALID_RIGHT:
            return MM_SURFACE_RESULT_DISCONNECTED;
        default:
            return MM_SURFACE_RESULT_SEND_ERROR;
    }
}

static mm_surface_result_t mm_receive_result(kern_return_t result) {
    switch (result) {
        case KERN_SUCCESS:
            return MM_SURFACE_RESULT_OK;
        case MACH_RCV_TIMED_OUT:
            return MM_SURFACE_RESULT_TIMEOUT;
        case MACH_RCV_INTERRUPTED:
            return MM_SURFACE_RESULT_INTERRUPTED;
        case MACH_RCV_INVALID_NAME:
        case MACH_RCV_PORT_DIED:
        case MACH_RCV_INVALID_NOTIFY:
            return MM_SURFACE_RESULT_DISCONNECTED;
        default:
            return MM_SURFACE_RESULT_RECEIVE_ERROR;
    }
}

static void mm_clear_event(mm_surface_server_event_t *event) {
    if (event != NULL) {
        memset(event, 0, sizeof(*event));
    }
}

static void mm_destroy_send_once_right(mach_port_t port) {
    if (port != MACH_PORT_NULL) {
        (void)mach_port_deallocate(mach_task_self(), port);
    }
}

static void mm_destroy_receive_port(mach_port_t port, mach_port_delta_t send_refs) {
    if (port != MACH_PORT_NULL) {
        /* mach_port_destruct takes a signed delta; a positive count here is
           the number of send-right urefs we created and must release. */
        (void)mach_port_destruct(mach_task_self(), port, -send_refs, 0);
    }
}

static kern_return_t mm_bootstrap_register(
    mach_port_t bootstrap,
    name_t service_name,
    mach_port_t service_port) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    kern_return_t result = bootstrap_register(bootstrap, service_name, service_port);
#pragma clang diagnostic pop
    return result;
}

mm_surface_result_t mm_surface_server_create(
    const mm_surface_server_config_t *config,
    mm_surface_server_t **out_server) {
    if (config == NULL || out_server == NULL ||
        !mm_service_name_copy(config->service_name, (char[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME]){0})) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_server_t *server = calloc(1, sizeof(*server));
    if (server == NULL) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    atomic_init(&server->registered, false);
    if (!mm_service_name_copy(config->service_name, server->service_name)) {
        free(server);
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    server->bootstrap_port = mm_effective_bootstrap_port(config->bootstrap_port);
    server->expected_client_euid = mm_effective_euid(config->expected_client_euid);
    server->expected_client_pid = config->expected_client_pid;
    server->expected_client_pidversion = config->expected_client_pidversion;
    server->receive_port = MACH_PORT_NULL;

    kern_return_t result = mach_port_allocate(
        mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &server->receive_port);
    if (result != KERN_SUCCESS) {
        free(server);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    result = mach_port_insert_right(
        mach_task_self(),
        server->receive_port,
        server->receive_port,
        MACH_MSG_TYPE_MAKE_SEND);
    if (result != KERN_SUCCESS) {
        mm_destroy_receive_port(server->receive_port, 1);
        free(server);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    server->has_send_right = true;

    name_t bootstrap_name = {0};
    memcpy(bootstrap_name, server->service_name, strlen(server->service_name) + 1u);
    result = mm_bootstrap_register(server->bootstrap_port, bootstrap_name, server->receive_port);
    if (result != BOOTSTRAP_SUCCESS) {
        mm_destroy_receive_port(server->receive_port, server->has_send_right ? 1 : 0);
        free(server);
        return result == BOOTSTRAP_NAME_IN_USE
                   ? MM_SURFACE_RESULT_SERVICE_UNAVAILABLE
                   : MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    atomic_store_explicit(&server->registered, true, memory_order_release);
    *out_server = server;
    return MM_SURFACE_RESULT_OK;
}

void mm_surface_server_unpublish(mm_surface_server_t *server) {
    if (server == NULL ||
        !atomic_exchange_explicit(&server->registered, false, memory_order_acq_rel)) {
        return;
    }

    name_t bootstrap_name = {0};
    memcpy(bootstrap_name, server->service_name, strlen(server->service_name) + 1u);
    /*
     * Keep receive_port intact: the worker may still be draining a bounded
     * receive operation. New bootstrap lookups fail, while an old client
     * holding the send right gets a service-unavailable capability result.
     */
    (void)mm_bootstrap_register(server->bootstrap_port, bootstrap_name, MACH_PORT_NULL);
}

void mm_surface_server_destroy(mm_surface_server_t *server) {
    if (server == NULL) {
        return;
    }

    mm_surface_server_unpublish(server);

    if (server->receive_port != MACH_PORT_NULL) {
        mm_destroy_receive_port(server->receive_port, server->has_send_right ? 1 : 0);
    }
    free(server);
}

mach_port_t mm_surface_server_receive_port(const mm_surface_server_t *server) {
    return server == NULL ? MACH_PORT_NULL : server->receive_port;
}

mm_surface_result_t mm_surface_server_receive(
    mm_surface_server_t *server,
    uint32_t timeout_ms,
    mm_surface_server_event_t *out_event) {
    if (server == NULL || out_event == NULL || server->receive_port == MACH_PORT_NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    mm_clear_event(out_event);

    mm_surface_receive_storage_t storage = {0};
    kern_return_t result = mach_msg(
        (mach_msg_header_t *)storage.bytes,
        MACH_RCV_MSG |
            MACH_RCV_TIMEOUT |
            MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
        0,
        sizeof(storage),
        server->receive_port,
        timeout_ms,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        return mm_receive_result(result);
    }

    mach_msg_header_t *header = (mach_msg_header_t *)storage.bytes;
    bool bounded = header->msgh_size <= MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE;
    if (!bounded || header->msgh_size < sizeof(mach_msg_header_t) ||
        !mm_message_body_is_bounded(header)) {
        mm_destroy_received_message(&storage, false);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    uid_t peer_euid = (uid_t)-1;
    pid_t peer_pid = -1;
    uint32_t peer_pidversion = 0;
    audit_token_t peer_audit_token = {0};
    if (!mm_receive_audit(
            &storage,
            header->msgh_size,
            &peer_euid,
            &peer_pid,
            &peer_pidversion,
            &peer_audit_token)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }
    if (peer_euid != server->expected_client_euid ||
        (server->expected_client_pid != 0 && peer_pid != server->expected_client_pid) ||
        (server->expected_client_pidversion != 0 &&
         peer_pidversion != server->expected_client_pidversion)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_NOT_AUTHORIZED;
    }

    if (header->msgh_id == MM_SURFACE_MSG_REQUEST ||
        header->msgh_id == MM_SURFACE_MSG_REQUEST_CURRENT) {
        const bool isCurrent = header->msgh_id == MM_SURFACE_MSG_REQUEST_CURRENT;
        if ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 ||
            header->msgh_size != sizeof(mm_surface_request_message_t) ||
            MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE ||
            header->msgh_remote_port == MACH_PORT_NULL) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        const mm_surface_request_message_t *message =
            (const mm_surface_request_message_t *)storage.bytes;
        const uint32_t expectedVersion =
            isCurrent ? MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION
                      : MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
        const uint32_t expectedType =
            (uint32_t)(isCurrent ? MM_SURFACE_MSG_REQUEST_CURRENT : MM_SURFACE_MSG_REQUEST);
        if (message->protocol_version != expectedVersion ||
            message->message_type != expectedType ||
            message->session_nonce == 0 || message->request_id == 0) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        out_event->kind = isCurrent ? MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT
                                     : MM_SURFACE_SERVER_EVENT_REQUEST;
        out_event->peer.euid = peer_euid;
        out_event->peer.pid = peer_pid;
        out_event->peer.pidversion = peer_pidversion;
        out_event->peer.audit_token = peer_audit_token;
        out_event->session_nonce = message->session_nonce;
        out_event->request_id = message->request_id;
        out_event->reply_port = header->msgh_remote_port;
        return MM_SURFACE_RESULT_OK;
    }

    if (header->msgh_id == MM_SURFACE_MSG_CAPABILITY) {
        if ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 ||
            header->msgh_size != sizeof(mm_surface_capability_message_t) ||
            MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE ||
            header->msgh_remote_port == MACH_PORT_NULL) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        const mm_surface_capability_message_t *message =
            (const mm_surface_capability_message_t *)storage.bytes;
        if (message->protocol_version != MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION ||
            message->message_type != MM_SURFACE_MSG_CAPABILITY ||
            message->session_nonce == 0 || message->request_id == 0 ||
            message->requested_features == 0) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        out_event->kind = MM_SURFACE_SERVER_EVENT_CAPABILITY;
        out_event->peer.euid = peer_euid;
        out_event->peer.pid = peer_pid;
        out_event->peer.pidversion = peer_pidversion;
        out_event->peer.audit_token = peer_audit_token;
        out_event->session_nonce = message->session_nonce;
        out_event->request_id = message->request_id;
        out_event->requested_features = message->requested_features;
        out_event->reply_port = header->msgh_remote_port;
        return MM_SURFACE_RESULT_OK;
    }

    if (header->msgh_id == MM_SURFACE_MSG_ACK) {
        if ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 ||
            header->msgh_size != sizeof(mm_surface_ack_message_t) ||
            header->msgh_remote_port != MACH_PORT_NULL ||
            MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_NONE) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        const mm_surface_ack_message_t *message =
            (const mm_surface_ack_message_t *)storage.bytes;
        if (message->protocol_version != MM_SURFACE_TRANSPORT_PROTOCOL_VERSION ||
            message->message_type != MM_SURFACE_MSG_ACK || message->session_nonce == 0 ||
            message->request_id == 0 || message->generation == 0 || message->sequence == 0) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        out_event->kind = MM_SURFACE_SERVER_EVENT_ACK;
        out_event->peer.euid = peer_euid;
        out_event->peer.pid = peer_pid;
        out_event->peer.pidversion = peer_pidversion;
        out_event->peer.audit_token = peer_audit_token;
        out_event->session_nonce = message->session_nonce;
        out_event->request_id = message->request_id;
        out_event->slot = message->slot;
        out_event->generation = message->generation;
        out_event->sequence = message->sequence;
        return MM_SURFACE_RESULT_OK;
    }

    if (header->msgh_id == MM_SURFACE_MSG_ABANDON) {
        if ((header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0 ||
            header->msgh_size != sizeof(mm_surface_abandon_message_t) ||
            header->msgh_remote_port != MACH_PORT_NULL ||
            MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_NONE) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        const mm_surface_abandon_message_t *message =
            (const mm_surface_abandon_message_t *)storage.bytes;
        if (message->protocol_version != MM_SURFACE_TRANSPORT_PROTOCOL_VERSION ||
            message->message_type != MM_SURFACE_MSG_ABANDON ||
            message->session_nonce == 0 || message->request_id == 0) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }

        out_event->kind = MM_SURFACE_SERVER_EVENT_ABANDON;
        out_event->peer.euid = peer_euid;
        out_event->peer.pid = peer_pid;
        out_event->peer.pidversion = peer_pidversion;
        out_event->peer.audit_token = peer_audit_token;
        out_event->session_nonce = message->session_nonce;
        out_event->request_id = message->request_id;
        return MM_SURFACE_RESULT_OK;
    }

    mm_destroy_received_message(&storage, true);
    return MM_SURFACE_RESULT_PROTOCOL_ERROR;
}

mm_surface_result_t mm_surface_server_reply(
    mm_surface_server_t *server,
    mm_surface_server_event_t *event,
    mm_surface_result_t status,
    mach_port_t surface_send_right,
    const mm_surface_metadata_t *metadata) {
    if (server == NULL || event == NULL ||
        (event->kind != MM_SURFACE_SERVER_EVENT_REQUEST &&
         event->kind != MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT) ||
        event->reply_port == MACH_PORT_NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    /* The wire enum is intentionally closed.  In particular, an extension
       capability probe is answered by mm_surface_server_reply_capabilities,
       never by smuggling a new status through the v2/v3 frame reply. */
    if (status < MM_SURFACE_RESULT_OK ||
        status > MM_SURFACE_RESULT_UNSUPPORTED) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    if (status == MM_SURFACE_RESULT_OK &&
        (surface_send_right == MACH_PORT_NULL || metadata == NULL)) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    if (status != MM_SURFACE_RESULT_OK && surface_send_right != MACH_PORT_NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_reply_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = event->reply_port;
    message.header.msgh_local_port = MACH_PORT_NULL;
    message.header.msgh_id = MM_SURFACE_MSG_REPLY;
    message.body.msgh_descriptor_count = surface_send_right == MACH_PORT_NULL ? 0u : 1u;
    if (surface_send_right != MACH_PORT_NULL) {
        message.surface.name = surface_send_right;
        message.surface.disposition = MACH_MSG_TYPE_COPY_SEND;
        message.surface.type = MACH_MSG_PORT_DESCRIPTOR;
        message.metadata = *metadata;
        message.metadata.request_id = event->request_id;
    }
    message.protocol_version =
        event->kind == MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT
            ? MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION
            : MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_REPLY;
    message.status = (int32_t)status;
    message.request_id = event->request_id;

    kern_return_t result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        MM_SURFACE_DEFAULT_SEND_TIMEOUT_MS,
        MACH_PORT_NULL);

    /* MOVE_SEND_ONCE is consumed by a successful send.  On failure dispose of
       the still-local right; deallocation is harmless if the kernel already
       destroyed it while reporting an invalid destination. */
    if (result != KERN_SUCCESS) {
        mm_destroy_send_once_right(event->reply_port);
    }
    event->reply_port = MACH_PORT_NULL;

    if (result != KERN_SUCCESS) {
        return mm_send_result(result);
    }
    return MM_SURFACE_RESULT_OK;
}

mm_surface_result_t mm_surface_server_reply_capabilities(
    mm_surface_server_t *server,
    mm_surface_server_event_t *event,
    uint64_t supported_features) {
    if (server == NULL || event == NULL ||
        event->kind != MM_SURFACE_SERVER_EVENT_CAPABILITY ||
        event->reply_port == MACH_PORT_NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_capability_reply_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_MSG_TYPE_PORT_NONE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = event->reply_port;
    message.header.msgh_local_port = MACH_PORT_NULL;
    message.header.msgh_id = MM_SURFACE_MSG_CAPABILITY_REPLY;
    message.protocol_version = MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_CAPABILITY_REPLY;
    const bool published =
        atomic_load_explicit(&server->registered, memory_order_acquire);
    message.status = published ? MM_SURFACE_RESULT_OK
                               : MM_SURFACE_RESULT_SERVICE_UNAVAILABLE;
    message.session_nonce = event->session_nonce;
    message.request_id = event->request_id;
    message.supported_features = published
                                     ? (supported_features & event->requested_features)
                                     : 0;

    kern_return_t result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        MM_SURFACE_DEFAULT_SEND_TIMEOUT_MS,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        mm_destroy_send_once_right(event->reply_port);
    }
    event->reply_port = MACH_PORT_NULL;
    return mm_send_result(result);
}

mm_surface_result_t mm_surface_client_create(
    const mm_surface_client_config_t *config,
    mm_surface_client_t **out_client) {
    if (config == NULL || out_client == NULL || config->expected_server_pid <= 0) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_client_t *client = calloc(1, sizeof(*client));
    if (client == NULL) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    client->bootstrap_port = mm_effective_bootstrap_port(config->bootstrap_port);
    client->expected_server_pid = config->expected_server_pid;
    client->expected_server_euid = mm_effective_euid(config->expected_server_euid);
    client->expected_server_pidversion = config->expected_server_pidversion;
    client->server_port = MACH_PORT_NULL;

    if (pthread_mutex_init(&client->request_lock, NULL) != 0) {
        free(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    if (pthread_mutex_init(&client->request_gate_lock, NULL) != 0) {
        (void)pthread_mutex_destroy(&client->request_lock);
        free(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    if (pthread_cond_init(&client->request_gate_condition, NULL) != 0) {
        (void)pthread_mutex_destroy(&client->request_gate_lock);
        (void)pthread_mutex_destroy(&client->request_lock);
        free(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    if (pthread_mutex_init(&client->lifetime_lock, NULL) != 0) {
        (void)pthread_cond_destroy(&client->request_gate_condition);
        (void)pthread_mutex_destroy(&client->request_gate_lock);
        (void)pthread_mutex_destroy(&client->request_lock);
        free(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    if (pthread_cond_init(&client->lifetime_condition, NULL) != 0) {
        (void)pthread_mutex_destroy(&client->lifetime_lock);
        (void)pthread_cond_destroy(&client->request_gate_condition);
        (void)pthread_mutex_destroy(&client->request_gate_lock);
        (void)pthread_mutex_destroy(&client->request_lock);
        free(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    if (!mm_service_name_copy(config->service_name,
                              (char[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME]){0})) {
        mm_client_destroy_sync_primitives(client);
        free(client);
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    name_t bootstrap_name = {0};
    size_t name_length = strnlen(config->service_name, sizeof(bootstrap_name) - 1u);
    memcpy(bootstrap_name, config->service_name, name_length);
    bootstrap_name[name_length] = '\0';

    kern_return_t result = bootstrap_look_up(
        client->bootstrap_port, bootstrap_name, &client->server_port);
    if (result != BOOTSTRAP_SUCCESS) {
        mm_client_destroy_sync_primitives(client);
        free(client);
        return MM_SURFACE_RESULT_SERVICE_UNAVAILABLE;
    }

    arc4random_buf(&client->request_nonce, sizeof(client->request_nonce));
    if (client->request_nonce == 0) {
        client->request_nonce = ((uint64_t)mach_absolute_time() << 1u) ^ (uint64_t)getpid();
    }
    arc4random_buf(&client->session_nonce, sizeof(client->session_nonce));
    if (client->session_nonce == 0) {
        client->session_nonce =
            (client->request_nonce << 1u) ^ (uint64_t)mach_absolute_time() ^ (uint64_t)getpid();
        if (client->session_nonce == 0) {
            client->session_nonce = 1;
        }
    }
    atomic_init(&client->request_counter, 0u);
    *out_client = client;
    return MM_SURFACE_RESULT_OK;
}

static mm_surface_result_t mm_client_retry_abandons(
    mm_surface_client_t *client,
    uint32_t timeout_ms);
static void mm_client_close_abandon_entry(
    struct mm_surface_abandon_entry *entry);

void mm_surface_client_destroy(mm_surface_client_t *client) {
    if (client == NULL) {
        return;
    }

    /* Reject new operations first, then wait for every operation that already
       entered the lifetime gate.  This keeps server_port, session_nonce, and
       the request ledger valid until all bounded Mach calls have returned. */
    if (pthread_mutex_lock(&client->lifetime_lock) == 0) {
        client->destroying = true;
        while (client->active_operations != 0) {
            (void)pthread_cond_wait(&client->lifetime_condition, &client->lifetime_lock);
        }
        (void)pthread_mutex_unlock(&client->lifetime_lock);
    }

    /* Best effort only; process death remains the final recovery boundary. */
    (void)mm_client_retry_abandons(client, MM_SURFACE_DEFAULT_SEND_TIMEOUT_MS);
    for (size_t index = 0; index < MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER; index++) {
        if (client->abandon_ledger[index].active) {
            mm_client_close_abandon_entry(&client->abandon_ledger[index]);
        }
    }
    client->abandon_count = 0;
    if (client->server_port != MACH_PORT_NULL) {
        (void)mach_port_deallocate(mach_task_self(), client->server_port);
    }
    mm_client_destroy_sync_primitives(client);
    free(client);
}

static mm_surface_result_t mm_client_receive_reply(
    mm_surface_client_t *client,
    mach_port_t reply_port,
    uint32_t expected_protocol_version,
    uint64_t expected_request_id,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame) {
    mm_surface_receive_storage_t storage = {0};
    kern_return_t result = mach_msg(
        (mach_msg_header_t *)storage.bytes,
        MACH_RCV_MSG |
            MACH_RCV_TIMEOUT |
            MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
        0,
        sizeof(storage),
        reply_port,
        timeout_ms,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        return mm_receive_result(result);
    }

    mach_msg_header_t *header = (mach_msg_header_t *)storage.bytes;
    bool bounded = header->msgh_size <= MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE;
    if (!bounded || header->msgh_size != sizeof(mm_surface_reply_message_t) ||
        !mm_message_body_is_bounded(header)) {
        mm_destroy_received_message(&storage, false);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    uid_t peer_euid = (uid_t)-1;
    pid_t peer_pid = -1;
    uint32_t peer_pidversion = 0;
    audit_token_t peer_audit_token = {0};
    if (!mm_receive_audit(
            &storage,
            header->msgh_size,
            &peer_euid,
            &peer_pid,
            &peer_pidversion,
            &peer_audit_token)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }
    if (peer_euid != client->expected_server_euid || peer_pid != client->expected_server_pid ||
        (client->expected_server_pidversion != 0 &&
         peer_pidversion != client->expected_server_pidversion)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_NOT_AUTHORIZED;
    }

    const mm_surface_reply_message_t *message =
        (const mm_surface_reply_message_t *)storage.bytes;
    if (header->msgh_id != MM_SURFACE_MSG_REPLY ||
        message->protocol_version != expected_protocol_version ||
        message->message_type != MM_SURFACE_MSG_REPLY ||
        message->request_id != expected_request_id ||
        message->status < MM_SURFACE_RESULT_OK ||
        message->status > MM_SURFACE_RESULT_UNSUPPORTED ||
        message->body.msgh_descriptor_count > 1u) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    mm_surface_result_t status = (mm_surface_result_t)message->status;
    if (status != MM_SURFACE_RESULT_OK) {
        if (message->body.msgh_descriptor_count != 0u) {
            mm_destroy_received_message(&storage, true);
            return MM_SURFACE_RESULT_PROTOCOL_ERROR;
        }
        return status;
    }
    if (message->body.msgh_descriptor_count != 1u ||
        message->surface.type != MACH_MSG_PORT_DESCRIPTOR ||
        !MACH_MSG_TYPE_PORT_ANY_SEND(message->surface.disposition) ||
        message->surface.name == MACH_PORT_NULL || message->metadata.width == 0 ||
        message->metadata.height == 0 ||
        (uint64_t)message->metadata.bytes_per_row <
            (uint64_t)message->metadata.width * 4u) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    if (message->metadata.request_id != message->request_id) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    IOSurfaceRef surface = IOSurfaceLookupFromMachPort(message->surface.name);
    (void)mach_port_deallocate(mach_task_self(), message->surface.name);
    if (surface == NULL) {
        return MM_SURFACE_RESULT_SURFACE_ERROR;
    }

    out_frame->surface = surface;
    out_frame->metadata = message->metadata;
    out_frame->request_id = message->request_id;
    return MM_SURFACE_RESULT_OK;
}

static mm_surface_result_t mm_client_receive_capability(
    mm_surface_client_t *client,
    mach_port_t reply_port,
    uint64_t expected_request_id,
    uint32_t timeout_ms,
    uint64_t requested_features,
    uint64_t *out_features) {
    if (client == NULL || reply_port == MACH_PORT_NULL || expected_request_id == 0 ||
        requested_features == 0 || out_features == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_receive_storage_t storage = {0};
    kern_return_t result = mach_msg(
        (mach_msg_header_t *)storage.bytes,
        MACH_RCV_MSG |
            MACH_RCV_TIMEOUT |
            MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
        0,
        sizeof(storage),
        reply_port,
        timeout_ms,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        return mm_receive_result(result);
    }

    mach_msg_header_t *header = (mach_msg_header_t *)storage.bytes;
    if (header->msgh_size != sizeof(mm_surface_capability_reply_message_t) ||
        header->msgh_size > MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE ||
        !mm_message_body_is_bounded(header)) {
        mm_destroy_received_message(&storage, false);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    uid_t peer_euid = (uid_t)-1;
    pid_t peer_pid = -1;
    uint32_t peer_pidversion = 0;
    audit_token_t peer_audit_token = {0};
    if (!mm_receive_audit(
            &storage,
            header->msgh_size,
            &peer_euid,
            &peer_pid,
            &peer_pidversion,
            &peer_audit_token)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }
    (void)peer_pidversion;
    (void)peer_audit_token;
    if (peer_euid != client->expected_server_euid || peer_pid != client->expected_server_pid ||
        (client->expected_server_pidversion != 0 &&
         peer_pidversion != client->expected_server_pidversion)) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_NOT_AUTHORIZED;
    }

    const mm_surface_capability_reply_message_t *message =
        (const mm_surface_capability_reply_message_t *)storage.bytes;
    if (header->msgh_id != MM_SURFACE_MSG_CAPABILITY_REPLY ||
        message->protocol_version != MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION ||
        message->message_type != MM_SURFACE_MSG_CAPABILITY_REPLY ||
        message->session_nonce != client->session_nonce ||
        message->request_id != expected_request_id ||
        message->status < MM_SURFACE_RESULT_OK ||
        message->status > MM_SURFACE_RESULT_UNSUPPORTED ||
        message->supported_features & ~requested_features) {
        mm_destroy_received_message(&storage, true);
        return MM_SURFACE_RESULT_PROTOCOL_ERROR;
    }

    const mm_surface_result_t status = (mm_surface_result_t)message->status;
    if (status != MM_SURFACE_RESULT_OK) {
        *out_features = 0;
        return status;
    }
    *out_features = message->supported_features;
    return MM_SURFACE_RESULT_OK;
}

static mm_surface_result_t mm_client_negotiate_locked(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    uint64_t *out_features) {
    if (client == NULL || out_features == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    if (client->capabilities_known) {
        *out_features = client->capabilities;
        return MM_SURFACE_RESULT_OK;
    }

    mach_port_t reply_port = MACH_PORT_NULL;
    kern_return_t result = mach_port_allocate(
        mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply_port);
    if (result != KERN_SUCCESS) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    const uint64_t request_id = mm_next_request_id(client);
    mm_surface_capability_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = client->server_port;
    message.header.msgh_local_port = reply_port;
    message.header.msgh_id = MM_SURFACE_MSG_CAPABILITY;
    message.protocol_version = MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_CAPABILITY;
    message.session_nonce = client->session_nonce;
    message.request_id = request_id;
    message.requested_features = MM_SURFACE_FEATURE_REQUEST_CURRENT;

    result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        timeout_ms,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        mm_destroy_receive_port(reply_port, 0);
        return mm_send_result(result);
    }

    uint64_t features = 0;
    const mm_surface_result_t receive_result = mm_client_receive_capability(
        client, reply_port, request_id, timeout_ms,
        MM_SURFACE_FEATURE_REQUEST_CURRENT, &features);
    mm_destroy_receive_port(reply_port, 0);
    if (receive_result != MM_SURFACE_RESULT_OK) {
        return receive_result;
    }

    client->capabilities = features;
    client->capabilities_known = true;
    *out_features = features;
    return MM_SURFACE_RESULT_OK;
}

static mm_surface_result_t mm_client_send_abandon(
    mm_surface_client_t *client,
    uint64_t request_id,
    uint32_t timeout_ms) {
    if (client == NULL || client->server_port == MACH_PORT_NULL ||
        client->session_nonce == 0 || request_id == 0) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_abandon_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_PORT_NONE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = client->server_port;
    message.header.msgh_local_port = MACH_PORT_NULL;
    message.header.msgh_id = MM_SURFACE_MSG_ABANDON;
    message.protocol_version = MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_ABANDON;
    message.session_nonce = client->session_nonce;
    message.request_id = request_id;

    kern_return_t result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        timeout_ms,
        MACH_PORT_NULL);
    return mm_send_result(result);
}

static void mm_client_close_abandon_entry(
    struct mm_surface_abandon_entry *entry) {
    if (entry == NULL || !entry->active) {
        return;
    }
    mm_destroy_receive_port(entry->reply_port, 0);
    memset(entry, 0, sizeof(*entry));
}

static mm_surface_result_t mm_client_record_abandon(
    mm_surface_client_t *client,
    uint64_t request_id,
    mach_port_t reply_port) {
    if (client == NULL || request_id == 0 || reply_port == MACH_PORT_NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    for (size_t index = 0; index < MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER; index++) {
        if (client->abandon_ledger[index].active &&
            client->abandon_ledger[index].request_id == request_id) {
            return MM_SURFACE_RESULT_INTERNAL_ERROR;
        }
    }
    if (client->abandon_count >= MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER) {
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    for (size_t index = 0; index < MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER; index++) {
        if (!client->abandon_ledger[index].active) {
            client->abandon_ledger[index].request_id = request_id;
            client->abandon_ledger[index].reply_port = reply_port;
            client->abandon_ledger[index].active = true;
            client->abandon_count += 1u;
            return MM_SURFACE_RESULT_OK;
        }
    }
    return MM_SURFACE_RESULT_INTERNAL_ERROR;
}

/*
 * A timed-out abandon is deliberately retained with its receive right.  The
 * next request is not allowed to overtake this ledger: doing so could create
 * more producer leases while the prior ownership decision is still unknown.
 */
static mm_surface_result_t mm_client_retry_abandons(
    mm_surface_client_t *client,
    uint32_t timeout_ms) {
    if (client == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    size_t index = 0;
    while (index < MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER) {
        struct mm_surface_abandon_entry *entry = &client->abandon_ledger[index];
        if (!entry->active) {
            index += 1u;
            continue;
        }

        mm_surface_result_t result = mm_client_send_abandon(
            client, entry->request_id, timeout_ms);
        if (result == MM_SURFACE_RESULT_OK || result == MM_SURFACE_RESULT_DISCONNECTED) {
            mm_client_close_abandon_entry(entry);
            if (client->abandon_count > 0) {
                client->abandon_count -= 1u;
            }
            index += 1u;
            continue;
        }
        return result;
    }
    return MM_SURFACE_RESULT_OK;
}

static mm_surface_result_t mm_surface_client_request_impl(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame,
    bool current) {
    if (client == NULL || out_frame == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    memset(out_frame, 0, sizeof(*out_frame));

    mm_surface_result_t operation_result = mm_client_operation_begin(client);
    if (operation_result != MM_SURFACE_RESULT_OK) {
        return operation_result;
    }
    const mm_surface_result_t gate_result =
        mm_client_request_gate_enter(client, current);
    if (gate_result != MM_SURFACE_RESULT_OK) {
        mm_client_operation_end(client);
        return gate_result;
    }

    mm_surface_result_t final_result = MM_SURFACE_RESULT_INTERNAL_ERROR;
    bool request_lock_held = false;
    if (pthread_mutex_lock(&client->request_lock) != 0) {
        mm_client_request_gate_leave(client, current);
        mm_client_operation_end(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }
    request_lock_held = true;

    mm_surface_result_t retry_result = mm_client_retry_abandons(client, timeout_ms);
    if (retry_result != MM_SURFACE_RESULT_OK) {
        final_result = retry_result;
        goto request_done;
    }

    if (current) {
        uint64_t features = 0;
        const mm_surface_result_t negotiation_result =
            mm_client_negotiate_locked(client, timeout_ms, &features);
        if (negotiation_result != MM_SURFACE_RESULT_OK) {
            final_result = negotiation_result;
            goto request_done;
        }
        if ((features & MM_SURFACE_FEATURE_REQUEST_CURRENT) == 0) {
            final_result = MM_SURFACE_RESULT_UNSUPPORTED;
            goto request_done;
        }
    }

    mach_port_t reply_port = MACH_PORT_NULL;
    kern_return_t result = mach_port_allocate(
        mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply_port);
    if (result != KERN_SUCCESS) {
        final_result = MM_SURFACE_RESULT_INTERNAL_ERROR;
        goto request_done;
    }

    uint64_t request_id = mm_next_request_id(client);
    mm_surface_request_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = client->server_port;
    message.header.msgh_local_port = reply_port;
    message.header.msgh_id = current ? MM_SURFACE_MSG_REQUEST_CURRENT : MM_SURFACE_MSG_REQUEST;
    message.protocol_version = current
                                   ? MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION
                                   : MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
    message.message_type = current ? MM_SURFACE_MSG_REQUEST_CURRENT : MM_SURFACE_MSG_REQUEST;
    message.session_nonce = client->session_nonce;
    message.request_id = request_id;

    result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        timeout_ms,
        MACH_PORT_NULL);
    if (result != KERN_SUCCESS) {
        mm_destroy_receive_port(reply_port, 0);
        final_result = mm_send_result(result);
        goto request_done;
    }

    /* The request is now owned by its private receive right. Release the
       shared state lock before waiting so a current request can overtake a
       normal request that is blocked on a static scene. */
    (void)pthread_mutex_unlock(&client->request_lock);
    request_lock_held = false;

    mm_surface_result_t receive_result = mm_client_receive_reply(
        client, reply_port,
        current ? MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION
                : MM_SURFACE_TRANSPORT_PROTOCOL_VERSION,
        request_id,
        timeout_ms, out_frame);

    if (receive_result == MM_SURFACE_RESULT_OK ||
        receive_result == MM_SURFACE_RESULT_NO_FRAME) {
        mm_destroy_receive_port(reply_port, 0);
        final_result = receive_result;
        goto request_done;
    }

    /*
     * No frame escaped this function.  ABANDON is the explicit ownership
     * relinquishment for this path.  Keep the receive right until Mach has
     * accepted the abandon message so a late frame cannot be consumed by a
     * later request or accidentally reach a GPU caller.
     */
    if (pthread_mutex_lock(&client->request_lock) != 0) {
        /* The shared lock is unavailable, so the bounded abandon ledger
           cannot safely take ownership of this right. Close it immediately;
           it is never reusable by a later request, and the producer's own
           bounded timeout remains the cleanup path for the lease. */
        mm_destroy_receive_port(reply_port, 0);
        final_result = MM_SURFACE_RESULT_INTERNAL_ERROR;
        goto request_done;
    }
    request_lock_held = true;

    mm_surface_result_t abandon_result = mm_client_send_abandon(
        client, request_id, timeout_ms);
    if (abandon_result == MM_SURFACE_RESULT_OK ||
        abandon_result == MM_SURFACE_RESULT_DISCONNECTED) {
        mm_destroy_receive_port(reply_port, 0);
        final_result = receive_result;
        goto request_done;
    }

    mm_surface_result_t ledger_result = mm_client_record_abandon(
        client, request_id, reply_port);
    if (ledger_result != MM_SURFACE_RESULT_OK) {
        /* This should be unreachable because requests are back-pressured while
           the bounded ledger is non-empty; never silently discard a live
           receive right if the invariant is violated. */
        final_result = MM_SURFACE_RESULT_INTERNAL_ERROR;
        goto request_done;
    }
    final_result = receive_result;

request_done:
    if (request_lock_held) {
        (void)pthread_mutex_unlock(&client->request_lock);
    }
    mm_client_request_gate_leave(client, current);
    mm_client_operation_end(client);
    return final_result;
}

mm_surface_result_t mm_surface_client_request(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame) {
    return mm_surface_client_request_impl(client, timeout_ms, out_frame, false);
}

mm_surface_result_t mm_surface_client_negotiate(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    uint64_t *out_features) {
    if (client == NULL || out_features == NULL) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }
    *out_features = 0;

    mm_surface_result_t operation_result = mm_client_operation_begin(client);
    if (operation_result != MM_SURFACE_RESULT_OK) {
        return operation_result;
    }
    const mm_surface_result_t gate_result =
        mm_client_request_gate_enter(client, false);
    if (gate_result != MM_SURFACE_RESULT_OK) {
        mm_client_operation_end(client);
        return gate_result;
    }
    if (pthread_mutex_lock(&client->request_lock) != 0) {
        mm_client_request_gate_leave(client, false);
        mm_client_operation_end(client);
        return MM_SURFACE_RESULT_INTERNAL_ERROR;
    }

    mm_surface_result_t result = mm_client_retry_abandons(client, timeout_ms);
    if (result == MM_SURFACE_RESULT_OK) {
        result = mm_client_negotiate_locked(client, timeout_ms, out_features);
    }
    (void)pthread_mutex_unlock(&client->request_lock);
    mm_client_request_gate_leave(client, false);
    mm_client_operation_end(client);
    return result;
}

mm_surface_result_t mm_surface_client_request_current(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame) {
    return mm_surface_client_request_impl(client, timeout_ms, out_frame, true);
}

mm_surface_result_t mm_surface_client_ack(
    mm_surface_client_t *client,
    const mm_surface_metadata_t *metadata,
    uint32_t timeout_ms) {
    if (client == NULL || metadata == NULL || metadata->generation == 0 ||
        metadata->sequence == 0 || metadata->request_id == 0) {
        return MM_SURFACE_RESULT_INVALID_ARGUMENT;
    }

    mm_surface_result_t operation_result = mm_client_operation_begin(client);
    if (operation_result != MM_SURFACE_RESULT_OK) {
        return operation_result;
    }

    mm_surface_ack_message_t message = {0};
    message.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_PORT_NONE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = client->server_port;
    message.header.msgh_local_port = MACH_PORT_NULL;
    message.header.msgh_id = MM_SURFACE_MSG_ACK;
    message.protocol_version = MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_ACK;
    message.session_nonce = client->session_nonce;
    message.request_id = metadata->request_id;
    message.slot = metadata->slot;
    message.generation = metadata->generation;
    message.sequence = metadata->sequence;

    kern_return_t result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        timeout_ms,
        MACH_PORT_NULL);
    mm_surface_result_t send_result = mm_send_result(result);
    mm_client_operation_end(client);
    return send_result;
}

mm_surface_result_t mm_surface_client_abandon(
    mm_surface_client_t *client,
    uint64_t request_id,
    uint32_t timeout_ms) {
    mm_surface_result_t operation_result = mm_client_operation_begin(client);
    if (operation_result != MM_SURFACE_RESULT_OK) {
        return operation_result;
    }
    mm_surface_result_t send_result = mm_client_send_abandon(client, request_id, timeout_ms);
    mm_client_operation_end(client);
    return send_result;
}

bool mm_surface_peer_is_dead(const mm_surface_peer_t *peer) {
    if (peer == NULL || peer->pid <= 0 || peer->pidversion == 0) {
        return false;
    }

    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    audit_token_t token = peer->audit_token;
    errno = 0;
    int result = proc_pidpath_audittoken(&token, path, sizeof(path));
    return result <= 0 && errno == ESRCH;
}

void mm_surface_frame_release(mm_surface_frame_t *frame) {
    if (frame == NULL) {
        return;
    }
    if (frame->surface != NULL) {
        CFRelease(frame->surface);
    }
    memset(frame, 0, sizeof(*frame));
}

const char *mm_surface_result_string(mm_surface_result_t result) {
    switch (result) {
        case MM_SURFACE_RESULT_OK:
            return "ok";
        case MM_SURFACE_RESULT_NO_FRAME:
            return "no-frame";
        case MM_SURFACE_RESULT_TIMEOUT:
            return "timeout";
        case MM_SURFACE_RESULT_INTERRUPTED:
            return "interrupted";
        case MM_SURFACE_RESULT_DISCONNECTED:
            return "disconnected";
        case MM_SURFACE_RESULT_INVALID_ARGUMENT:
            return "invalid-argument";
        case MM_SURFACE_RESULT_NOT_AUTHORIZED:
            return "not-authorized";
        case MM_SURFACE_RESULT_PROTOCOL_ERROR:
            return "protocol-error";
        case MM_SURFACE_RESULT_SERVICE_UNAVAILABLE:
            return "service-unavailable";
        case MM_SURFACE_RESULT_SEND_ERROR:
            return "send-error";
        case MM_SURFACE_RESULT_RECEIVE_ERROR:
            return "receive-error";
        case MM_SURFACE_RESULT_SURFACE_ERROR:
            return "surface-error";
        case MM_SURFACE_RESULT_INTERNAL_ERROR:
            return "internal-error";
        case MM_SURFACE_RESULT_UNSUPPORTED:
            return "unsupported";
    }
    return "unknown";
}
