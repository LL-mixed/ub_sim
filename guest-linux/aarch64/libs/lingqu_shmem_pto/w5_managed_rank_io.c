/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#include "w5_managed_rank_io.h"

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#include "components/llm_infer/llm_infer.h"
#include "components/mem_service/mem_service_object_contract.h"

#define W5_MANAGED_READER_OPEN_ATTEMPTS 3U

int w5_managed_open_writer(struct w5_managed_runtime_guest *runtime,
    uint64_t run, uint64_t serving_request, uint32_t local_node,
    uint64_t decode_step, uint64_t allocation_bytes, uint64_t timeout_ms,
    struct w5_managed_object_guest **writer, enum mem_service_wire_status *status_out)
{
    struct w5_managed_writer_config writer_config;
    char allocation_key[65];
    char home_node[MEM_SERVICE_CLIENT_PROVIDER_NODE_ID_LEN];
    char session[MEM_SERVICE_CLIENT_ALLOCATION_SESSION_ID_LEN];
    char operation[48];
    uint64_t allocation_hash;
    int length;
    int rc;

    if (!runtime)
        return -EINVAL;
    rc = llm_infer_managed_object_key(allocation_key, sizeof(allocation_key),
        run, serving_request, local_node, decode_step);
    length = snprintf(home_node, sizeof(home_node), "guest-node-%u",
                      local_node);
    if (rc || length < 0 || (size_t)length >= sizeof(home_node))
        return rc ? rc : -ENAMETOOLONG;
    allocation_hash = w5_managed_identity_hash(allocation_key);
    length = snprintf(session, sizeof(session),
                      "managed-w-%08" PRIx32 "-%016" PRIx64
                      "-%016" PRIx64,
                      local_node, allocation_hash, decode_step);
    if (length < 0 || (size_t)length >= sizeof(session))
        return -ENAMETOOLONG;
    length = snprintf(operation, sizeof(operation),
                      "mw-%08" PRIx32 "-%016" PRIx64
                      "-%016" PRIx64,
                      local_node, allocation_hash, decode_step);
    if (length < 0 || (size_t)length >= sizeof(operation))
        return -ENAMETOOLONG;
    writer_config = (struct w5_managed_writer_config) {
        .key = allocation_key,
        .home_node = home_node,
        .holder_node_id = w5_managed_runtime_client_node_id(runtime),
        .holder_provider_incarnation =
            w5_managed_runtime_client_provider_incarnation(runtime),
        .session_id = session,
        .operation_prefix = operation,
        .size_bytes = allocation_bytes,
        .timeout_ms = timeout_ms,
        .pin_limit = 8,
    };
    return w5_managed_writer_open(w5_managed_runtime_client(runtime),
        w5_managed_runtime_channel(runtime), w5_managed_runtime_domain(runtime),
        &writer_config, writer, status_out);
}

uint64_t w5_managed_identity_hash(const char *text)
{
    uint64_t hash = UINT64_C(1469598103934665603);

    if (!text || !text[0]) return 1;
    for (const unsigned char *cursor = (const unsigned char *)text;
         *cursor; ++cursor)
        hash = (hash ^ *cursor) * UINT64_C(1099511628211);
    return hash ? hash : 1;
}

uint64_t w5_managed_provider_bootstrap_generation(
    const char *run_id,
    uint64_t gva_bootstrap_generation)
{
    uint64_t generation = w5_managed_identity_hash(run_id) ^
        UINT64_C(0xd6e8feb86659fd93);

    if (!generation || generation == gva_bootstrap_generation)
        generation = gva_bootstrap_generation == UINT64_MAX
            ? UINT64_C(1) : gva_bootstrap_generation + 1U;
    return generation;
}

int w5_managed_reference_key(char *out, size_t capacity,
                                    uint64_t run, uint64_t request,
                                    uint32_t producer, uint64_t step,
                                    const char *suffix)
{
    char allocation[65];
    int length;

    if (!out || !suffix || !suffix[0] ||
        llm_infer_managed_object_key(allocation, sizeof(allocation), run,
                                     request, producer, step) != 0)
        return -EINVAL;
    length = snprintf(out, capacity, "%s/%s", allocation, suffix);
    return length < 0 || (size_t)length >= capacity ? -ENAMETOOLONG : 0;
}

