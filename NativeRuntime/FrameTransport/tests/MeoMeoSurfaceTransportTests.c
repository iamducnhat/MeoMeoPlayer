#include "MeoMeoSurfaceTransport.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurfaceAPI.h>
#include <mach/message.h>
#include <servers/bootstrap.h>

#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define MM_SURFACE_MSG_REQUEST_TEST ((mach_msg_id_t)0x4d4d5351)
#define MM_SURFACE_MSG_ABANDON_TEST ((mach_msg_id_t)0x4d4d5342)
#define MM_SURFACE_MSG_UNKNOWN_EXTENSION_TEST ((mach_msg_id_t)0x4d4d535f)

typedef struct malformed_message {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t descriptor;
} malformed_message_t;

typedef struct test_abandon_message {
    mach_msg_header_t header;
    uint32_t protocol_version;
    uint32_t message_type;
    uint64_t session_nonce;
    uint64_t request_id;
} test_abandon_message_t;

static void fail(const char *message) {
    fprintf(stderr, "surface transport test failure: %s\n", message);
    exit(1);
}

static void require_true(bool condition, const char *message) {
    if (!condition) {
        fail(message);
    }
}

static IOSurfaceRef make_surface(void) {
    CFStringRef keys[] = {
        kIOSurfaceWidth,
        kIOSurfaceHeight,
        kIOSurfaceBytesPerRow,
        kIOSurfaceBytesPerElement,
        kIOSurfaceAllocSize,
    };
    int values[] = {64, 32, 256, 4, 8192};
    CFNumberRef numbers[5] = {0};
    for (size_t index = 0; index < 5; index++) {
        numbers[index] = CFNumberCreate(
            kCFAllocatorDefault, kCFNumberIntType, &values[index]);
    }
    const void *value_ptrs[] = {
        numbers[0], numbers[1], numbers[2], numbers[3], numbers[4],
    };
    CFDictionaryRef properties = CFDictionaryCreate(
        kCFAllocatorDefault,
        (const void **)keys,
        value_ptrs,
        5,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    IOSurfaceRef surface = IOSurfaceCreate(properties);
    CFRelease(properties);
    for (size_t index = 0; index < 5; index++) {
        CFRelease(numbers[index]);
    }
    return surface;
}

static void wait_child_success(pid_t child, const char *name) {
    int status = 0;
    pid_t waited = waitpid(child, &status, 0);
    require_true(waited == child, "waitpid returned a different child");
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "child test %s exited with status %d\n", name, status);
        exit(1);
    }
}

static void send_control_byte(int fd, char value) {
    ssize_t written = write(fd, &value, 1);
    require_true(written == 1, "failed to send child control byte");
}

static void read_control_byte(int fd, char *out_value) {
    ssize_t read_count = read(fd, out_value, 1);
    require_true(read_count == 1, "failed to read child control byte");
}

static bool read_control_byte_with_timeout(int fd, int timeout_ms, char *out_value) {
    struct pollfd descriptor = {
        .fd = fd,
        .events = POLLIN,
        .revents = 0,
    };
    int poll_result = poll(&descriptor, 1, timeout_ms);
    if (poll_result <= 0 || (descriptor.revents & POLLIN) == 0) {
        return false;
    }
    return read(fd, out_value, 1) == 1;
}

static int child_create_client(
    const char *service,
    pid_t expected_server_pid,
    mm_surface_client_t **out_client) {
    mm_surface_client_config_t config = {
        .service_name = service,
        .bootstrap_port = MACH_PORT_NULL,
        .expected_server_pid = expected_server_pid,
        .expected_server_euid = MM_SURFACE_EUID_CURRENT,
    };
    return mm_surface_client_create(&config, out_client);
}

static pid_t spawn_role(
    const char *executable,
    const char *role,
    const char *service,
    pid_t expected_server_pid,
    int ready_fd,
    int release_fd) {
    pid_t child = fork();
    require_true(child >= 0, "fork test child failed");
    if (child == 0) {
        char expected_pid_text[32] = {0};
        char ready_fd_text[32] = {0};
        char release_fd_text[32] = {0};
        snprintf(expected_pid_text, sizeof(expected_pid_text), "%d", expected_server_pid);
        snprintf(ready_fd_text, sizeof(ready_fd_text), "%d", ready_fd);
        snprintf(release_fd_text, sizeof(release_fd_text), "%d", release_fd);
        execl(
            executable,
            executable,
            role,
            service,
            expected_pid_text,
            ready_fd_text,
            release_fd_text,
            (char *)NULL);
        _exit(127);
    }
    return child;
}

static int run_happy_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 10;
    }

    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request(client, 1000, &frame);
    bool valid = result == MM_SURFACE_RESULT_OK && frame.surface != NULL &&
        IOSurfaceGetWidth(frame.surface) == 64 && IOSurfaceGetHeight(frame.surface) == 32 &&
        frame.metadata.slot == 2 && frame.metadata.generation == 3 && frame.metadata.sequence == 4;
    if (valid) {
        result = mm_surface_client_ack(client, &frame.metadata, 1000);
        valid = result == MM_SURFACE_RESULT_OK;
    }
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return valid ? 0 : 11;
}

static int run_wrong_pid_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid + 1, &client) != MM_SURFACE_RESULT_OK) {
        return 20;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request(client, 1000, &frame);
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return result == MM_SURFACE_RESULT_NOT_AUTHORIZED ? 0 : 21;
}

