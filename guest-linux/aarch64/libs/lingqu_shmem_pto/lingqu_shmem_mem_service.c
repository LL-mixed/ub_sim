/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#include "lingqu_shmem_mem_service_backend.h"

#include "components/mem_service/lingqu_object_service.h"
#include "components/mem_service/mem_service.h"
#include "components/mem_service/mem_service_client.h"
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
#include "components/mem_service/mem_service_mapping_owner.h"
#endif

#include <errno.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

struct lingqu_shmem_mem_service_context {
    const struct lingqu_shmem_mem_service_backend_ops *ops;
    void *backend_context;
    bool owns_backend_context;
    atomic_uint active_leases;
};

struct lingqu_shmem_mem_service_lease {
    struct lingqu_shmem_mem_service_context *context;
    struct lingqu_shmem_region *region;
    struct lingqu_shmem_memref *memref;
    void *backend_lease;
    bool backend_acquired;
    struct mem_service_mapping_lease *owner_pin;
};

static bool object_view_valid(
    const struct mem_service_object_payload_view *view)
{
    const struct lingqu_object_ref_wire *object_ref;

    if (!view || !view->data || view->len == 0) {
        return false;
    }
    object_ref = &view->object_ref;
    return object_ref->magic == LINGQU_OBJECT_REF_MAGIC &&
           object_ref->layout_version == LINGQU_OBJECT_REF_LAYOUT_VERSION &&
           object_ref->state == LINGQU_OBJECT_STATE_COMMITTED_WIRE &&
           object_ref->owner_entity == view->owner_node &&
           object_ref->object_kind == view->payload_kind &&
           object_ref->payload_offset == view->backing_offset &&
           object_ref->payload_bytes == view->len &&
           object_ref->payload_checksum == view->checksum;
}

int lingqu_shmem_mem_service_context_create_for_backend(
    const struct lingqu_shmem_mem_service_backend_ops *ops,
    void *backend_context,
    bool owns_backend_context,
    struct lingqu_shmem_mem_service_context **context_out)
{
    struct lingqu_shmem_mem_service_context *context;

    if (!ops || (!ops->acquire && !ops->acquire_managed) || !ops->release || !context_out) {
        return -EINVAL;
    }
    *context_out = NULL;
    context = calloc(1, sizeof(*context));
    if (!context) {
        return -ENOMEM;
    }
    context->ops = ops;
    context->backend_context = backend_context;
    context->owns_backend_context = owns_backend_context;
    atomic_init(&context->active_leases, 0);
    *context_out = context;
    return 0;
}

static struct lingqu_shmem_mem_service_lease *create_lease(
    struct lingqu_shmem_mem_service_context *context)
{
    struct lingqu_shmem_mem_service_lease *lease = calloc(1, sizeof(*lease));

    if (lease) {
        lease->context = context;
        atomic_fetch_add_explicit(&context->active_leases, 1, memory_order_acq_rel);
    }
    return lease;
}

static int rollback_lease(struct lingqu_shmem_mem_service_lease *lease,
                         struct lingqu_shmem_mem_service_lease **lease_out,
                         int error)
{
    if (lingqu_shmem_mem_service_release(lease) != 0) {
        *lease_out = lease;
    }
    return error;
}

int lingqu_shmem_mem_service_acquire(
    struct lingqu_shmem_mem_service_context *context,
    const struct mem_service_object_payload_view *view,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_lease **lease_out)
{
    struct lingqu_shmem_mem_service_region_binding binding;
    struct lingqu_shmem_mem_service_lease *lease = NULL;
    struct lingqu_shmem_memref_spec adjusted_spec;
    int rc;

    if (!context || !view || !spec || !memref_out || !lease_out ||
        !object_view_valid(view) || spec->byte_length == 0 ||
        spec->byte_offset > view->len ||
        spec->byte_length > view->len - spec->byte_offset) {
        return -EINVAL;
    }
    *memref_out = NULL;
    *lease_out = NULL;
    if (!context->ops->acquire) return -EOPNOTSUPP;
    lease = create_lease(context);
    if (!lease) {
        return -ENOMEM;
    }
    memset(&binding, 0, sizeof(binding));
    rc = context->ops->acquire(context->backend_context, view, &binding);
    lease->backend_lease = binding.backend_lease;
    lease->backend_acquired = rc == 0 || binding.backend_lease != NULL;
    if (rc != 0) {
        return rollback_lease(lease, lease_out, rc);
    }
    if (!binding.region.mapped_addr || binding.region.mapped_length == 0 ||
        binding.region.ub_gm_addr == 0 ||
        binding.region.opaque_mapping_ref == 0 ||
        binding.object_byte_offset > binding.region.mapped_length ||
        view->len > binding.region.mapped_length - binding.object_byte_offset ||
        binding.object_byte_offset > UINT64_MAX - spec->byte_offset) {
        rc = -EINVAL;
        goto release_lease;
    }
    adjusted_spec = *spec;
    adjusted_spec.byte_offset = binding.object_byte_offset + spec->byte_offset;
    rc = lingqu_shmem_sim_region_create(&binding.region, &lease->region);
    if (rc != 0) {
        goto release_lease;
    }
    rc = lingqu_shmem_memref_create(
        lease->region, &adjusted_spec, &lease->memref);
    if (rc != 0) {
        goto release_lease;
    }
    *memref_out = lease->memref;
    *lease_out = lease;
    return 0;

release_lease:
    return rollback_lease(lease, lease_out, rc);
}

