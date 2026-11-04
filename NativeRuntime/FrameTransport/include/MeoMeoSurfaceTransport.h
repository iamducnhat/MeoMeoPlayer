#ifndef MEO_MEO_SURFACE_TRANSPORT_H
#define MEO_MEO_SURFACE_TRANSPORT_H

/*
 * Cross-process IOSurface transport for the native display path.
 *
 * The transport deliberately moves an IOSurface Mach send right rather than
 * an IOSurfaceID.  The engine owns EGL/GPU synchronization and decides when a
 * surface is ready.  This API only carries the already-ready surface and
 * bounded lease messages between the engine process and the macOS host.
 *
 * The API is C-compatible so it can be used by gfxstream's C++ worker and by
 * Swift through the CMeoMeoSurfaceTransport module.  It is macOS-only and is
 * built against the repository's macOS 27 deployment target.
 */

#include <IOSurface/IOSurfaceRef.h>
#include <mach/mach.h>
#include <sys/types.h>

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MM_SURFACE_TRANSPORT_PROTOCOL_VERSION 2u
/* Extension messages are negotiated explicitly and never reinterpret v2. */
#define MM_SURFACE_TRANSPORT_EXTENSION_PROTOCOL_VERSION 3u
#define MM_SURFACE_FEATURE_REQUEST_CURRENT UINT64_C(1)
#define MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME 128u
#define MM_SURFACE_TRANSPORT_MAX_MESSAGE_SIZE 512u
#define MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER 3u

/* A caller may use this value to request the current process euid. */
#define MM_SURFACE_EUID_CURRENT ((uid_t)-1)

typedef enum mm_surface_result {
    MM_SURFACE_RESULT_OK = 0,
    MM_SURFACE_RESULT_NO_FRAME = 1,
    MM_SURFACE_RESULT_TIMEOUT = 2,
    MM_SURFACE_RESULT_INTERRUPTED = 3,
    MM_SURFACE_RESULT_DISCONNECTED = 4,
    MM_SURFACE_RESULT_INVALID_ARGUMENT = 5,
    MM_SURFACE_RESULT_NOT_AUTHORIZED = 6,
    MM_SURFACE_RESULT_PROTOCOL_ERROR = 7,
    MM_SURFACE_RESULT_SERVICE_UNAVAILABLE = 8,
    MM_SURFACE_RESULT_SEND_ERROR = 9,
    MM_SURFACE_RESULT_RECEIVE_ERROR = 10,
    MM_SURFACE_RESULT_SURFACE_ERROR = 11,
    MM_SURFACE_RESULT_INTERNAL_ERROR = 12,
    /* The peer completed extension negotiation without this feature bit. */
    MM_SURFACE_RESULT_UNSUPPORTED = 13,
} mm_surface_result_t;

typedef enum mm_surface_server_event_kind {
    MM_SURFACE_SERVER_EVENT_NONE = 0,
    MM_SURFACE_SERVER_EVENT_REQUEST = 1,
    MM_SURFACE_SERVER_EVENT_ACK = 2,
    MM_SURFACE_SERVER_EVENT_ABANDON = 3,
    MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT = 4,
    MM_SURFACE_SERVER_EVENT_CAPABILITY = 5,
} mm_surface_server_event_kind_t;

/*
 * Metadata is intentionally value-only.  No IOSurfaceID crosses the process
 * boundary; the surface itself is carried by a Mach port descriptor.
 */
typedef struct mm_surface_metadata {
    uint32_t width;
    uint32_t height;
    uint32_t bytes_per_row;
    uint32_t pixel_format;
    uint32_t slot;
    uint32_t reserved;
    uint64_t generation;
    uint64_t sequence;
    /* Filled by the transport from the request that returned this surface. */
    uint64_t request_id;
} mm_surface_metadata_t;

typedef struct mm_surface_server_config {
    /* Runtime-generated, unpredictable bootstrap service token/UUID. */
    const char *service_name;
    /* MACH_PORT_NULL means the process bootstrap port. */
    mach_port_t bootstrap_port;
    /* MM_SURFACE_EUID_CURRENT means geteuid(). */
    uid_t expected_client_euid;
    /*
     * 0 accepts any PID with the expected euid.  When set, this PID is
     * authenticated on frame requests, ACK, and ABANDON events; the server must
     * use mm_surface_server_event_t.peer before releasing a matching lease.
     */
    pid_t expected_client_pid;
    /* 0 accepts any process generation for expected_client_pid. */
    uint32_t expected_client_pidversion;
} mm_surface_server_config_t;