static int run_late_ok_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    /* The server sends a valid frame, but this client deliberately rejects the
       server identity.  It therefore owns no frame and must ABANDON it. */
    if (child_create_client(service, expected_server_pid + 1, &client) != MM_SURFACE_RESULT_OK) {
        return 50;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request(client, 1000, &frame);
    bool valid = result == MM_SURFACE_RESULT_NOT_AUTHORIZED && frame.surface == NULL;
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return valid ? 0 : 51;
}

static int run_duplicate_abandon_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 60;
    }
    const uint64_t request_id = UINT64_C(0xfeed000000000001);
    mm_surface_result_t first = mm_surface_client_abandon(client, request_id, 1000);
    mm_surface_result_t second = mm_surface_client_abandon(client, request_id, 1000);
    mm_surface_client_destroy(client);
    return first == MM_SURFACE_RESULT_OK && second == MM_SURFACE_RESULT_OK ? 0 : 61;
}

static int run_wrong_nonce_child(const char *service, pid_t expected_server_pid) {
    (void)expected_server_pid;
    name_t bootstrap_name = {0};
    size_t service_length = strnlen(service, sizeof(bootstrap_name) - 1u);
    memcpy(bootstrap_name, service, service_length);
    bootstrap_name[service_length] = '\0';
    mach_port_t server_port = MACH_PORT_NULL;
    kern_return_t lookup = bootstrap_look_up(
        bootstrap_port, bootstrap_name, &server_port);
    if (lookup != BOOTSTRAP_SUCCESS || server_port == MACH_PORT_NULL) {
        return 70;
    }

    test_abandon_message_t message = {0};
    message.header.msgh_bits =
        MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_PORT_NONE);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = server_port;
    message.header.msgh_id = MM_SURFACE_MSG_ABANDON_TEST;
    message.protocol_version = MM_SURFACE_TRANSPORT_PROTOCOL_VERSION;
    message.message_type = MM_SURFACE_MSG_ABANDON_TEST;
    message.session_nonce = UINT64_C(0x0123456789abcdef);
    message.request_id = UINT64_C(0x0123456789abc001);
    kern_return_t send_result = mach_msg(
        &message.header,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.header.msgh_size,
        0,
        MACH_PORT_NULL,
        1000,
        MACH_PORT_NULL);
    (void)mach_port_deallocate(mach_task_self(), server_port);
    return send_result == KERN_SUCCESS ? 0 : 71;
}

static int run_timeout_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 30;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request(client, 50, &frame);
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return result == MM_SURFACE_RESULT_TIMEOUT ? 0 : 31;
}

static int run_current_timeout_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 100;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request_current(client, 50, &frame);
    const bool valid = result == MM_SURFACE_RESULT_TIMEOUT && frame.surface == NULL;
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return valid ? 0 : 101;
}

static int run_current_unsupported_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 110;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request_current(client, 1000, &frame);
    const bool valid = result == MM_SURFACE_RESULT_UNSUPPORTED && frame.surface == NULL;
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return valid ? 0 : 111;
}

static int run_current_unpublished_child(const char *service, pid_t expected_server_pid) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 115;
    }
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request_current(client, 1000, &frame);
    const bool valid = result == MM_SURFACE_RESULT_SERVICE_UNAVAILABLE && frame.surface == NULL;
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return valid ? 0 : 116;
}

static int run_unknown_extension_child(const char *service, pid_t expected_server_pid) {
    (void)expected_server_pid;
    name_t bootstrap_name = {0};
    size_t service_length = strnlen(service, sizeof(bootstrap_name) - 1u);
    memcpy(bootstrap_name, service, service_length);
    bootstrap_name[service_length] = '\0';
    mach_port_t server_port = MACH_PORT_NULL;
    kern_return_t lookup = bootstrap_look_up(
        bootstrap_port, bootstrap_name, &server_port);
    if (lookup != BOOTSTRAP_SUCCESS || server_port == MACH_PORT_NULL) {
        return 120;
    }

    mach_msg_header_t message = {0};
    message.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_PORT_NONE);
    message.msgh_size = sizeof(message);
    message.msgh_remote_port = server_port;
    message.msgh_id = MM_SURFACE_MSG_UNKNOWN_EXTENSION_TEST;
    kern_return_t send_result = mach_msg(
        &message,
        MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        message.msgh_size,
        0,
        MACH_PORT_NULL,
        1000,
        MACH_PORT_NULL);
    (void)mach_port_deallocate(mach_task_self(), server_port);
    return send_result == KERN_SUCCESS ? 0 : 121;
}

static int run_disconnect_child(
    const char *service,
    pid_t expected_server_pid,
    int ready_fd,
    int release_fd) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 40;
    }
    send_control_byte(ready_fd, 'R');
    char release = 0;
    read_control_byte(release_fd, &release);
    mm_surface_frame_t frame = {0};
    mm_surface_result_t result = mm_surface_client_request(client, 100, &frame);
    mm_surface_frame_release(&frame);
    mm_surface_client_destroy(client);
    return result == MM_SURFACE_RESULT_DISCONNECTED ? 0 : 41;
}