static int bind_managed(
    struct lingqu_shmem_mem_service_lease *lease,
    const struct mem_service_client_object_mapping *mapping,
    const struct mem_service_client_mapping_lifecycle *lifecycle,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out)
{
    struct lingqu_shmem_mem_service_context *context = lease->context;
    const uint64_t rights = MEM_SERVICE_CLIENT_MAP_READ | MEM_SERVICE_CLIENT_MAP_WRITE;
    struct lingqu_shmem_mem_service_region_binding binding = {0};
    int rc;

    if (!mapping || !lifecycle || !spec || !memref_out)
        return -EINVAL;
    *memref_out = NULL;
    if (!context->ops->acquire_managed) return -EOPNOTSUPP;
    if (!mapping->key[0] || !memchr(mapping->key, '\0', sizeof(mapping->key)) ||
        !mapping->generation || !mapping->binding.mapped || !mapping->binding.owner ||
        !mapping->binding.mapping.handle || !mapping->base ||
        !mapping->len || mapping->base != mapping->binding.mapping.base ||
        mapping->len != mapping->binding.mapping.len || !lifecycle->pending ||
        lifecycle->terminal_action || lifecycle->transaction.state != 2 ||
        !lifecycle->operation_id[0] ||
        !memchr(lifecycle->operation_id, '\0', sizeof(lifecycle->operation_id)) ||
        !lifecycle->session_id[0] ||
        !memchr(lifecycle->session_id, '\0', sizeof(lifecycle->session_id)) ||
        !lifecycle->transaction.mapping_id ||
        lifecycle->transaction.generation != mapping->generation) return -ESTALE;
    if (!spec->byte_length || spec->byte_offset > mapping->len ||
        spec->byte_length > mapping->len - spec->byte_offset ||
        !spec->access || (spec->access & ~rights) || !mapping->flags ||
        (mapping->flags & ~rights)) return -EINVAL;
    if (spec->access & ~mapping->flags) return -EACCES;
    rc = context->ops->acquire_managed(context->backend_context, mapping,
                                     spec->access, &binding);
    lease->backend_lease = binding.backend_lease;
    lease->backend_acquired = rc == 0 || binding.backend_lease != NULL;
    if (rc != 0) return rc;
    if (binding.region.mapped_addr != mapping->base ||
        binding.region.mapped_length != mapping->len || binding.object_byte_offset ||
        !binding.region.ub_gm_addr || !binding.region.opaque_mapping_ref) {
        return -ESTALE;
    }
    rc = lingqu_shmem_sim_region_create(&binding.region, &lease->region);
    if (!rc) rc = lingqu_shmem_memref_create(lease->region, spec, &lease->memref);
    if (rc) return rc;
    *memref_out = lease->memref;
    return 0;
}

int lingqu_shmem_mem_service_acquire_managed(
    struct lingqu_shmem_mem_service_context *context,
    const struct mem_service_client_object_mapping *mapping,
    const struct mem_service_client_mapping_lifecycle *lifecycle,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_lease **lease_out)
{
    if (!context || !mapping || !lifecycle || !spec || !memref_out || !lease_out)
        return -EINVAL;
    *memref_out = NULL;
    *lease_out = NULL;
    struct lingqu_shmem_mem_service_lease *lease = create_lease(context);
    if (!lease) return -ENOMEM;
    int rc = bind_managed(lease, mapping, lifecycle, spec, memref_out);
    if (rc) return rollback_lease(lease, lease_out, rc);
    *lease_out = lease;
    return 0;
}

#ifdef LINGQU_SHMEM_MANAGED_MAPPING
struct owned_binding_request {
    struct lingqu_shmem_mem_service_lease *lease;
    const struct lingqu_shmem_memref_spec *spec;
    struct lingqu_shmem_memref **memref_out;
};