int w5_managed_read_token(
    struct w5_managed_object_guest *object,
    uint64_t expected_step,
    uint64_t vocab_size,
    uint64_t *token_out)
{
    const struct lingqu_object_ref_wire_v2 *reference;
    struct mem_service_mapping_lease *lease = NULL;
    struct mem_service_mapping_access_view view;
    uint64_t words[8];
    int rc;

    if (!object || !token_out || !vocab_size) return -EINVAL;
    reference = w5_managed_object_reference(object);
    if (!reference ||
        reference->object.object_kind != MEM_SERVICE_OBMM_KIND_MODEL_TOKEN_RESULT ||
        reference->object.payload_bytes != MEM_SERVICE_OBMM_MODEL_TOKEN_RESULT_BYTES)
        return -ESTALE;
    rc = w5_managed_object_acquire_cpu(object, 0,
        MEM_SERVICE_OBMM_MODEL_TOKEN_RESULT_BYTES,
        MEM_SERVICE_CLIENT_MAP_READ, &lease, &view);
    if (rc) return rc;
    memcpy(words, view.base, sizeof(words));
    rc = mem_service_mapping_lease_release(lease);
    if (rc) return rc;
    if (words[0] != expected_step || words[1] >= vocab_size) return -EPROTO;
    *token_out = words[1];
    return 0;
}

void w5_managed_terminal_record(
    const struct llm_infer_terminal_result *source,
    struct llm_terminal_token_record *target)
{
    memset(target, 0, sizeof(*target));
    target->sampled_token = source->sampled_token;
    target->runner_up_token = source->runner_up_token;
    target->margin_milli = source->margin_milli;
    target->logits_checksum = source->logits_checksum;
    target->text_checksum = source->text_checksum;
    target->top_logit_bits = source->top_logit_bits;
    target->runner_up_logit_bits = source->runner_up_logit_bits;
    target->full_vocab_checked_token_count =
        source->full_vocab_checked_token_count;
    target->full_vocab_logits_checksum = source->full_vocab_logits_checksum;
    target->piece_word0 = source->piece_word0;
    target->piece_word1 = source->piece_word1;
    target->candidate_count = source->candidate_count;
    for (uint64_t index = 0;
         index < source->candidate_count && index < LLM_INFER_TERMINAL_CANDIDATES;
         ++index) {
        target->candidate_tokens[index] = source->candidate_tokens[index];
        target->candidate_logit_bits[index] = source->candidate_logit_bits[index];
        target->candidate_text_checksums[index] =
            source->candidate_text_checksums[index];
        target->candidate_piece_bytes[index] = source->candidate_piece_bytes[index];
        target->candidate_piece_word0[index] =
            source->candidate_piece_word0[index];
        target->candidate_piece_word1[index] =
            source->candidate_piece_word1[index];
    }
}

int w5_managed_open_reader(
    struct w5_managed_runtime_guest *runtime,
    const char *reference_key,
    uint32_t local_node,
    uint64_t step,
    char role,
    uint64_t timeout_ms,
    struct w5_managed_object_guest **object_out,
    enum mem_service_wire_status *status_out)
{
    uint32_t attempt;
    uint64_t reference_hash;
    int rc = -EINVAL;