typedef struct mm_surface_client_config {
    /* The exact runtime-generated service token used by the server. */
    const char *service_name;
    /* MACH_PORT_NULL means the process bootstrap port. */
    mach_port_t bootstrap_port;
    /* Replies must be sent by this engine PID.  Zero is rejected. */
    pid_t expected_server_pid;
    /* MM_SURFACE_EUID_CURRENT means geteuid(). */
    uid_t expected_server_euid;
    /* 0 accepts any process generation for expected_server_pid. */
    uint32_t expected_server_pidversion;
} mm_surface_client_config_t;

typedef struct mm_surface_request_identity {
    uint64_t session_nonce;
    uint64_t request_id;
} mm_surface_request_identity_t;

typedef struct mm_surface_peer {
    uid_t euid;
    pid_t pid;
    uint32_t pidversion;
    /* Kernel-provided identity captured from the Mach audit trailer. */
    audit_token_t audit_token;
} mm_surface_peer_t;

/*
 * A server event is owned by the caller after mm_surface_server_receive()
 * returns.  A REQUEST contains one send-once reply right.  Passing the event
 * to mm_surface_server_reply() consumes that right and clears reply_port;
 * each event can be replied to at most once.  ACK and ABANDON have no reply
 * right; the engine worker must match their session nonce, request ID, peer,
 * slot, generation, and sequence against its own lease table.
 */
typedef struct mm_surface_server_event {
    mm_surface_server_event_kind_t kind;
    mm_surface_peer_t peer;
    uint64_t session_nonce;
    uint64_t request_id;
    /* Requested extension bits for CAPABILITY events; zero otherwise. */
    uint64_t requested_features;
    uint32_t slot;
    uint32_t reserved;
    uint64_t generation;
    uint64_t sequence;
    mach_port_t reply_port;
} mm_surface_server_event_t;

/*
 * Returned frame owns both an IOSurface retain and the lease metadata.  The
 * host must call mm_surface_client_ack() only after its Metal command buffer
 * has finished using the surface, then call mm_surface_frame_release().
 */
typedef struct mm_surface_frame {
    IOSurfaceRef surface;
    mm_surface_metadata_t metadata;
    uint64_t request_id;
} mm_surface_frame_t;

typedef struct mm_surface_server mm_surface_server_t;
typedef struct mm_surface_client mm_surface_client_t;

/* Server lifecycle and worker-side message operations. */
mm_surface_result_t mm_surface_server_create(
    const mm_surface_server_config_t *config,
    mm_surface_server_t **out_server);

/*
 * Removes the bootstrap publication while keeping the receive right alive
 * until the worker has stopped. Existing clients holding the old send right
 * receive a bounded service-unavailable capability reply instead of a
 * transient zero-feature response. Idempotent; the final destroy still owns
 * the receive right and server allocation.
 */
void mm_surface_server_unpublish(mm_surface_server_t *server);

void mm_surface_server_destroy(mm_surface_server_t *server);

mach_port_t mm_surface_server_receive_port(const mm_surface_server_t *server);

/*
 * timeout_ms is bounded by the caller.  A timeout returns
 * MM_SURFACE_RESULT_TIMEOUT.  Malformed or unauthorized messages are
 * destroyed (including any received rights) and return a protocol/auth error.
 * An older peer that sends an unknown extension opcode therefore gets a
 * bounded MM_SURFACE_RESULT_PROTOCOL_ERROR; it is never left with a pending
 * demand or an unbounded receive.
 */
mm_surface_result_t mm_surface_server_receive(
    mm_surface_server_t *server,
    uint32_t timeout_ms,
    mm_surface_server_event_t *out_event);

/*
 * surface_send_right is borrowed.  The message uses COPY_SEND, so the caller
 * retains its right and may deallocate it after this function returns.  The
 * event's send-once reply right is consumed regardless of send success and
 * the event is cleared to prevent stale or duplicate replies.
 *
 * Pass MACH_PORT_NULL with MM_SURFACE_RESULT_NO_FRAME to reply without a
 * surface when the producer has no ready slot before the request deadline.
 */