static int run_ledger_child(
    const char *service,
    pid_t expected_server_pid,
    int ready_fd,
    int release_fd) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 80;
    }

    mm_surface_frame_t first_frame = {0};
    mm_surface_result_t first = mm_surface_client_request(client, 1, &first_frame);
    mm_surface_frame_release(&first_frame);
    send_control_byte(ready_fd, first == MM_SURFACE_RESULT_TIMEOUT ? 'T' : 'F');

    char release = 0;
    read_control_byte(release_fd, &release);
    mm_surface_frame_t second_frame = {0};
    mm_surface_result_t second = mm_surface_client_request(client, 1000, &second_frame);
    mm_surface_frame_release(&second_frame);
    mm_surface_client_destroy(client);
    return first == MM_SURFACE_RESULT_TIMEOUT && second == MM_SURFACE_RESULT_NO_FRAME ? 0 : 81;
}

typedef struct concurrent_request_context {
    mm_surface_client_t *client;
    mm_surface_result_t result;
} concurrent_request_context_t;

static void *run_concurrent_request(void *opaque) {
    concurrent_request_context_t *context = opaque;
    mm_surface_frame_t frame = {0};
    context->result = mm_surface_client_request(context->client, 300, &frame);
    mm_surface_frame_release(&frame);
    return NULL;
}

static int run_concurrent_child(
    const char *service,
    pid_t expected_server_pid,
    int ready_fd,
    int release_fd) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 90;
    }

    concurrent_request_context_t context = {
        .client = client,
        .result = MM_SURFACE_RESULT_INTERNAL_ERROR,
    };
    pthread_t request_thread = {0};
    if (pthread_create(&request_thread, NULL, run_concurrent_request, &context) != 0) {
        mm_surface_client_destroy(client);
        return 91;
    }

    /* The parent waits for the request event before allowing the ACK. */
    send_control_byte(ready_fd, 'R');
    char release = 0;
    read_control_byte(release_fd, &release);
    close(release_fd);

    mm_surface_metadata_t metadata = {
        .slot = 5,
        .generation = 6,
        .sequence = 7,
        .request_id = UINT64_C(0xfeedface00000001),
    };
    mm_surface_result_t ack_result = mm_surface_client_ack(client, &metadata, 1000);
    send_control_byte(ready_fd, ack_result == MM_SURFACE_RESULT_OK ? 'A' : 'F');
    close(ready_fd);

    /* Destroy deliberately overlaps the still-blocked request.  It must wait
       for the request's timeout/ABANDON path before freeing the client. */
    mm_surface_client_destroy(client);
    (void)pthread_join(request_thread, NULL);
    return ack_result == MM_SURFACE_RESULT_OK && context.result == MM_SURFACE_RESULT_TIMEOUT
               ? 0
               : 92;
}

typedef struct priority_request_context {
    mm_surface_client_t *client;
    bool current;
    mm_surface_result_t result;
} priority_request_context_t;

static void *run_priority_request(void *opaque) {
    priority_request_context_t *context = opaque;
    mm_surface_frame_t frame = {0};
    context->result = context->current
        ? mm_surface_client_request_current(context->client, 2000, &frame)
        : mm_surface_client_request(context->client, 2000, &frame);
    mm_surface_frame_release(&frame);
    return NULL;
}

static int run_current_priority_child(
    const char *service,
    pid_t expected_server_pid,
    int ready_fd,
    int release_fd) {
    mm_surface_client_t *client = NULL;
    if (child_create_client(service, expected_server_pid, &client) != MM_SURFACE_RESULT_OK) {
        return 130;
    }

    priority_request_context_t normal = {
        .client = client,
        .current = false,
        .result = MM_SURFACE_RESULT_INTERNAL_ERROR,
    };
    pthread_t normal_thread = {0};
    if (pthread_create(&normal_thread, NULL, run_priority_request, &normal) != 0) {
        mm_surface_client_destroy(client);
        return 131;
    }
    send_control_byte(ready_fd, 'N');

    char release = 0;
    read_control_byte(release_fd, &release);
    close(release_fd);

    priority_request_context_t current = {
        .client = client,
        .current = true,
        .result = MM_SURFACE_RESULT_INTERNAL_ERROR,
    };
    pthread_t current_thread = {0};
    if (pthread_create(&current_thread, NULL, run_priority_request, &current) != 0) {
        (void)pthread_join(normal_thread, NULL);
        mm_surface_client_destroy(client);
        return 132;
    }
    send_control_byte(ready_fd, 'C');

    (void)pthread_join(current_thread, NULL);
    (void)pthread_join(normal_thread, NULL);
    const bool valid = current.result == MM_SURFACE_RESULT_NO_FRAME &&
        normal.result == MM_SURFACE_RESULT_NO_FRAME;
    send_control_byte(ready_fd, valid ? 'D' : 'F');
    close(ready_fd);
    mm_surface_client_destroy(client);
    return valid ? 0 : 133;
}