    if (!runtime || !reference_key || !object_out || *object_out ||
        !status_out)
        return -EINVAL;
    reference_hash = w5_managed_identity_hash(reference_key);
    for (attempt = 0; attempt < W5_MANAGED_READER_OPEN_ATTEMPTS; ++attempt) {
        struct w5_managed_reader_config config;
        enum mem_service_wire_status open_status;
        char session[MEM_SERVICE_CLIENT_ALLOCATION_SESSION_ID_LEN];
        char operation[48];
        uint32_t cleanup_retries = 0;
        int cleanup_rc;
        int length;

        length = snprintf(session, sizeof(session),
                          "managed-%08" PRIx32 "-%016" PRIx64
                          "-%016" PRIx64 "-%c-%02" PRIx32,
                          local_node, reference_hash, step, role, attempt);
        if (length < 0 || (size_t)length >= sizeof(session))
            return -ENAMETOOLONG;
        length = snprintf(operation, sizeof(operation),
                          "r%08" PRIx32 "-%016" PRIx64
                          "-%016" PRIx64 "-%c%02" PRIx32,
                          local_node, reference_hash, step, role, attempt);
        if (length < 0 || (size_t)length >= sizeof(operation))
            return -ENAMETOOLONG;
        config = (struct w5_managed_reader_config) {
            .reference_key = reference_key,
            .holder_node_id = w5_managed_runtime_client_node_id(runtime),
            .holder_provider_incarnation =
                w5_managed_runtime_client_provider_incarnation(runtime),
            .session_id = session,
            .operation_prefix = operation,
            .timeout_ms = timeout_ms,
            .pin_limit = 8,
        };
        open_status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
        rc = w5_managed_reader_open(w5_managed_runtime_client(runtime),
            w5_managed_runtime_channel(runtime),
            w5_managed_runtime_domain(runtime), &config, object_out,
            &open_status);
        if (!rc) {
            *status_out = open_status;
            return 0;
        }
        if (*object_out) {
            cleanup_rc = w5_managed_object_close_bounded(object_out,
                status_out, W5_MANAGED_CLEANUP_TIMEOUT_MS, &cleanup_retries);
            if (cleanup_rc)
                return cleanup_rc;
        }
        *status_out = open_status;
        if (rc != MEM_SERVICE_MAPPING_CLEANUP_REQUIRED ||
            attempt + 1U == W5_MANAGED_READER_OPEN_ATTEMPTS)
            return rc;
        printf("[w4_guest] stage w5_managed_reader_open_recovered"
               " role=%c node=%u step=%" PRIu64
               " attempt=%u cleanup_retries=%u status=retrying\n",
               role, local_node + 1U, step, attempt + 1U,
               cleanup_retries);
    }
    return rc;
}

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
    uint64_t *token_out)
{
    enum mem_service_wire_status status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    char reference_key[MEM_SERVICE_CLIENT_ALLOCATION_KEY_LEN];
    uint32_t cleanup_retries = 0;
    int rc;

    if (!runtime || !token || !pipeline_nodes || step == 0 || !token_out)
        return -EINVAL;
    rc = w5_managed_reference_key(reference_key, sizeof(reference_key), run,
        request, pipeline_nodes - 1U, step - 1U, "token");
    if (rc)
        return rc;
    status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    rc = w5_managed_open_reader(runtime, reference_key, local_node, step,
        't', timeout_ms, token, &status);
    if (rc) {
        fprintf(stderr,
                "[w4_guest] managed previous token stage=open"
                " node=%u step=%" PRIu64 " rc=%d status=%s\n",
                local_node + 1U, step, rc,
                mem_service_wire_status_name(status));
        return rc;
    }
    if (!rc)
        rc = w5_managed_read_token(*token, step - 1U, vocab_size,
                                   token_out);
    if (rc) {
        fprintf(stderr,
                "[w4_guest] managed previous token stage=read"
                " node=%u step=%" PRIu64 " rc=%d status=%s\n",
                local_node + 1U, step, rc,
                mem_service_wire_status_name(status));
        return rc;
    }
    if (local_node != 0U) {
        rc = w5_managed_object_close_bounded(token, &status,
            W5_MANAGED_CLEANUP_TIMEOUT_MS, &cleanup_retries);
        if (rc) {
            fprintf(stderr,
                    "[w4_guest] managed previous token stage=close"
                    " node=%u step=%" PRIu64
                    " rc=%d status=%s retries=%u\n",
                    local_node + 1U, step, rc,
                    mem_service_wire_status_name(status), cleanup_retries);
            return rc;
        }
        if (cleanup_retries) {
            printf("[w4_guest] stage w5_managed_object_cleanup_recovered"
                   " object=previous_token node=%u step=%" PRIu64
                   " retries=%u status=ok\n",
                   local_node + 1U, step, cleanup_retries);
        }
    }
    return rc;
}