mm_surface_result_t mm_surface_server_reply(
    mm_surface_server_t *server,
    mm_surface_server_event_t *event,
    mm_surface_result_t status,
    mach_port_t surface_send_right,
    const mm_surface_metadata_t *metadata);

/* Completes an authenticated v3 capability query. The event is consumed. */
mm_surface_result_t mm_surface_server_reply_capabilities(
    mm_surface_server_t *server,
    mm_surface_server_event_t *event,
    uint64_t supported_features);

/* Client lifecycle and bounded request/lease operations. */
mm_surface_result_t mm_surface_client_create(
    const mm_surface_client_config_t *config,
    mm_surface_client_t **out_client);

void mm_surface_client_destroy(mm_surface_client_t *client);

/*
 * Requests use a fresh receive right and one send-once reply right every time.
 * A failed receive is followed by a bounded ABANDON before the reply right is
 * destroyed.  If that send is temporarily back-pressured, the receive right
 * remains in a ledger capped at MM_SURFACE_TRANSPORT_MAX_ABANDON_LEDGER and
 * later requests are blocked until it can be abandoned.
 *
 * One client permits at most one concurrent normal request and one concurrent
 * current-frame request. A current-frame request may run while a normal
 * request is waiting for its private reply right; later normal requests wait
 * until both have completed. This prevents the continuously refreshed normal
 * demand loop from starving the one-shot current-frame repaint. Shared ledger
 * and capability state remain serialized by the internal request lock. ACK and
 * explicit ABANDON calls may run concurrently with those requests because they
 * only read immutable client identity and server-port state and send one
 * bounded Mach message.
 * The client object must remain alive until every operation returns.  Destroy
 * marks the client closed, rejects new operations, waits for active calls to
 * finish, then releases its Mach rights and memory.
 */
mm_surface_result_t mm_surface_client_request(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame);

/*
 * Negotiates explicit v3 extensions. A peer that does not answer a valid
 * capability query is never treated as supporting an extension.
 */
mm_surface_result_t mm_surface_client_negotiate(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    uint64_t *out_features);

/*
 * Requests one current frame through the authenticated v3 extension. This
 * does not fall back to the ordinary v2 request when unsupported.
 */
mm_surface_result_t mm_surface_client_request_current(
    mm_surface_client_t *client,
    uint32_t timeout_ms,
    mm_surface_frame_t *out_frame);

/*
 * ACK is one-way and bounded.  The server authenticates the ACK's audit
 * euid/PID/process-generation against mm_surface_server_config_t and exposes
 * that authenticated peer in the resulting ACK event.  It releases the
 * producer's slot lease only after the caller has finished all GPU use of
 * frame->surface.  metadata->request_id is retained from the frame reply and
 * is included in the ACK without changing this function's signature.
 */
mm_surface_result_t mm_surface_client_ack(
    mm_surface_client_t *client,
    const mm_surface_metadata_t *metadata,
    uint32_t timeout_ms);

/*
 * Explicitly relinquishes a request for which the client did not return a
 * frame to its caller and will never submit that frame to Metal/GPU.  This is
 * the timeout/error counterpart of ACK.  It is idempotent on the server and
 * must never be called after mm_surface_client_request() returned OK.
 *
 * The client keeps the request's reply receive right until this bounded send
 * succeeds.  If the send times out, the request remains in the client's
 * bounded abandon ledger and is retried before another frame request.
 */
mm_surface_result_t mm_surface_client_abandon(
    mm_surface_client_t *client,
    uint64_t request_id,
    uint32_t timeout_ms);

/*
 * Returns true only when the kernel can prove that this exact audit-token
 * process instance no longer exists.  A matching numeric PID, kill(pid, 0),
 * or an unavailable proc query is not sufficient for lease reclamation.
 */
bool mm_surface_peer_is_dead(const mm_surface_peer_t *peer);

void mm_surface_frame_release(mm_surface_frame_t *frame);

/* Test/diagnostic helpers; no IOSurface IDs are exposed. */
const char *mm_surface_result_string(mm_surface_result_t result);

#ifdef __cplusplus
}
#endif

#endif /* MEO_MEO_SURFACE_TRANSPORT_H */