static int bind_owned(void *opaque,
    const struct mem_service_provider_channel *channel,
    const struct mem_service_client_object_mapping *mapping,
    const struct mem_service_client_mapping_lifecycle *lifecycle,
    const struct mem_service_mapping_access_view *view)
{
    struct owned_binding_request *request = opaque;
    (void)channel;
    if (view->offset != request->spec->byte_offset ||
        view->len != request->spec->byte_length ||
        view->flags != request->spec->access) return -ESTALE;
    return bind_managed(request->lease, mapping, lifecycle,
                        request->spec, request->memref_out);
}
#endif

int lingqu_shmem_mem_service_acquire_owned(
    struct lingqu_shmem_mem_service_context *context,
    struct mem_service_mapping_owner *owner,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_lease **lease_out)
{
    if (!context || !owner || !spec || !memref_out || !lease_out) return -EINVAL;
    *memref_out = NULL;
    *lease_out = NULL;
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
    if (!context->ops->acquire_managed) return -EOPNOTSUPP;
    struct lingqu_shmem_mem_service_lease *lease = create_lease(context);
    if (!lease) return -ENOMEM;
    struct mem_service_mapping_access_view view;
    int rc = mem_service_mapping_owner_acquire(owner, MEM_SERVICE_MAPPING_ACCESS_COMPUTE,
        spec->byte_offset, spec->byte_length, spec->access, &lease->owner_pin, &view);
    if (rc) return rollback_lease(lease, lease_out, rc);
    struct owned_binding_request request = {lease, spec, memref_out};
    rc = mem_service_mapping_lease_apply(lease->owner_pin, bind_owned, &request);
    if (rc) return rollback_lease(lease, lease_out, rc);
    *lease_out = lease;
    return 0;
#else
    return -EOPNOTSUPP;
#endif
}

int lingqu_shmem_mem_service_lease_begin(
    struct lingqu_shmem_mem_service_lease *lease, uint64_t operation_id)
{
    if (!lease || !operation_id) return -EINVAL;
    if (!lease->memref || !lease->region || !lease->backend_acquired) return -EINVAL;
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
    if (lease->owner_pin)
        return mem_service_mapping_lease_begin(lease->owner_pin, operation_id);
#endif
    return -EOPNOTSUPP;
}

int lingqu_shmem_mem_service_lease_complete(
    struct lingqu_shmem_mem_service_lease *lease, uint64_t operation_id)
{
    if (!lease || !operation_id) return -EINVAL;
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
    if (lease->owner_pin)
        return mem_service_mapping_lease_complete(lease->owner_pin, operation_id);
#endif
    return -EOPNOTSUPP;
}

static int acquire_local_buffer(
    struct lingqu_shmem_mem_service_context *context,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_local_buffer *buffer_out,
    struct lingqu_shmem_mem_service_lease **lease_out,
    bool model_kv)
{
    struct lingqu_shmem_mem_service_region_binding binding;
    struct lingqu_shmem_mem_service_local_buffer buffer;
    struct lingqu_shmem_mem_service_lease *lease = NULL;
    struct lingqu_shmem_memref_spec adjusted_spec;
    int rc;

    if (!context || !spec || !memref_out ||
        !buffer_out || !lease_out || spec->byte_length == 0 ||
        spec->byte_offset != 0) {
        return -EINVAL;
    }
    *memref_out = NULL;
    *lease_out = NULL;
    memset(buffer_out, 0, sizeof(*buffer_out));
    if (model_kv ? !context->ops->acquire_local_kv : !context->ops->acquire_local) {
        return -EOPNOTSUPP;
    }
    lease = create_lease(context);
    if (!lease) {
        return -ENOMEM;
    }
    memset(&binding, 0, sizeof(binding));
    memset(&buffer, 0, sizeof(buffer));
    rc = (model_kv ? context->ops->acquire_local_kv : context->ops->acquire_local)(
                                     context->backend_context,
                                     spec->byte_length,
                                     64,
                                     &binding,
                                     &buffer);
    lease->backend_lease = binding.backend_lease;
    lease->backend_acquired = rc == 0 || binding.backend_lease != NULL;
    if (rc != 0) {
        return rollback_lease(lease, lease_out, rc);
    }
    if (!binding.region.mapped_addr || binding.region.mapped_length == 0 ||
        binding.region.ub_gm_addr == 0 ||
        binding.region.opaque_mapping_ref == 0 ||
        !buffer.data || buffer.len != spec->byte_length ||
        buffer.backing_offset != binding.object_byte_offset ||
        buffer.backing_offset > binding.region.mapped_length ||
        buffer.len > binding.region.mapped_length - buffer.backing_offset) {
        rc = -EINVAL;
        goto release_lease;
    }
    adjusted_spec = *spec;
    adjusted_spec.byte_offset = binding.object_byte_offset;
    rc = lingqu_shmem_sim_region_create(&binding.region, &lease->region);
    if (rc != 0) {
        goto release_lease;
    }
    rc = lingqu_shmem_memref_create(
        lease->region, &adjusted_spec, &lease->memref);
    if (rc != 0) {
        goto release_lease;
    }
    *memref_out = lease->memref;
    *buffer_out = buffer;
    *lease_out = lease;
    return 0;

release_lease:
    return rollback_lease(lease, lease_out, rc);
}