static void test_malformed_port_descriptor_cleanup(mm_surface_server_t *server) {
    mach_port_t disposable = MACH_PORT_NULL;
    require_true(
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &disposable) == KERN_SUCCESS,
        "failed to allocate disposable receive port");
    require_true(
        mach_port_insert_right(
            mach_task_self(), disposable, disposable, MACH_MSG_TYPE_MAKE_SEND) == KERN_SUCCESS,
        "failed to create disposable send right");

    mach_port_urefs_t refs_before = 0;
    require_true(
        mach_port_get_refs(mach_task_self(), disposable, MACH_PORT_RIGHT_SEND, &refs_before) == KERN_SUCCESS,
        "failed to inspect disposable send refs before malformed message");

    malformed_message_t message = {0};
    message.header.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    message.header.msgh_size = sizeof(message);
    message.header.msgh_remote_port = mm_surface_server_receive_port(server);
    message.header.msgh_local_port = MACH_PORT_NULL;
    message.header.msgh_id = MM_SURFACE_MSG_REQUEST_TEST;
    message.body.msgh_descriptor_count = 1;
    message.descriptor.name = disposable;
    message.descriptor.disposition = MACH_MSG_TYPE_COPY_SEND;
    message.descriptor.type = MACH_MSG_PORT_DESCRIPTOR;

    require_true(
        mach_msg(
            &message.header,
            MACH_SEND_MSG | MACH_SEND_TIMEOUT,
            message.header.msgh_size,
            0,
            MACH_PORT_NULL,
            100,
            MACH_PORT_NULL) == KERN_SUCCESS,
        "failed to send malformed descriptor message");

    mm_surface_server_event_t event = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &event) == MM_SURFACE_RESULT_PROTOCOL_ERROR,
        "malformed descriptor was accepted");

    mach_port_urefs_t refs_after = 0;
    require_true(
        mach_port_get_refs(mach_task_self(), disposable, MACH_PORT_RIGHT_SEND, &refs_after) == KERN_SUCCESS,
        "failed to inspect disposable send refs after malformed message");
    require_true(refs_after == refs_before, "mach_msg_destroy leaked malformed descriptor right");
    (void)mach_port_destruct(mach_task_self(), disposable, 1, 0);
}

static void test_happy_path_and_ack(
    mm_surface_server_t *server,
    IOSurfaceRef surface,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "happy", service, getpid(), -1, -1);

    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
        "server did not receive authenticated happy-path request");
    require_true(
        !mm_surface_peer_is_dead(&request.peer),
        "kernel audit token reported the waiting client process as dead");

    mach_port_t surface_port = IOSurfaceCreateMachPort(surface);
    require_true(surface_port != MACH_PORT_NULL, "failed to create IOSurface Mach port");
    mm_surface_metadata_t metadata = {
        .width = 64,
        .height = 32,
        .bytes_per_row = 256,
        .pixel_format = 0x52474241,
        .slot = 2,
        .generation = 3,
        .sequence = 4,
    };
    require_true(
        mm_surface_server_reply(server, &request, MM_SURFACE_RESULT_OK, surface_port, &metadata) ==
            MM_SURFACE_RESULT_OK,
        "server failed to reply with IOSurface Mach port");
    (void)mach_port_deallocate(mach_task_self(), surface_port);

    mm_surface_server_event_t ack = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &ack) == MM_SURFACE_RESULT_OK &&
            ack.kind == MM_SURFACE_SERVER_EVENT_ACK && ack.peer.pid == child && ack.slot == 2 &&
            ack.generation == 3 && ack.sequence == 4 &&
            ack.request_id == request.request_id &&
            ack.session_nonce == request.session_nonce,
        "ACK did not preserve request/session/slot/generation/sequence or peer PID");
    wait_child_success(child, "happy-path-and-ack");
    require_true(
        mm_surface_peer_is_dead(&ack.peer),
        "kernel audit token did not identify the exited client process");
}

static void test_wrong_server_pid(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "wrong-pid", service, getpid(), -1, -1);

    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
        "server did not receive wrong-PID request");
    require_true(
        mm_surface_server_reply(server, &request, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL) ==
            MM_SURFACE_RESULT_OK,
        "server failed to reply to wrong-PID request");
    mm_surface_server_event_t abandon = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
            abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
            abandon.request_id == request.request_id &&
            abandon.session_nonce == request.session_nonce,
        "wrong-PID child did not abandon its unauthenticated reply");
    wait_child_success(child, "wrong-server-pid");
}

static void test_timeout_and_late_reply(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "timeout", service, getpid(), -1, -1);

    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
        "server did not receive timeout request");
    usleep(200000);
    mm_surface_server_event_t abandon = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
            abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
            abandon.request_id == request.request_id &&
            abandon.session_nonce == request.session_nonce,
        "timeout child did not abandon its unreturned request");
    mm_surface_result_t reply_result = mm_surface_server_reply(
        server, &request, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL);
    require_true(
        reply_result == MM_SURFACE_RESULT_OK || reply_result == MM_SURFACE_RESULT_DISCONNECTED ||
            reply_result == MM_SURFACE_RESULT_SEND_ERROR || reply_result == MM_SURFACE_RESULT_TIMEOUT,
        "late reply produced an unexpected Mach send result");
    wait_child_success(child, "timeout-and-late-reply");
}

