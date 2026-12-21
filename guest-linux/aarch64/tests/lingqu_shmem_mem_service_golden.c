/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "components/mem_service/lingqu_object_service.h"
#include "components/mem_service/mem_service.h"
#include "components/mem_service/mem_service_client.h"
#include "lingqu_shmem_mem_service_backend.h"
#include "lingqu_shmem_pto.h"
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
#include "components/mem_service/mem_service_mapping_owner.h"
#endif

#define CHECK(condition)                                                    \
    do {                                                                    \
        if (!(condition)) {                                                 \
            fprintf(stderr, "check failed line=%d: %s\n", __LINE__,      \
                    #condition);                                            \
            return 1;                                                       \
        }                                                                   \
    } while (0)

struct fake_backend {
    uint8_t payload[4096];
    uint64_t next_offset;
    uint32_t acquire_count;
    uint32_t acquire_local_count;
    uint32_t acquire_local_kv_count;
    int kv_error;
    uint32_t release_count;
    int release_error;
    int acquire_error;
    bool invalid_binding;
    unsigned managed_acquire_count;
};

static int fake_acquire(
    void *backend_context,
    const struct mem_service_object_payload_view *view,
    struct lingqu_shmem_mem_service_region_binding *binding_out)
{
    struct fake_backend *backend = backend_context;

    if (!backend || !view || !binding_out ||
        view->data != backend->payload + view->backing_offset) {
        return -EINVAL;
    }
    backend->acquire_count++;
    *binding_out = (struct lingqu_shmem_mem_service_region_binding) {
        .region = {
            .mapped_addr = backend->payload,
            .mapped_length = sizeof(backend->payload),
            .ub_gm_addr = UINT64_C(0x200000),
            .opaque_mapping_ref = UINT64_C(0x703),
        },
        .object_byte_offset = view->backing_offset,
        .backend_lease = backend,
    };
    if (backend->invalid_binding) binding_out->region.ub_gm_addr = 0;
    return backend->acquire_error;
}

static int fake_release(void *backend_context, void *backend_lease)
{
    struct fake_backend *backend = backend_context;

    if (!backend || backend_lease != backend) {
        return -EINVAL;
    }
    backend->release_count++;
    return backend->release_error;
}

static int fake_acquire_local(
    void *backend_context,
    uint64_t bytes,
    uint64_t align,
    struct lingqu_shmem_mem_service_region_binding *binding_out,
    struct lingqu_shmem_mem_service_local_buffer *buffer_out)
{
    struct fake_backend *backend = backend_context;
    uint64_t offset;

    if (!backend || !binding_out || !buffer_out || bytes == 0 || align == 0) {
        return -EINVAL;
    }
    offset = (backend->next_offset + align - 1) & ~(align - 1);
    if (offset > sizeof(backend->payload) ||
        bytes > sizeof(backend->payload) - offset) {
        return -ENOSPC;
    }
    backend->next_offset = offset + bytes;
    backend->acquire_local_count++;
    *binding_out = (struct lingqu_shmem_mem_service_region_binding) {
        .region = {
            .mapped_addr = backend->payload,
            .mapped_length = sizeof(backend->payload),
            .ub_gm_addr = UINT64_C(0x200000),
            .opaque_mapping_ref = UINT64_C(0x704),
        },
        .object_byte_offset = offset,
        .backend_lease = backend,
    };
    *buffer_out = (struct lingqu_shmem_mem_service_local_buffer) {
        .data = backend->payload + offset,
        .len = bytes,
        .backing_offset = offset,
        .owner_node = 2,
    };
    if (backend->invalid_binding) binding_out->region.ub_gm_addr = 0;
    return backend->acquire_error;
}

static int fake_acquire_local_kv(
    void *backend_context, uint64_t bytes, uint64_t align,
    struct lingqu_shmem_mem_service_region_binding *binding_out,
    struct lingqu_shmem_mem_service_local_buffer *buffer_out)
{
    struct fake_backend *backend = backend_context;
    (void)align;
    backend->acquire_local_kv_count++;
    if (backend->kv_error) return backend->kv_error;
    return fake_acquire_local(backend_context, bytes, 256, binding_out, buffer_out);
}

static int fake_acquire_managed(void *backend_context,
    const struct mem_service_client_object_mapping *mapping, uint64_t access,
    struct lingqu_shmem_mem_service_region_binding *binding)
{
    struct fake_backend *backend = backend_context;
    if (!mapping || !binding || !access) return -EINVAL;
    ++backend->managed_acquire_count;
    *binding = (struct lingqu_shmem_mem_service_region_binding) {
        .region = {.mapped_addr = mapping->base, .mapped_length = mapping->len,
                   .ub_gm_addr = 0x300000, .opaque_mapping_ref = 0x705},
        .backend_lease = backend,
    };
    if (backend->invalid_binding) binding->region.mapped_addr = backend->payload;
    return backend->acquire_error;
}

static const struct lingqu_shmem_mem_service_backend_ops fake_ops = {
    .acquire = fake_acquire,
    .acquire_local = fake_acquire_local,
    .acquire_local_kv = fake_acquire_local_kv,
    .release = fake_release,
    .acquire_managed = fake_acquire_managed,
};

static int test_managed_view_attachment(void)
{
    struct fake_backend backend = {0};
    struct mem_service_provider provider = {0};
    struct mem_service_client_object_mapping mapping = {
        .key = "managed-object", .generation = 7, .base = backend.payload + 128,
        .len = 64, .flags = MEM_SERVICE_CLIENT_MAP_READ,
        .binding = {.owner = &provider, .mapped = true,
                    .mapping = {.handle = 17, .base = backend.payload + 128, .len = 64}},
    };
    struct mem_service_client_mapping_lifecycle lifecycle = {
        .operation_id = "map-operation", .session_id = "client-session", .pending = true,
        .transaction = {.mapping_id = 11, .generation = 7, .state = 2},
    };
    struct lingqu_shmem_memref_spec spec = {
        .byte_offset = 16, .byte_length = 48, .rank = 1, .dtype = 0,
        .access = LINGQU_SHMEM_ACCESS_READ, .shape = {12}, .strides = {1},
    };
    struct lingqu_shmem_mem_service_context *context = NULL;
    struct lingqu_shmem_mem_service_lease *lease = NULL;
    struct lingqu_shmem_memref *memref = NULL;
    CHECK(!lingqu_shmem_mem_service_context_create_for_backend(&fake_ops, &backend, false, &context));
    CHECK(!lingqu_shmem_mem_service_acquire_managed(context, &mapping, &lifecycle, &spec, &memref, &lease));
    CHECK(lease && memref && backend.managed_acquire_count == 1 && !backend.acquire_count);
    CHECK(!lingqu_shmem_mem_service_release(lease));
    lease = NULL; memref = NULL;
    for (unsigned fault = 0; fault < 9; ++fault) {
        struct mem_service_client_object_mapping changed = mapping;
        struct mem_service_client_mapping_lifecycle changed_lifecycle = lifecycle;
        struct lingqu_shmem_memref_spec changed_spec = spec;
        if (fault == 0) changed.generation++;
        if (fault == 1) changed_lifecycle.pending = false;
        if (fault == 2) changed_lifecycle.transaction.state = 3;
        if (fault == 3) changed.binding.mapping.base = backend.payload;
        if (fault == 4) changed.binding.mapping.len--;
        if (fault == 5) changed_spec.access = LINGQU_SHMEM_ACCESS_WRITE;
        if (fault == 6) changed_spec.byte_offset = UINT64_MAX;
        if (fault == 7) changed_lifecycle.terminal_action = MEM_SERVICE_CLIENT_MAPPING_FINISH;
        if (fault == 8) memset(changed.key, 'x', sizeof(changed.key));
        CHECK(lingqu_shmem_mem_service_acquire_managed(context, &changed, &changed_lifecycle,
              &changed_spec, &memref, &lease) != 0);
        CHECK(!lease && !memref && backend.managed_acquire_count == 1 && !backend.acquire_count);
    }
    backend.invalid_binding = true;
    backend.release_error = -EIO;
    CHECK(lingqu_shmem_mem_service_acquire_managed(context, &mapping, &lifecycle,
          &spec, &memref, &lease) == -ESTALE);
    CHECK(lease && !memref && lingqu_shmem_mem_service_active_leases(context) == 1);
    backend.release_error = 0;
    CHECK(!lingqu_shmem_mem_service_release(lease));
    CHECK(!lingqu_shmem_mem_service_close(context));
    struct lingqu_shmem_mem_service_backend_ops legacy_only = fake_ops;
    legacy_only.acquire_managed = NULL;
    CHECK(!lingqu_shmem_mem_service_context_create_for_backend(&legacy_only, &backend, false, &context));
    CHECK(lingqu_shmem_mem_service_acquire_managed(context, &mapping, &lifecycle,
          &spec, &memref, &lease) == -EOPNOTSUPP);
    CHECK(!lease && !memref);
    CHECK(!lingqu_shmem_mem_service_close(context));
    struct lingqu_shmem_mem_service_backend_ops managed_only = fake_ops;
    managed_only.acquire = NULL;
    backend.invalid_binding = false;
    CHECK(!lingqu_shmem_mem_service_context_create_for_backend(&managed_only, &backend, false, &context));
    CHECK(!lingqu_shmem_mem_service_acquire_managed(context, &mapping, &lifecycle,
          &spec, &memref, &lease));
    CHECK(lease && memref);
    CHECK(!lingqu_shmem_mem_service_release(lease));
    CHECK(!lingqu_shmem_mem_service_close(context));
    return 0;
}

#ifdef LINGQU_SHMEM_MANAGED_MAPPING
static unsigned owner_unmaps, owner_releases;

int mem_service_client_mapping_transition(
    const struct mem_service_client *client, const char *key, const char *session,
    uint64_t generation, uint64_t id, enum mem_service_client_mapping_action action,
    const char *operation, struct mem_service_client_mapping_transaction *out,
    enum mem_service_wire_status *status)
{
    (void)client; (void)key; (void)session; (void)operation;
    CHECK(action == MEM_SERVICE_CLIENT_MAPPING_INSPECT);
    *out = (struct mem_service_client_mapping_transaction){
        .mapping_id = id, .generation = generation, .state = 2,
    };
    *status = MEM_SERVICE_WIRE_STATUS_OK;
    return 0;
}

int mem_service_client_unmap_managed_allocation(
    const struct mem_service_client *client, const struct mem_service_provider_channel *channel,
    struct mem_service_client_object_mapping *mapping,
    struct mem_service_client_mapping_lifecycle *lifecycle,
    enum mem_service_wire_status *status)
{
    (void)client; (void)channel;
    ++owner_unmaps;
    mapping->binding.mapped = false;
    lifecycle->pending = false;
    *status = MEM_SERVICE_WIRE_STATUS_OK;
    return 0;
}

int mem_service_client_release_object(
    const struct mem_service_client *client, const char *key, const char *operation,
    const char *session, bool has_generation, uint64_t generation,
    struct mem_service_client_allocation *out, enum mem_service_wire_status *status)
{
    (void)client; (void)operation; (void)session;
    CHECK(has_generation && owner_unmaps == 1);
    ++owner_releases;
    memset(out, 0, sizeof(*out));
    snprintf(out->key, sizeof(out->key), "%s", key);
    out->generation = generation;
    *status = MEM_SERVICE_WIRE_STATUS_OK;
    return 0;
}

static int test_owned_attachment(void)
{
    struct fake_backend backend = {0};
    const struct mem_service_provider_ops provider_ops = {0};
    struct mem_service_provider provider = {
        .ops = &provider_ops, .state = MEM_SERVICE_PROVIDER_STATE_READY,
        .capabilities = MEM_SERVICE_PROVIDER_CAP_PEER_MAPPING,
    };
    struct mem_service_provider_channel channel = {
        .provider = &provider, .required_capabilities = MEM_SERVICE_PROVIDER_CAP_PEER_MAPPING,
    };
    struct mem_service_client client = {.connect_spec = "unix:/fixture"};
    struct mem_service_client_object_mapping mapping = {
        .key = "owned-object", .generation = 7, .base = backend.payload + 128,
        .len = 64, .flags = MEM_SERVICE_CLIENT_MAP_READ,
        .binding = {.owner = &provider, .mapped = true,
                    .mapping = {.handle = 17, .base = backend.payload + 128, .len = 64}},
    };
    struct mem_service_client_mapping_lifecycle lifecycle = {
        .operation_id = "owned-map", .session_id = "client", .pending = true,
        .transaction = {.mapping_id = 11, .generation = 7, .state = 2},
    };
    struct lingqu_shmem_memref_spec spec = {
        .byte_offset = 16, .byte_length = 48, .rank = 1, .dtype = 0,
        .access = LINGQU_SHMEM_ACCESS_READ, .shape = {12}, .strides = {1},
    };
    struct mem_service_access_domain *domain;
    struct mem_service_mapping_owner *owner;
    struct mem_service_mapping_owner_stats stats;
    struct lingqu_shmem_mem_service_context *context;
    struct lingqu_shmem_mem_service_lease *lease;
    struct lingqu_shmem_memref *memref;
    enum mem_service_wire_status status;
    CHECK(!mem_service_access_domain_create(&client, &channel, &domain));
    CHECK(!mem_service_mapping_owner_adopt(domain, &mapping, &lifecycle,
                                          "owned-release", 8, &owner, &status));
    CHECK(!lingqu_shmem_mem_service_context_create_for_backend(&fake_ops, &backend, false, &context));
    for (unsigned fault = 0; fault < 5; ++fault) {
        struct lingqu_shmem_memref_spec changed = spec;
        if (fault == 0) changed.access = LINGQU_SHMEM_ACCESS_WRITE;
        if (fault == 1) changed.byte_offset = UINT64_MAX;
        if (fault == 2) changed.rank = 0;
        backend.invalid_binding = fault == 3;
        backend.acquire_error = fault == 4 ? -EIO : 0;
        backend.release_error = -EAGAIN;
        CHECK(lingqu_shmem_mem_service_acquire_owned(context, owner, &changed, &memref, &lease));
        CHECK(!memref);
        CHECK(!mem_service_mapping_owner_inspect(owner, &stats));
        CHECK(stats.compute_pins == (fault < 2 ? 0 : 1));
        if (fault < 2) CHECK(!lease);
        else {
            CHECK(lease && lingqu_shmem_mem_service_active_leases(context) == 1);
            CHECK(lingqu_shmem_mem_service_lease_begin(lease, 99) == -EINVAL);
            CHECK(lingqu_shmem_mem_service_release(lease) == -EAGAIN);
            backend.release_error = 0;
            CHECK(!lingqu_shmem_mem_service_release(lease));
        }
    }
    backend.acquire_error = backend.release_error = 0;
    backend.invalid_binding = false;
    CHECK(!lingqu_shmem_mem_service_acquire_owned(context, owner, &spec, &memref, &lease));
    CHECK(lease && memref && !owner_unmaps && !owner_releases);
    CHECK(!lingqu_shmem_mem_service_lease_begin(lease, 91));
    unsigned releases = backend.release_count;
    CHECK(lingqu_shmem_mem_service_release(lease) == -EBUSY);
    CHECK(backend.release_count == releases);
    CHECK(lingqu_shmem_mem_service_lease_complete(lease, 92) == -ESTALE);
    CHECK(mem_service_mapping_owner_close(owner, &status) == -EBUSY);
    CHECK(!mem_service_mapping_owner_inspect(owner, &stats));
    CHECK(stats.closing && stats.compute_pins == 1 && stats.in_flight_pins == 1);
    CHECK(!owner_unmaps && !owner_releases);
    CHECK(!lingqu_shmem_mem_service_lease_complete(lease, 91));
    CHECK(lingqu_shmem_mem_service_lease_complete(lease, 91) == -ESTALE);
    backend.release_error = -EIO;
    CHECK(lingqu_shmem_mem_service_release(lease) == -EIO);
    CHECK(!mem_service_mapping_owner_inspect(owner, &stats));
    CHECK(stats.compute_pins == 1 && !stats.in_flight_pins);
    CHECK(lingqu_shmem_mem_service_lease_begin(lease, 99) == -EINVAL);
    CHECK(mem_service_mapping_owner_close(owner, &status) == -EBUSY);
    backend.release_error = 0;
    CHECK(!lingqu_shmem_mem_service_release(lease));
    CHECK(!mem_service_mapping_owner_close(owner, &status));
    CHECK(owner_unmaps == 1 && owner_releases == 1);
    CHECK(!lingqu_shmem_mem_service_close(context));
    CHECK(!mem_service_mapping_owner_destroy(owner));
    CHECK(!mem_service_access_domain_destroy(domain));
    return 0;
}
#endif

int main(void)
{
    struct fake_backend backend = { 0 };
    struct mem_service_object_payload_view view = {
        .len = 64,
        .checksum = UINT64_C(0x1122334455667788),
        .owner_node = 1,
        .payload_kind = 6,
        .backing_offset = 128,
        .object_ref = {
            .magic = LINGQU_OBJECT_REF_MAGIC,
            .layout_version = LINGQU_OBJECT_REF_LAYOUT_VERSION,
            .object_kind = 6,
            .state = LINGQU_OBJECT_STATE_COMMITTED_WIRE,
            .owner_entity = 1,
            .producer_entity = 0,
            .object_version = 9,
            .key_hash = UINT64_C(0x99887766),
            .payload_offset = 128,
            .payload_bytes = 64,
            .payload_checksum = UINT64_C(0x1122334455667788),
        },
    };
    struct lingqu_shmem_memref_spec spec = {
        .byte_length = 64,
        .rank = 1,
        .dtype = 0,
        .access = LINGQU_SHMEM_ACCESS_READ,
        .shape = { 16 },
        .strides = { 1 },
    };
    struct lingqu_shmem_mem_service_context *context = NULL;
    struct lingqu_shmem_mem_service_lease *lease = NULL;
    struct lingqu_shmem_mem_service_local_buffer local_buffer;
    struct lingqu_shmem_memref *memref = NULL;
    struct lingqu_shmem_pto_memref_arg arg = { 0 };
    struct lingqu_shmem_pto_request request = {
        .op_id = 1,
        .request_id = 2,
        .callable_id = 3,
        .artifact_fingerprint = 4,
        .requester_cna = 5,
        .memrefs = &arg,
        .memref_count = 1,
    };
    struct lingqu_shmem_pto_inflight *inflight = NULL;
    struct lingqu_shmem_pto_wire_result wire_result;
    LingquPtoDispatchSlotV2 slot;
    LingquShmemMemrefV1 *wire_memref;
    uint8_t metadata[512] = { 0 };

    view.data = backend.payload + view.backing_offset;
    CHECK(lingqu_shmem_mem_service_context_create_for_backend(
              &fake_ops, &backend, false, &context) == 0);
    CHECK(lingqu_shmem_mem_service_acquire(
              context, &view, &spec, &memref, &lease) == 0);
    CHECK(memref != NULL);
    CHECK(lease != NULL);
    CHECK(backend.acquire_count == 1);
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 1);
    CHECK(lingqu_shmem_mem_service_close(context) == -EBUSY);

    arg.memref = memref;
    arg.arg_index = 0;
    CHECK(lingqu_shmem_pto_dispatch_prepare(
              &request, metadata, sizeof(metadata), UINT64_C(0x100000),
              &slot, &wire_result, &inflight) == 0);
    wire_memref = (LingquShmemMemrefV1 *)(
        metadata + sizeof(LingquPtoDispatchControlV2));
    CHECK(wire_memref->opaque_mapping_ref == UINT64_C(0x703));
    CHECK(wire_memref->ub_gm_addr == UINT64_C(0x200000));
    CHECK(wire_memref->byte_offset == 128);
    CHECK(wire_memref->byte_length == 64);
    CHECK(lingqu_shmem_mem_service_release(lease) == -EBUSY);
    CHECK(backend.release_count == 0);
    lingqu_shmem_pto_dispatch_finish(inflight);
    inflight = NULL;
    CHECK(lingqu_shmem_mem_service_release(lease) == 0);
    lease = NULL;
    memref = NULL;
    CHECK(backend.release_count == 1);
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 0);

    memset(&local_buffer, 0, sizeof(local_buffer));
    CHECK(lingqu_shmem_mem_service_acquire_local(
              context, &spec, &memref, &local_buffer, &lease) == 0);
    CHECK(backend.acquire_local_count == 1);
    CHECK(local_buffer.data == backend.payload + local_buffer.backing_offset);
    CHECK(local_buffer.len == spec.byte_length);
    CHECK(local_buffer.owner_node == 2);
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 1);
    CHECK(lingqu_shmem_mem_service_release(lease) == 0);
    lease = NULL;
    memref = NULL;
    CHECK(backend.release_count == 2);
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 0);

    view.object_ref.state = LINGQU_OBJECT_STATE_PENDING_WIRE;
    CHECK(lingqu_shmem_mem_service_acquire(
              context, &view, &spec, &memref, &lease) == -EINVAL);
    CHECK(backend.acquire_count == 1);
    view.object_ref.state = LINGQU_OBJECT_STATE_COMMITTED_WIRE;
    spec.byte_offset = 32;
    CHECK(lingqu_shmem_mem_service_acquire(
              context, &view, &spec, &memref, &lease) == -EINVAL);
    CHECK(backend.acquire_count == 1);
    CHECK(lingqu_shmem_mem_service_close(context) == 0);

    struct lingqu_shmem_mem_service_backend_ops no_kv_ops = fake_ops;
    no_kv_ops.acquire_local_kv = NULL;
    spec.byte_offset = 0;
    CHECK(lingqu_shmem_mem_service_context_create_for_backend(
              &no_kv_ops, &backend, false, &context) == 0);
    CHECK(lingqu_shmem_mem_service_acquire_local_kv(
              context, &spec, &memref, &local_buffer, &lease) == -EOPNOTSUPP);
    CHECK(!memref && !lease && !local_buffer.data);
    CHECK(backend.acquire_local_count == 1);
    CHECK(lingqu_shmem_mem_service_close(context) == 0);

    /* Failed release keeps the owner even after memref/region destruction. */
    CHECK(lingqu_shmem_mem_service_context_create_for_backend(
              &fake_ops, &backend, false, &context) == 0);
    CHECK(lingqu_shmem_mem_service_acquire(
              context, &view, &spec, &memref, &lease) == 0);
    backend.release_error = -EIO;
    CHECK(lingqu_shmem_mem_service_release(lease) == -EIO);
    memref = NULL;
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 1);
    CHECK(lingqu_shmem_mem_service_close(context) == -EBUSY);
    backend.release_error = -EBUSY;
    CHECK(lingqu_shmem_mem_service_release(lease) == -EBUSY);
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 1);
    backend.release_error = 0;
    CHECK(lingqu_shmem_mem_service_release(lease) == 0);
    lease = NULL;
    CHECK(lingqu_shmem_mem_service_active_leases(context) == 0);

    /* Failed acquire and failed rollback must return the cleanup-only lease.
     * Exercise remote, local, and local-KV entry points independently. */
    for (unsigned mode = 0; mode < 3; ++mode) {
        for (unsigned failure = 0; failure < 3; ++failure) {
            backend.acquire_error = failure == 0 ? -EIO : 0;
            backend.invalid_binding = failure == 1;
            spec.rank = failure == 2 ? 0 : 1;
            backend.release_error = -EAGAIN;
            memset(&local_buffer, 0, sizeof(local_buffer));
            int rc = mode == 0 ? lingqu_shmem_mem_service_acquire(
                context, &view, &spec, &memref, &lease) : mode == 1 ?
                lingqu_shmem_mem_service_acquire_local(
                    context, &spec, &memref, &local_buffer, &lease) :
                lingqu_shmem_mem_service_acquire_local_kv(
                    context, &spec, &memref, &local_buffer, &lease);
            CHECK(rc != 0 && lease != NULL && memref == NULL);
            CHECK(local_buffer.data == NULL && local_buffer.len == 0);
            CHECK(lingqu_shmem_mem_service_active_leases(context) == 1);
            CHECK(lingqu_shmem_mem_service_close(context) == -EBUSY);
            CHECK(lingqu_shmem_mem_service_release(lease) == -EAGAIN);
            backend.release_error = 0;
            CHECK(lingqu_shmem_mem_service_release(lease) == 0);
            lease = NULL;
            CHECK(lingqu_shmem_mem_service_active_leases(context) == 0);
        }
    }
    CHECK(lingqu_shmem_mem_service_close(context) == 0);

    CHECK(!test_managed_view_attachment());
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
    CHECK(!test_owned_attachment());
#endif
    puts("lingqu_shmem_mem_service_golden=pass");
    return 0;
}
