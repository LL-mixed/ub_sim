/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef W5_MANAGED_REQUEST_GUEST_H
#define W5_MANAGED_REQUEST_GUEST_H

#include "w5_managed_object_guest.h"

#include <stddef.h>
#include <stdint.h>

#define W5_MANAGED_RETIRE_LAG 2U

typedef int (*w5_managed_request_object_key_fn)(
    char *out,
    size_t capacity,
    uint64_t run,
    uint64_t request,
    uint32_t producer,
    uint64_t step);

struct w5_managed_request_cleanup_config {
    const struct mem_service_client *client;
    const char *holder_node_id;
    uint64_t holder_provider_incarnation;
    w5_managed_request_object_key_fn object_key;
    uint64_t run;
    uint64_t request;
    uint64_t first_step;
    uint64_t step_count;
    uint64_t timeout_ms;
    uint32_t local_node;
    uint32_t node_count;
};

struct w5_managed_request_cleanup_result {
    uint64_t allocation_count;
    uint64_t final_generation;
    struct mem_service_client_allocation_stats stats;
};

struct w5_managed_request_cleanup;

/* Retire one allocation produced by the local node after every consumer has
 * advanced beyond that step. Success means the provider has reclaimed the
 * backing and the allocation reached RETIRED. A known retiring generation can
 * also be confirmed by its removal from the bounded allocation table.
 * The rolling window bounds home backing and GSVA registrations. */
int w5_managed_request_retire_local_step(
    const struct mem_service_client *client,
    w5_managed_request_object_key_fn object_key,
    uint64_t run,
    uint64_t request,
    uint32_t local_node,
    uint64_t step,
    uint64_t timeout_ms,
    struct mem_service_client_allocation *allocation_out);

/* Create local cleanup state without issuing an RPC. The final token is used
 * as a request-scoped control-plane rendezvous: every node resolves its
 * published reference and acquires a holder without creating a data mapping.
 * The terminal node verifies the exact participant holder set and retires the
 * allocation, then every node releases its holder and retires its trailing
 * W5_MANAGED_RETIRE_LAG steps. Earlier steps must have completed rolling
 * retirement at every node before this barrier. Execute is retryable on the
 * same state. */
int w5_managed_request_cleanup_create(
    const struct w5_managed_request_cleanup_config *config,
    struct w5_managed_request_cleanup **cleanup_out);

int w5_managed_request_cleanup_execute(
    struct w5_managed_request_cleanup *cleanup,
    struct w5_managed_request_cleanup_result *result_out);

/* Success requires any retained final-token mapping and holder to be closed.
 * A cleanup failure retains *cleanup for an exact retry. */
int w5_managed_request_cleanup_destroy(
    struct w5_managed_request_cleanup **cleanup);

#endif