int lingqu_shmem_mem_service_acquire_local(
    struct lingqu_shmem_mem_service_context *context,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_local_buffer *buffer_out,
    struct lingqu_shmem_mem_service_lease **lease_out)
{
    return acquire_local_buffer(context, spec, memref_out, buffer_out, lease_out, false);
}

int lingqu_shmem_mem_service_acquire_local_kv(
    struct lingqu_shmem_mem_service_context *context,
    const struct lingqu_shmem_memref_spec *spec,
    struct lingqu_shmem_memref **memref_out,
    struct lingqu_shmem_mem_service_local_buffer *buffer_out,
    struct lingqu_shmem_mem_service_lease **lease_out)
{
    return acquire_local_buffer(context, spec, memref_out, buffer_out, lease_out, true);
}

static int release_resources(
    struct lingqu_shmem_mem_service_lease *lease)
{
    struct lingqu_shmem_mem_service_context *context;
    int backend_rc;
    int rc;

    if (!lease || !lease->context) {
        return -EINVAL;
    }
    context = lease->context;
    if (lease->memref) {
        rc = lingqu_shmem_memref_destroy(lease->memref);
        if (rc != 0) {
            return rc;
        }
        lease->memref = NULL;
    }
    if (lease->region) {
        rc = lingqu_shmem_sim_region_destroy(lease->region);
        if (rc != 0) {
            return rc;
        }
        lease->region = NULL;
    }
    if (lease->backend_acquired) {
        backend_rc = context->ops->release(
            context->backend_context, lease->backend_lease);
        if (backend_rc != 0) {
            return backend_rc;
        }
        lease->backend_acquired = false;
        lease->backend_lease = NULL;
    }
    return 0;
}

#ifdef LINGQU_SHMEM_MANAGED_MAPPING
static int release_owned_resources(void *opaque,
    const struct mem_service_provider_channel *channel,
    const struct mem_service_client_object_mapping *mapping,
    const struct mem_service_client_mapping_lifecycle *lifecycle,
    const struct mem_service_mapping_access_view *view)
{
    (void)channel; (void)mapping; (void)lifecycle; (void)view;
    return release_resources(opaque);
}
#endif

int lingqu_shmem_mem_service_release(
    struct lingqu_shmem_mem_service_lease *lease)
{
    if (!lease || !lease->context) return -EINVAL;
    int rc;
#ifdef LINGQU_SHMEM_MANAGED_MAPPING
    if (lease->owner_pin) {
        rc = mem_service_mapping_lease_apply(lease->owner_pin, release_owned_resources, lease);
        if (rc) return rc;
        rc = mem_service_mapping_lease_release(lease->owner_pin);
        if (rc) return rc;
        lease->owner_pin = NULL;
    } else
#endif
    {
        rc = release_resources(lease);
        if (rc) return rc;
    }
    atomic_fetch_sub_explicit(
        &lease->context->active_leases, 1, memory_order_acq_rel);
    memset(lease, 0, sizeof(*lease));
    free(lease);
    return 0;
}

int lingqu_shmem_mem_service_close(
    struct lingqu_shmem_mem_service_context *context)
{
    if (!context) {
        return -EINVAL;
    }
    if (atomic_load_explicit(
            &context->active_leases, memory_order_acquire) != 0) {
        return -EBUSY;
    }
    if (context->owns_backend_context && context->ops->destroy) {
        context->ops->destroy(context->backend_context);
    }
    memset(context, 0, sizeof(*context));
    free(context);
    return 0;
}

uint32_t lingqu_shmem_mem_service_active_leases(
    const struct lingqu_shmem_mem_service_context *context)
{
    if (!context) {
        return 0;
    }
    return atomic_load_explicit(
        &context->active_leases, memory_order_acquire);
}