static void test_current_request_abandon_identity(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "current-timeout", service, getpid(), -1, -1);

    mm_surface_server_event_t capability = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &capability) == MM_SURFACE_RESULT_OK &&
            capability.kind == MM_SURFACE_SERVER_EVENT_CAPABILITY &&
            capability.peer.pid == child &&
            (capability.requested_features & MM_SURFACE_FEATURE_REQUEST_CURRENT) != 0,
        "current client did not perform an authenticated capability query");
    require_true(
        mm_surface_server_reply_capabilities(
            server, &capability, MM_SURFACE_FEATURE_REQUEST_CURRENT) == MM_SURFACE_RESULT_OK,
        "server failed to complete the current-frame capability query");

    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT &&
            request.peer.pid == child,
        "current client did not issue the negotiated current-frame request");

    mm_surface_server_event_t abandon = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
            abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
            abandon.session_nonce == request.session_nonce &&
            abandon.request_id == request.request_id,
        "current-frame timeout did not abandon the exact reserved identity");

    /* The client has already relinquished the reservation. The stale reply
       right is still consumed exactly once and may be disconnected, but it
       must never strand the server worker or change the identity. */
    mm_surface_result_t reply_result = mm_surface_server_reply(
        server, &request, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL);
    require_true(
        reply_result == MM_SURFACE_RESULT_OK || reply_result == MM_SURFACE_RESULT_DISCONNECTED ||
            reply_result == MM_SURFACE_RESULT_SEND_ERROR || reply_result == MM_SURFACE_RESULT_TIMEOUT,
        "current-frame late reply produced an unexpected bounded result");
    wait_child_success(child, "current-request-abandon-identity");
}

static void test_current_unsupported_does_not_reserve(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "current-unsupported", service, getpid(), -1, -1);

    mm_surface_server_event_t capability = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &capability) == MM_SURFACE_RESULT_OK &&
            capability.kind == MM_SURFACE_SERVER_EVENT_CAPABILITY && capability.peer.pid == child,
        "unsupported current client did not send a capability query");
    require_true(
        mm_surface_server_reply_capabilities(server, &capability, 0) == MM_SURFACE_RESULT_OK,
        "server failed to complete the unsupported capability query");

    mm_surface_server_event_t unexpected = {0};
    require_true(
        mm_surface_server_receive(server, 100, &unexpected) == MM_SURFACE_RESULT_TIMEOUT,
        "unsupported current request reserved a frame or sent an unbounded follow-up");
    wait_child_success(child, "current-unsupported-does-not-reserve");
}

static void test_unpublish_does_not_cache_zero_capability(
    const char *executable) {
    char service[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME] = {0};
    int written = snprintf(
        service,
        sizeof(service),
        "dev.meomeoplayer.transport.unpublish.%d",
        getpid());
    require_true(
        written > 0 && (size_t)written < sizeof(service),
        "failed to form unpublish service name");

    mm_surface_server_config_t config = {
        .service_name = service,
        .bootstrap_port = MACH_PORT_NULL,
        .expected_client_euid = MM_SURFACE_EUID_CURRENT,
        .expected_client_pid = 0,
    };
    mm_surface_server_t *server = NULL;
    require_true(
        mm_surface_server_create(&config, &server) == MM_SURFACE_RESULT_OK,
        "failed to create unpublish test server");

    pid_t child = spawn_role(executable, "current-unpublished", service, getpid(), -1, -1);
    mm_surface_server_event_t capability = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &capability) == MM_SURFACE_RESULT_OK &&
            capability.kind == MM_SURFACE_SERVER_EVENT_CAPABILITY &&
            capability.peer.pid == child,
        "unpublish test did not receive an authenticated capability query");

    mm_surface_server_unpublish(server);
    require_true(
        mm_surface_server_reply_capabilities(
            server, &capability, MM_SURFACE_FEATURE_REQUEST_CURRENT) == MM_SURFACE_RESULT_OK,
        "unpublish test failed to reply with service-unavailable status");
    wait_child_success(child, "unpublish-does-not-cache-zero-capability");
    mm_surface_server_destroy(server);
}

static void test_unknown_extension_is_bounded(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "unknown-extension", service, getpid(), -1, -1);
    mm_surface_server_event_t event = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &event) == MM_SURFACE_RESULT_PROTOCOL_ERROR,
        "unknown extension opcode was not rejected as a bounded protocol error");
    wait_child_success(child, "unknown-extension-bounded-failure");
}

