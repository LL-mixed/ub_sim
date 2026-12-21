/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef W5_MANAGED_RANK_IO_H
#define W5_MANAGED_RANK_IO_H

#include "w5_managed_runtime_guest.h"
#include "w5_managed_object_guest.h"
#include "components/llm_infer/llm_sampler.h"
#include "components/llm_infer/llm_infer.h"

#define W5_MANAGED_CLEANUP_TIMEOUT_MS 5000ULL

int w5_managed_open_writer(struct w5_managed_runtime_guest *runtime,
    uint64_t run, uint64_t serving_request, uint32_t local_node,
    uint64_t decode_step, uint64_t allocation_bytes, uint64_t timeout_ms,
    struct w5_managed_object_guest **writer, enum mem_service_wire_status *status_out);

uint64_t w5_managed_identity_hash(const char *text);

uint64_t w5_managed_provider_bootstrap_generation(
    const char *run_id,
    uint64_t gva_bootstrap_generation);

int w5_managed_reference_key(char *out, size_t capacity,
                                    uint64_t run, uint64_t request,
                                    uint32_t producer, uint64_t step,
                                    const char *suffix);

int w5_managed_read_token(
    struct w5_managed_object_guest *object,
    uint64_t expected_step,
    uint64_t vocab_size,
    uint64_t *token_out);

void w5_managed_terminal_record(
    const struct llm_infer_terminal_result *source,
    struct llm_terminal_token_record *target);

int w5_managed_open_reader(
    struct w5_managed_runtime_guest *runtime,
    const char *reference_key,
    uint32_t local_node,
    uint64_t step,
    char role,
    uint64_t timeout_ms,
    struct w5_managed_object_guest **object_out,
    enum mem_service_wire_status *status_out);

int w5_managed_load_previous_token(
    struct w5_managed_runtime_guest *runtime,
    struct w5_managed_object_guest **token,
    uint64_t run,
    uint64_t request,
    uint32_t local_node,
    uint32_t pipeline_nodes,
    uint64_t step,
    uint64_t vocab_size,
    uint64_t timeout_ms,
    uint64_t *token_out);
#endif
