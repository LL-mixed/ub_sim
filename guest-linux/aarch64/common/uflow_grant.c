/*
 * Simulator-only object-session adapter. The SDK owns the real transaction.
 * A private virtio channel carries metadata to the QEMU process that owns
 * this guest's CPU window. No object data or token value crosses it.
 */
#include "components/mem_service/mem_service_client.h"
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/if_alg.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int port = -1;
static uint64_t active;
static char digest[65];

static void hex(char *out, const unsigned char *in, size_t count)
{
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < count; ++i) {
        out[2 * i] = digits[in[i] >> 4];
        out[2 * i + 1] = digits[in[i] & 15];
    }
    out[2 * count] = 0;
}

static int sha256(const char *text, char *out)
{
    struct sockaddr_alg sa = {
        .salg_family = AF_ALG, .salg_type = "hash", .salg_name = "sha256"
    };
    unsigned char hash[32];
    size_t n = strlen(text);
    int fd = socket(AF_ALG, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int op = bind(fd, (struct sockaddr *)&sa, sizeof(sa)) ? -1 : accept(fd, NULL, NULL);
    close(fd);
    if (op < 0) return -1;
    int ok = send(op, text, n, 0) == (ssize_t)n &&
             read(op, hash, sizeof(hash)) == (ssize_t)sizeof(hash);
    close(op);
    if (!ok) return -1;
    hex(out, hash, sizeof(hash));
    return 0;
}

/* Once a request has left the guest a missing ACK is indeterminate.
 * Never grant access, release a holder, or retry a store on that path. */
static void fail(const char *stage)
{
    fprintf(stderr, "UFLOW_GRANT stage=%s status=unknown errno=%d\n", stage, errno);
    _Exit(74);
}

static void exchange(const char *message, const char *phase)
{
    struct pollfd p = { .fd = port, .events = POLLIN };
    char ack[96] = {0}, expected[96];
    size_t n = strlen(message);
    int len = snprintf(expected, sizeof(expected), "OK %s %s\n", phase, digest);
    if (len <= 0 || len >= (int)sizeof(expected) ||
        write(port, message, n) != (ssize_t)n) fail("send");
    for (int done = 0; done < len; ) {
        if (poll(&p, 1, 20000) != 1 || !(p.revents & POLLIN)) fail("timeout");
        ssize_t got = read(port, ack + done, len - done);
        if (got <= 0) fail("receipt");
        done += got;
    }
    if (memcmp(ack, expected, len)) fail("binding");
}

static void begin(const struct mem_service_client *client,
                  const struct mem_service_client_allocation *a,
                  const struct mem_service_client_object_mapping *m,
                  const struct mem_service_client_mapping_lifecycle *life)
{
    struct mem_service_client_mapping_transaction txn = {0};
    enum mem_service_wire_status status;
    char desc[193], desc_hash[65], request[512], identity[512], op[96];
    char mode = m->flags & MEM_SERVICE_CLIENT_MAP_WRITE ? 'W' : 'R';
    if (active || !life->pending || life->terminal_action ||
        life->transaction.state != 2 || !life->transaction.mapping_id ||
        m->generation != a->generation || strcmp(m->key, a->key) ||
        !m->binding.mapped || !a->provider_backed || a->descriptor_len != 96 ||
        !m->len || m->len != a->size_bytes || (uintptr_t)m->base != a->address ||
        strcmp(life->session_id, "client-1") || strcmp(a->home_node, "guest-node-0"))
        fail("mapping");
    snprintf(op, sizeof(op), "%s-grant", life->operation_id);
    if (mem_service_client_mapping_transition(client, m->key, life->session_id,
            m->generation, life->transaction.mapping_id, MEM_SERVICE_CLIENT_MAPPING_INSPECT,
            op, &txn, &status) || status != MEM_SERVICE_WIRE_STATUS_OK ||
        txn.state != 2 || txn.generation != m->generation ||
        txn.mapping_id != life->transaction.mapping_id) fail("inspect");
    hex(desc, a->descriptor, a->descriptor_len);
    if (sha256(desc, desc_hash)) fail("descriptor");
    int n = snprintf(identity, sizeof(identity),
        "v1/%s/%s/%s/%" PRIu64 "/%" PRIu64 "/%" PRIu64 "/%" PRIu64
        "/%c/%" PRIu64 "/%s", m->key, life->session_id, life->operation_id,
        txn.mapping_id, m->generation, a->version, a->provider_incarnation,
        mode, m->len, desc_hash);
    if (n <= 0 || n >= (int)sizeof(identity) || sha256(identity, digest)) fail("identity");
    /* Redact the last 4 bytes (the GSVA token value) before sending. */
    desc[184] = 0;
    n = snprintf(request, sizeof(request), "BEGIN %c %" PRIu64 " %" PRIu64
        " %" PRIu64 " %s %s %s\n", mode, txn.mapping_id, m->generation, m->len,
        desc, desc_hash, digest);
    if (n <= 0 || n >= (int)sizeof(request)) fail("request");
    port = open("/dev/vport0p1", O_RDWR | O_CLOEXEC | O_NONBLOCK);
    if (port < 0) fail("port");
    exchange(request, "BEGIN");
    active = txn.mapping_id;
    printf("UFLOW_GRANT mode=%c mapping=%" PRIu64 " generation=%" PRIu64
           " length=%" PRIu64 " status=active\n", mode, active, m->generation, m->len);
}

extern __typeof__(mem_service_client_map_managed_allocation)
    __real_mem_service_client_map_managed_allocation;
extern __typeof__(mem_service_client_unmap_managed_allocation)
    __real_mem_service_client_unmap_managed_allocation;

int __wrap_mem_service_client_map_managed_allocation(
    const struct mem_service_client *client,
    const struct mem_service_provider_channel *channel,
    const struct mem_service_client_allocation *allocation,
    const char *session_id, const char *operation_id, uint64_t flags,
    struct mem_service_client_object_mapping *mapping,
    struct mem_service_client_mapping_lifecycle *life,
    enum mem_service_wire_status *status)
{
    int rc = __real_mem_service_client_map_managed_allocation(
        client, channel, allocation, session_id, operation_id, flags,
        mapping, life, status);
    if (!rc && getenv("UB_SIM_UFLOW_GRANTS")) {
        begin(client, allocation, mapping, life);
    }
    return rc;
}

int __wrap_mem_service_client_unmap_managed_allocation(
    const struct mem_service_client *client,
    const struct mem_service_provider_channel *channel,
    struct mem_service_client_object_mapping *mapping,
    struct mem_service_client_mapping_lifecycle *life,
    enum mem_service_wire_status *status)
{
    if (active) {
        char end[80];
        if (life->transaction.mapping_id != active || life->transaction.state != 2)
            fail("unmap");
        snprintf(end, sizeof(end), "END %s\n", digest);
        exchange(end, "END");
        close(port);
        port = -1;
        printf("UFLOW_GRANT mapping=%" PRIu64 " status=drained\n", active);
        active = 0;
    }
    return __real_mem_service_client_unmap_managed_allocation(
        client, channel, mapping, life, status);
}