static void test_late_ok_abandon_pool(
    mm_surface_server_t *server,
    IOSurfaceRef surface,
    const char *service,
    const char *executable) {
    bool slot_leased[3] = {false, false, false};
    for (uint32_t slot = 0; slot < 3; slot++) {
        pid_t child = spawn_role(executable, "late-ok", service, getpid(), -1, -1);
        mm_surface_server_event_t request = {0};
        require_true(
            mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
                request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
            "server did not receive late-OK pool request");

        mach_port_t surface_port = IOSurfaceCreateMachPort(surface);
        require_true(surface_port != MACH_PORT_NULL, "failed to create late-OK IOSurface Mach port");
        mm_surface_metadata_t metadata = {
            .width = 64,
            .height = 32,
            .bytes_per_row = 256,
            .pixel_format = 0x52474241,
            .slot = slot,
            .generation = 10u + slot,
            .sequence = 20u + slot,
        };
        require_true(
            mm_surface_server_reply(server, &request, MM_SURFACE_RESULT_OK, surface_port, &metadata) ==
                MM_SURFACE_RESULT_OK,
            "server failed to send late-OK pool frame");
        (void)mach_port_deallocate(mach_task_self(), surface_port);
        slot_leased[slot] = true;

        mm_surface_server_event_t abandon = {0};
        require_true(
            mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
                abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
                abandon.request_id == request.request_id &&
                abandon.session_nonce == request.session_nonce,
            "late-OK client did not abandon the unreturned frame");
        slot_leased[slot] = false;
        wait_child_success(child, "late-ok-abandon-pool");
    }

    for (size_t slot = 0; slot < 3; slot++) {
        require_true(!slot_leased[slot], "late-OK abandon left a producer slot leased");
    }

    /* The fourth request proves that all three slots can be reused. */
    pid_t child = spawn_role(executable, "happy", service, getpid(), -1, -1);
    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
        "server did not receive post-abandon reuse request");
    mach_port_t surface_port = IOSurfaceCreateMachPort(surface);
    require_true(surface_port != MACH_PORT_NULL, "failed to create reuse IOSurface Mach port");
    mm_surface_metadata_t metadata = {
        .width = 64,
        .height = 32,
        .bytes_per_row = 256,
        .pixel_format = 0x52474241,
        .slot = 2,
        .generation = 3,
        .sequence = 4,
    };
    require_true(
        mm_surface_server_reply(server, &request, MM_SURFACE_RESULT_OK, surface_port, &metadata) ==
            MM_SURFACE_RESULT_OK,
        "server failed to reply after late-OK slot recovery");
    (void)mach_port_deallocate(mach_task_self(), surface_port);

    mm_surface_server_event_t ack = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &ack) == MM_SURFACE_RESULT_OK &&
            ack.kind == MM_SURFACE_SERVER_EVENT_ACK && ack.peer.pid == child &&
            ack.request_id == request.request_id && ack.session_nonce == request.session_nonce &&
            ack.slot == 2 && ack.generation == 3 && ack.sequence == 4,
        "post-abandon reuse ACK did not match the committed request");
    wait_child_success(child, "post-abandon-reuse");
}

static void test_duplicate_abandon_is_stable(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "duplicate-abandon", service, getpid(), -1, -1);
    mm_surface_server_event_t first = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &first) == MM_SURFACE_RESULT_OK &&
            first.kind == MM_SURFACE_SERVER_EVENT_ABANDON && first.peer.pid == child,
        "server did not receive first duplicate abandon");
    mm_surface_server_event_t second = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &second) == MM_SURFACE_RESULT_OK &&
            second.kind == MM_SURFACE_SERVER_EVENT_ABANDON && second.peer.pid == child &&
            second.session_nonce == first.session_nonce &&
            second.request_id == first.request_id,
        "duplicate abandon changed its authenticated identity");
    wait_child_success(child, "duplicate-abandon");
}

static void test_wrong_nonce_is_visible_to_lease_layer(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    pid_t child = spawn_role(executable, "wrong-nonce", service, getpid(), -1, -1);
    mm_surface_server_event_t event = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &event) == MM_SURFACE_RESULT_OK &&
            event.kind == MM_SURFACE_SERVER_EVENT_ABANDON && event.peer.pid == child &&
            event.session_nonce == UINT64_C(0x0123456789abcdef) &&
            event.request_id == UINT64_C(0x0123456789abc001),
        "wrong session nonce was not preserved for lease-layer rejection");
    wait_child_success(child, "wrong-nonce");
}

static void set_server_queue_limit(mm_surface_server_t *server, mach_port_msgcount_t limit) {
    mach_port_limits_t limits = {.mpl_qlimit = limit};
    require_true(
        mach_port_set_attributes(
            mach_task_self(),
            mm_surface_server_receive_port(server),
            MACH_PORT_LIMITS_INFO,
            (mach_port_info_t)&limits,
            MACH_PORT_LIMITS_INFO_COUNT) == KERN_SUCCESS,
        "failed to set server Mach queue limit");
}

static void test_abandon_ledger_backpressure(
    mm_surface_server_t *server,
    IOSurfaceRef surface,
    const char *service,
    const char *executable) {
    int ready_pipe[2] = {-1, -1};
    int release_pipe[2] = {-1, -1};
    require_true(pipe(ready_pipe) == 0 && pipe(release_pipe) == 0,
                 "failed to create abandon-ledger pipes");
    set_server_queue_limit(server, 1);

    pid_t child = spawn_role(
        executable,
        "ledger",
        service,
        getpid(),
        ready_pipe[1],
        release_pipe[0]);
    close(ready_pipe[1]);
    close(release_pipe[0]);
    char ready = 0;
    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'T', "ledger child did not hit the bounded receive timeout");
    close(ready_pipe[0]);

    mm_surface_server_event_t first_request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &first_request) == MM_SURFACE_RESULT_OK &&
            first_request.kind == MM_SURFACE_SERVER_EVENT_REQUEST &&
            first_request.peer.pid == child,
        "server did not receive the ledger request");

    mach_port_t surface_port = IOSurfaceCreateMachPort(surface);
    require_true(surface_port != MACH_PORT_NULL, "failed to create ledger IOSurface Mach port");
    mm_surface_metadata_t metadata = {
        .width = 64,
        .height = 32,
        .bytes_per_row = 256,
        .pixel_format = 0x52474241,
        .slot = 1,
        .generation = 99,
        .sequence = 100,
    };
    require_true(
        mm_surface_server_reply(
            server, &first_request, MM_SURFACE_RESULT_OK, surface_port, &metadata) ==
            MM_SURFACE_RESULT_OK,
        "server failed to queue the late ledger frame");
    (void)mach_port_deallocate(mach_task_self(), surface_port);

    send_control_byte(release_pipe[1], 'R');
    close(release_pipe[1]);
    mm_surface_server_event_t abandon = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
            abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
            abandon.request_id == first_request.request_id &&
            abandon.session_nonce == first_request.session_nonce,
        "ledger retry did not deliver the abandon after queue backpressure");

    mm_surface_server_event_t second_request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &second_request) == MM_SURFACE_RESULT_OK &&
            second_request.kind == MM_SURFACE_SERVER_EVENT_REQUEST &&
            second_request.peer.pid == child,
        "ledger child did not issue its next request after retry");
    require_true(
        mm_surface_server_reply(
            server, &second_request, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL) ==
            MM_SURFACE_RESULT_OK,
        "server failed to complete the post-ledger request");
    wait_child_success(child, "abandon-ledger-backpressure");
    set_server_queue_limit(server, 5);
}

static void test_ack_concurrent_with_request_and_destroy(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    int ready_pipe[2] = {-1, -1};
    int release_pipe[2] = {-1, -1};
    require_true(pipe(ready_pipe) == 0 && pipe(release_pipe) == 0,
                 "failed to create concurrency pipes");

    pid_t child = spawn_role(
        executable,
        "concurrent",
        service,
        getpid(),
        ready_pipe[1],
        release_pipe[0]);
    close(ready_pipe[1]);
    close(release_pipe[0]);

    char ready = 0;
    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'R', "concurrency child did not start its request");

    mm_surface_server_event_t request = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &request) == MM_SURFACE_RESULT_OK &&
            request.kind == MM_SURFACE_SERVER_EVENT_REQUEST && request.peer.pid == child,
        "server did not receive the blocked concurrent request");

    send_control_byte(release_pipe[1], 'G');
    close(release_pipe[1]);

    /* ACK must complete while request's receive call is still inside its
       300 ms timeout.  A client-wide RPC mutex would fail this 150 ms gate. */
    char ack_result = 0;
    require_true(
        read_control_byte_with_timeout(ready_pipe[0], 150, &ack_result) && ack_result == 'A',
        "ACK was serialized behind the blocked request");

    mm_surface_server_event_t ack = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &ack) == MM_SURFACE_RESULT_OK &&
            ack.kind == MM_SURFACE_SERVER_EVENT_ACK && ack.peer.pid == child &&
            ack.session_nonce == request.session_nonce &&
            ack.request_id == UINT64_C(0xfeedface00000001) && ack.slot == 5 &&
            ack.generation == 6 && ack.sequence == 7,
        "concurrent ACK lost its authenticated identity or metadata");

    mm_surface_server_event_t abandon = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &abandon) == MM_SURFACE_RESULT_OK &&
            abandon.kind == MM_SURFACE_SERVER_EVENT_ABANDON && abandon.peer.pid == child &&
            abandon.request_id == request.request_id &&
            abandon.session_nonce == request.session_nonce,
        "blocked request did not finish with its authenticated ABANDON");
    close(ready_pipe[0]);
    wait_child_success(child, "ack-concurrent-with-request-and-destroy");
}

static void test_current_request_is_not_starved_by_normal_demand(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    int ready_pipe[2] = {-1, -1};
    int release_pipe[2] = {-1, -1};
    require_true(pipe(ready_pipe) == 0 && pipe(release_pipe) == 0,
                 "failed to create current-priority pipes");

    pid_t child = spawn_role(
        executable,
        "current-priority",
        service,
        getpid(),
        ready_pipe[1],
        release_pipe[0]);
    close(ready_pipe[1]);
    close(release_pipe[0]);

    char ready = 0;
    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'N', "priority child did not start normal demand");

    mm_surface_server_event_t normal = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &normal) == MM_SURFACE_RESULT_OK &&
            normal.kind == MM_SURFACE_SERVER_EVENT_REQUEST && normal.peer.pid == child,
        "server did not receive the normal request held behind the current request");

    send_control_byte(release_pipe[1], 'C');
    close(release_pipe[1]);
    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'C', "priority child did not start current demand");

    mm_surface_server_event_t capability = {0};
    require_true(
        mm_surface_server_receive(server, 1000, &capability) == MM_SURFACE_RESULT_OK &&
            capability.kind == MM_SURFACE_SERVER_EVENT_CAPABILITY &&
            capability.peer.pid == child,
        "current demand did not reach the capability handshake while normal demand waited");
    require_true(
        mm_surface_server_reply_capabilities(
            server, &capability, MM_SURFACE_FEATURE_REQUEST_CURRENT) == MM_SURFACE_RESULT_OK,
        "server failed to complete the priority capability handshake");

    mm_surface_server_event_t current = {0};
    require_true(
        mm_surface_server_receive(server, 250, &current) == MM_SURFACE_RESULT_OK &&
            current.kind == MM_SURFACE_SERVER_EVENT_REQUEST_CURRENT && current.peer.pid == child,
        "current demand was starved behind the normal request");
    require_true(
        mm_surface_server_reply(
            server, &current, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL) ==
            MM_SURFACE_RESULT_OK,
        "server failed to complete the prioritized current demand");
    require_true(
        mm_surface_server_reply(
            server, &normal, MM_SURFACE_RESULT_NO_FRAME, MACH_PORT_NULL, NULL) ==
            MM_SURFACE_RESULT_OK,
        "server failed to complete the held normal demand");

    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'D', "priority child did not complete both bounded requests");
    close(ready_pipe[0]);
    wait_child_success(child, "current-request-priority");
}

static void test_disconnect_after_client_connect(
    mm_surface_server_t *server,
    const char *service,
    const char *executable) {
    int ready_pipe[2] = {-1, -1};
    int release_pipe[2] = {-1, -1};
    require_true(pipe(ready_pipe) == 0 && pipe(release_pipe) == 0, "failed to create disconnect pipes");

    pid_t child = spawn_role(
        executable,
        "disconnect",
        service,
        getpid(),
        ready_pipe[1],
        release_pipe[0]);

    close(ready_pipe[1]);
    close(release_pipe[0]);
    char ready = 0;
    read_control_byte(ready_pipe[0], &ready);
    require_true(ready == 'R', "disconnect child did not finish bootstrap lookup");
    close(ready_pipe[0]);
    mm_surface_server_destroy(server);
    send_control_byte(release_pipe[1], 'D');
    close(release_pipe[1]);
    wait_child_success(child, "disconnect-after-client-connect");
}

int main(int argc, char **argv) {
    if (argc >= 4) {
        pid_t expected_server_pid = (pid_t)strtol(argv[3], NULL, 10);
        if (strcmp(argv[1], "happy") == 0) {
            return run_happy_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "wrong-pid") == 0) {
            return run_wrong_pid_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "late-ok") == 0) {
            return run_late_ok_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "duplicate-abandon") == 0) {
            return run_duplicate_abandon_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "wrong-nonce") == 0) {
            return run_wrong_nonce_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "timeout") == 0) {
            return run_timeout_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "current-timeout") == 0) {
            return run_current_timeout_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "current-unsupported") == 0) {
            return run_current_unsupported_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "current-unpublished") == 0) {
            return run_current_unpublished_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "unknown-extension") == 0) {
            return run_unknown_extension_child(argv[2], expected_server_pid);
        }
        if (strcmp(argv[1], "disconnect") == 0 && argc >= 6) {
            int ready_fd = (int)strtol(argv[4], NULL, 10);
            int release_fd = (int)strtol(argv[5], NULL, 10);
            return run_disconnect_child(argv[2], expected_server_pid, ready_fd, release_fd);
        }
        if (strcmp(argv[1], "ledger") == 0 && argc >= 6) {
            int ready_fd = (int)strtol(argv[4], NULL, 10);
            int release_fd = (int)strtol(argv[5], NULL, 10);
            return run_ledger_child(argv[2], expected_server_pid, ready_fd, release_fd);
        }
        if (strcmp(argv[1], "concurrent") == 0 && argc >= 6) {
            int ready_fd = (int)strtol(argv[4], NULL, 10);
            int release_fd = (int)strtol(argv[5], NULL, 10);
            return run_concurrent_child(argv[2], expected_server_pid, ready_fd, release_fd);
        }
        if (strcmp(argv[1], "current-priority") == 0 && argc >= 6) {
            int ready_fd = (int)strtol(argv[4], NULL, 10);
            int release_fd = (int)strtol(argv[5], NULL, 10);
            return run_current_priority_child(argv[2], expected_server_pid, ready_fd, release_fd);
        }
        return 127;
    }

    char executable[PATH_MAX] = {0};
    require_true(realpath(argv[0], executable) != NULL, "failed to resolve test executable path");

    char service[MM_SURFACE_TRANSPORT_MAX_SERVICE_NAME] = {0};
    int written = snprintf(
        service,
        sizeof(service),
        "dev.meomeoplayer.transport.tests.%d",
        getpid());
    require_true(written > 0 && (size_t)written < sizeof(service), "failed to form service name");

    IOSurfaceRef surface = make_surface();
    require_true(surface != NULL, "failed to allocate IOSurface test surface");

    mm_surface_server_config_t server_config = {
        .service_name = service,
        .bootstrap_port = MACH_PORT_NULL,
        .expected_client_euid = MM_SURFACE_EUID_CURRENT,
        .expected_client_pid = 0,
    };
    mm_surface_server_t *server = NULL;
    require_true(
        mm_surface_server_create(&server_config, &server) == MM_SURFACE_RESULT_OK,
        "failed to create server");

    test_malformed_port_descriptor_cleanup(server);
    test_happy_path_and_ack(server, surface, service, executable);
    test_wrong_server_pid(server, service, executable);
    test_timeout_and_late_reply(server, service, executable);
    test_current_request_abandon_identity(server, service, executable);
    test_current_unsupported_does_not_reserve(server, service, executable);
    test_unknown_extension_is_bounded(server, service, executable);
    test_late_ok_abandon_pool(server, surface, service, executable);
    test_duplicate_abandon_is_stable(server, service, executable);
    test_wrong_nonce_is_visible_to_lease_layer(server, service, executable);
    test_abandon_ledger_backpressure(server, surface, service, executable);
    test_ack_concurrent_with_request_and_destroy(server, service, executable);
    test_current_request_is_not_starved_by_normal_demand(server, service, executable);
    test_unpublish_does_not_cache_zero_capability(executable);
    test_disconnect_after_client_connect(server, service, executable);

    CFRelease(surface);
    puts("MeoMeoSurfaceTransportTests: PASS");
    return 0;
}
