/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#define _POSIX_C_SOURCE 200809L
#include "w5_pypto_rank.h"

#include <errno.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "w5_managed_rank_io.h"
#include "w5_managed_request_guest.h"
#include "w5_managed_timing.h"
#include "w5_pypto_worker.h"
#include "components/mem_service/mem_service_object_contract.h"

#define W5_OUTPUT_OFFSET ((W5_MANAGED_MODEL_CONTROL_BYTES + 4095U) & ~4095U)

struct w5_pypto_rank {
    struct w5_managed_runtime_guest *runtime;
    struct w5_pypto_worker worker;
    struct w5_managed_object_guest *token, *hidden, *kv, *writer;
    struct w5_managed_serving_operation *operation;
    struct w5_managed_request_cleanup *cleanup;
    struct llm_sampler_config sampler;
    uint64_t run, request, timeout_ms, output_capacity, next_step;
    uint32_t node, nodes, layer_start, layer_end, next_node;
    bool trace_tokens;
    bool qwen38, round_active;
    struct mem_service_mapping_lease *input_lease, *output_lease;
    uint64_t round_hidden_bytes;
};

/* Multiple guest processes write to the serial console. Format each rank
 * record before writing so libc cannot split it across separate writes. */
static int rank_log(const char *format, ...)
    __attribute__((format(printf, 1, 2)));

static int rank_log(const char *format, ...)
{
    char line[1024];
    va_list args;
    va_start(args, format);
    int length = vsnprintf(line, sizeof(line), format, args);
    va_end(args);
    if (length < 0 || (size_t)length >= sizeof(line)) return -EOVERFLOW;
    ssize_t written;
    do {
        written = write(STDOUT_FILENO, line, (size_t)length);
    } while (written < 0 && errno == EINTR);
    return written == length ? 0 : -EIO;
}

static const char *setting(const char *name, const char *fallback)
{
    const char *value = getenv(name);
    return value && *value ? value : fallback;
}

static uint64_t number(const char *name, uint64_t fallback)
{
    const char *value = getenv(name);
    char *end;
    if (!value || !*value) return fallback;
    if (*value < '0' || *value > '9') return UINT64_MAX;
    errno = 0;
    uint64_t parsed = strtoull(value, &end, 10);
    return errno || *end ? UINT64_MAX : parsed;
}

static bool enabled(const char *name)
{
    return !strcmp(setting(name, "0"), "1");
}

static uint64_t monotonic_ns(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000ULL + (uint64_t)now.tv_nsec;
}

static int close_round(struct w5_pypto_rank *rank)
{
    enum mem_service_wire_status status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    int rc = rank->operation ? w5_managed_serving_release(&rank->operation) : 0;
    struct mem_service_mapping_lease **leases[] = {&rank->input_lease, &rank->output_lease};
    for (size_t i = 0; !rc && i < sizeof(leases) / sizeof(*leases); ++i) {
        if (*leases[i]) {
            rc = mem_service_mapping_lease_release(*leases[i]);
            if (!rc) *leases[i] = NULL;
        }
    }
    struct w5_managed_object_guest **objects[] = {
        &rank->hidden, &rank->kv, &rank->token, &rank->writer,
    };
    for (size_t i = 0; !rc && i < sizeof(objects) / sizeof(*objects); ++i) {
        if (!*objects[i]) continue;
        rc = w5_managed_object_close_bounded(objects[i], &status,
            W5_MANAGED_CLEANUP_TIMEOUT_MS, NULL);
        if (rc == -EBUSY && objects[i] == &rank->writer)
            rc = w5_managed_writer_abort(&rank->writer, &status);
    }
    return rc;
}

int w5_pypto_rank_close(struct w5_pypto_rank **rank_out)
{
    if (!rank_out || !*rank_out) return 0;
    struct w5_pypto_rank *rank = *rank_out;
    w5_pypto_stop(&rank->worker);
    int rc = rank->cleanup ? w5_managed_request_cleanup_destroy(&rank->cleanup) : 0;
    if (!rc) rc = close_round(rank);
    if (!rc && rank->runtime) rc = w5_managed_runtime_close(&rank->runtime);
    if (!rc) {
        free(rank);
        *rank_out = NULL;
    }
    return rc;
}

int w5_pypto_rank_open(struct w5_pypto_rank **rank_out)
{
    const char *role = setting("LINQU_UB_ROLE", "");
    const char *run_id = setting("SIM_W5_RUN_ID", "default-run");
    const char *request_id = setting("SIM_W5_SERVING_REQUEST_ID",
        setting("SIM_W5_BATCH_ID", "default-request"));
    uint64_t nodes = number("SIM_W5_CLUSTER_NODE_COUNT", 0);
    uint64_t incarnation_base = number("SIM_W5_MANAGED_PROVIDER_INCARNATION_BASE", 1000000);
    uint64_t epoch = number("SIM_W5_MANAGED_BOOTSTRAP_GENERATION", incarnation_base);
    uint64_t mappings = number("SIM_W5_MANAGED_MAX_MAPPINGS", 8);
    uint64_t timeout = number("SIM_W5_MANAGED_TIMEOUT_MS", 300000);
    uint64_t capacity = number("SIM_W5_MANAGED_OUTPUT_CAPACITY_BYTES", 32U * 1024U * 1024U);
    uint64_t top_k = number("SIM_QWEN3_SAMPLER_TOP_K", 1);
    uint64_t top_p = number("SIM_QWEN3_SAMPLER_TOP_P_MILLI", 1000);
    uint64_t temperature = number("SIM_QWEN3_SAMPLER_TEMPERATURE_MILLI", 1000);
    uint64_t granularity = number("SIM_W5_MANAGED_ALLOCATION_GRANULARITY_BYTES",
        64U * 1024U * 1024U);
    uint64_t import_region = number("SIM_W5_MANAGED_IMPORT_REGION_BYTES",
        256U * 1024U * 1024U);
    const char *profile = setting("SIM_UAPI_W5_PROFILE", "");
    bool qwen38 = !strcmp(profile, "qwen3_8_27b_pypto");
    if (!rank_out || *rank_out || strlen(role) != 5 || memcmp(role, "node", 4) ||
        role[4] < 'A' || role[4] > 'Z' || nodes > 26 ||
        (uint64_t)(role[4] - 'A') >= nodes || nodes < 2 ||
        !enabled("SIM_W5_MANAGED_SERVING") ||
        strcmp(setting("SIM_W5_MODEL_IO", "bulk"), qwen38 ? "pypto_mapped" : "bulk") ||
        (qwen38 ? nodes != 8 :
            (strcmp(profile, "qwen3_14b_decode") || llm_infer_qwen3_total_layers() != 40 ||
             !llm_infer_qwen3_range_pipeline_enabled(nodes))) ||
        enabled("SIM_W5_QWEN3_PTO") || enabled("SIM_W5_PTO_UB_GM_PROBE") ||
        enabled("SIM_QWEN3_GUEST_ENGRAM") ||
        !timeout || timeout > UINT32_MAX || mappings > UINT32_MAX || !mappings ||
        !incarnation_base || incarnation_base > UINT64_MAX - nodes ||
        top_k != 1 || !top_p || top_p > 1000 || !temperature || temperature > 100000 ||
        capacity < 65536 || capacity > W5_MANAGED_MODEL_MAX_VIEW_BYTES || capacity % 4096U ||
        granularity < capacity + W5_OUTPUT_OFFSET || granularity > import_region)
        return -EINVAL;

    struct w5_pypto_rank *rank = calloc(1, sizeof(*rank));
    if (!rank) return -ENOMEM;
    *rank_out = rank;
    rank->worker.fd = -1;
    rank->node = (uint32_t)(role[4] - 'A');
    rank->nodes = (uint32_t)nodes;
    rank->qwen38 = qwen38;
    rank->run = w5_managed_identity_hash(run_id);
    rank->request = w5_managed_identity_hash(request_id);
    rank->timeout_ms = timeout;
    rank->output_capacity = capacity;
    rank->trace_tokens = enabled("SIM_W5_MANAGED_TPOT_TRACE");
    rank->sampler = (struct llm_sampler_config) {
        .top_k = top_k, .top_p_milli = top_p, .temperature_milli = temperature,
        .seed = number("SIM_QWEN3_SAMPLER_SEED", 0),
    };
    int rc = 0;
    if (qwen38) {
        rank->layer_start = rank->node * 8;
        rank->layer_end = rank->layer_start + 8;
        rank->next_node = (rank->node + 1U) % rank->nodes;
    } else {
        rc = llm_infer_qwen3_layer_range_for_node(rank->node, rank->nodes,
            &rank->layer_start, &rank->layer_end, &rank->next_node);
    }
    if (rc) return rc;
    char holder[MEM_SERVICE_CLIENT_PROVIDER_NODE_ID_LEN];
    snprintf(holder, sizeof(holder), "guest-node-%u", rank->node);
    struct w5_managed_runtime_config config = {
        .connect_spec = setting("SIM_W5_MANAGED_CONNECT", NULL),
        .client_node_id = holder,
        .client_provider_incarnation = incarnation_base + rank->node,
        .timeout_ms = timeout,
        .import_region_bytes = import_region,
        .allocation_granularity_bytes = granularity,
        .bootstrap_generation = w5_managed_provider_bootstrap_generation(run_id, epoch),
        .max_mappings = (uint32_t)mappings,
        .local_node = rank->node,
        .node_count = rank->nodes,
    };
    rc = w5_managed_runtime_open(&config, &rank->runtime);
    if (rc) {
        fprintf(stderr, "[w4_guest] fail managed serving runtime open stage=%s rc=%d detail=%s\n",
            w5_managed_runtime_open_stage(rank->runtime), rc,
            w5_managed_runtime_open_detail(rank->runtime));
        return rc;
    }
    if (qwen38)
        return rank_log("[w4_guest] stage qwen38_pp8_open node=%u layers=[%u,%u) nodes=8"
            " control=mem_service data=obmm status=ok\n", rank->node + 1U,
            rank->layer_start, rank->layer_end);
    return rank_log("[w4_guest] stage w5_managed_serving_runtime_open"
           " run=0x%016" PRIx64 " request=0x%016" PRIx64
           " nodes=%u holder_node=%s holder_incarnation=%" PRIu64
           " callable=0 control=mem_service data=obmm model_io_mode=pypto"
           " model_tensor_address_space=HOST pto_instruction_io=0 status=ok\n",
           rank->run, rank->request, rank->nodes, holder, config.client_provider_incarnation);
}

static int open_input(struct w5_pypto_rank *rank, uint32_t producer,
    uint64_t step, uint64_t input_step, char role, const char *suffix,
    struct w5_managed_object_guest **object, enum mem_service_wire_status *status)
{
    char key[MEM_SERVICE_CLIENT_ALLOCATION_KEY_LEN];
    int rc = w5_managed_reference_key(key, sizeof(key), rank->run, rank->request,
        producer, input_step, suffix);
    if (rc) return rc;
    return w5_managed_open_reader(rank->runtime, key, rank->node, step,
        role, rank->timeout_ms, object, status);
}

int w5_qwen38_begin(struct w5_pypto_rank *rank, uint32_t expected_rank, uint64_t step,
    uint64_t hidden_bytes, const void **incoming, uint64_t *previous_token)
{
    enum mem_service_wire_status status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    struct mem_service_mapping_access_view view;
    const uint64_t row_batch = 16U * 5120U * sizeof(uint16_t);
    if (!rank || !rank->qwen38 || rank->node != expected_rank || !incoming || !previous_token ||
        rank->round_active || step != rank->next_step || !hidden_bytes ||
        hidden_bytes % row_batch || hidden_bytes > row_batch * 128U ||
        (step && hidden_bytes != row_batch)) return -EINVAL;
    *incoming = NULL;
    *previous_token = 0;
    int rc = 0;
    if (step)
        rc = w5_managed_load_previous_token(rank->runtime, &rank->token, rank->run, rank->request,
            rank->node, rank->nodes, step, 248320U, rank->timeout_ms, previous_token);
    if (!rc && rank->node) {
        rc = open_input(rank, rank->node - 1U, step, step, 'h', "hidden", &rank->hidden, &status);
        if (rc) return rc;
        const struct lingqu_object_ref_wire_v2 *ref = w5_managed_object_reference(rank->hidden);
        if (!ref || ref->object.object_kind != MEM_SERVICE_OBMM_KIND_HIDDEN_RANGE_RUNTIME_OUTPUT ||
            ref->object.producer_entity != rank->node - 1U || ref->object.payload_bytes != hidden_bytes)
            return -ESTALE;
        rc = w5_managed_object_acquire_cpu(rank->hidden, 0, hidden_bytes,
            MEM_SERVICE_CLIENT_MAP_READ, &rank->input_lease, &view);
        if (!rc) {
            *incoming = view.base;
            rc = rank_log("[w4_guest] stage qwen38_pp8_input node=%u producer=%u step=%" PRIu64
                " checksum=0x%016" PRIx64 " bytes=%" PRIu64 " status=ok\n", rank->node + 1U,
                rank->node, step, ref->object.payload_checksum, hidden_bytes);
        }
    }
    if (!rc) {
        rank->round_hidden_bytes = hidden_bytes;
        rank->round_active = true;
    }
    return rc;
}

static int qwen38_stage_view(struct w5_pypto_rank *rank, const char *suffix, uint32_t kind,
    uint64_t offset, const void *data, uint64_t bytes, uint64_t *checksum,
    enum mem_service_wire_status *status)
{
    struct mem_service_client_reference_view spec = {
        .offset = offset, .len = bytes, .object_kind = kind,
        .owner_entity = rank->node, .producer_entity = rank->node,
    };
    struct lingqu_object_ref_wire_v2 published;
    struct mem_service_mapping_access_view view;
    char key[MEM_SERVICE_CLIENT_ALLOCATION_KEY_LEN];
    int rc = w5_managed_reference_key(key, sizeof(key), rank->run, rank->request, rank->node,
                                      rank->next_step, suffix);
    if (!rc)
        rc = w5_managed_object_acquire_cpu(rank->writer, offset, bytes,
            MEM_SERVICE_CLIENT_MAP_READ | MEM_SERVICE_CLIENT_MAP_WRITE, &rank->output_lease, &view);
    if (rc) return rc;
    memcpy(view.base, data, bytes);
    rc = w5_managed_object_publish_range(rank->writer, rank->output_lease, offset, bytes,
                                         mem_service_provider_checksum64(data, bytes));
    if (!rc) rc = w5_managed_writer_stage(rank->writer, rank->output_lease, key, &spec, &published, status);
    if (!rc && checksum) *checksum = published.object.payload_checksum;
    int release_rc = mem_service_mapping_lease_release(rank->output_lease);
    if (!release_rc) rank->output_lease = NULL;
    return rc ? rc : release_rc;
}

int w5_qwen38_publish(struct w5_pypto_rank *rank, uint64_t step, const void *hidden,
    uint64_t bytes, uint64_t token, uint64_t logits_checksum, uint64_t reads, uint64_t read_bytes)
{
    enum mem_service_wire_status status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    if (!rank || !rank->qwen38 || !rank->round_active || step != rank->next_step ||
        !hidden || bytes != rank->round_hidden_bytes || (rank->node && (!reads || read_bytes < bytes)) ||
        (!rank->node && (reads || read_bytes))) return -EINVAL;
    const bool terminal = rank->node + 1U == rank->nodes;
    if (terminal && token >= 248320U) return -ERANGE;
    const uint64_t words[8] = {step, token, 0, 0, logits_checksum, 0, 0, 0};
    uint64_t hidden_checksum = 0;
    int rc = w5_managed_open_writer(rank->runtime, rank->run, rank->request, rank->node, step,
                                    bytes + (terminal ? sizeof(words) : 0), rank->timeout_ms,
                                    &rank->writer, &status);
    if (!rc) rc = qwen38_stage_view(rank, "hidden", MEM_SERVICE_OBMM_KIND_HIDDEN_RANGE_RUNTIME_OUTPUT,
                                     0, hidden, bytes, &hidden_checksum, &status);
    if (!rc && terminal) rc = qwen38_stage_view(rank, "token", MEM_SERVICE_OBMM_KIND_MODEL_TOKEN_RESULT,
                                                bytes, words, sizeof(words), NULL, &status);
    if (!rc) rc = w5_managed_writer_seal(rank->writer, &status);
    if (rc) return rc;
    rc = close_round(rank);
    if (!rc && step >= W5_MANAGED_RETIRE_LAG) {
        struct mem_service_client_allocation retired;
        rc = w5_managed_request_retire_local_step(w5_managed_runtime_client(rank->runtime),
            llm_infer_managed_object_key, rank->run, rank->request, rank->node,
            step - W5_MANAGED_RETIRE_LAG, rank->timeout_ms, &retired);
    }
    if (rc) return rc;
    rank->round_active = false;
    ++rank->next_step;
    return rank_log("[w4_guest] stage qwen38_pp8_published node=%u step=%" PRIu64
        " layers=[%u,%u) hidden_bytes=%" PRIu64 " tload_reads=%" PRIu64
        " tload_bytes=%" PRIu64 " terminal=%u token=%" PRIu64
        " logits_checksum=0x%016" PRIx64 " hidden_checksum=0x%016" PRIx64 " status=ok\n",
        rank->node + 1U, step, rank->layer_start, rank->layer_end, bytes, reads,
        read_bytes, terminal, token, logits_checksum, hidden_checksum);
}

static int log_token(const struct w5_pypto_rank *rank, uint64_t step,
    const struct llm_infer_terminal_result *terminal)
{
    int rc = rank_log("[w4_guest] stage model_terminal_logits_observation local=node%u"
           " step=%" PRIu64 " token=%" PRIu64 " runner_up=%" PRIu64
           " margin_milli=%" PRIu64 " logits_checksum=0x%016" PRIx64
           " text_checksum=0x%016" PRIx64 " piece_word0=0x%016" PRIx64
           " piece_word1=0x%016" PRIx64 " source=managed_pypto_logits status=ok\n",
           rank->node + 1U, step, terminal->sampled_token, terminal->runner_up_token,
           terminal->margin_milli, terminal->logits_checksum, terminal->text_checksum,
           terminal->piece_word0, terminal->piece_word1);
    if (!rc && rank->trace_tokens) {
        rc = rank_log("[w4_guest] managed_token schema=1 node=%u step=%" PRIu64 " token=%" PRIu64
               " monotonic_ns=%" PRIu64 " text_checksum=0x%016" PRIx64 " status=ok\n",
               rank->node + 1U, step, terminal->sampled_token, monotonic_ns(), terminal->text_checksum);
    }
    return rc;
}

int w5_pypto_rank_step(struct w5_pypto_rank *rank, uint64_t step,
    const uint32_t *prompt, size_t prompt_count)
{
    if (!rank || !rank->runtime || step != rank->next_step || !prompt ||
        !prompt_count || prompt_count > UINT32_MAX || step > UINT32_MAX - prompt_count)
        return -EINVAL;
    uint64_t length = prompt_count + step;
    uint64_t vocab = llm_infer_qwen3_vocab_size();
    uint64_t hidden_bytes = llm_infer_qwen3_handoff_hidden_bytes(step);
    bool first = rank->node == 0;
    bool last = rank->node + 1U == rank->nodes;
    enum mem_service_wire_status status = MEM_SERVICE_WIRE_STATUS_INTERNAL;
    struct w5_pypto_output output = {0};
    struct w5_managed_serving_result result;
    uint64_t previous_token = 0;
    uint64_t started = monotonic_ns();
    uint32_t decode_token;

    int rc = w5_pypto_start(&rank->worker, rank->layer_start, rank->layer_end,
        rank->timeout_ms);
    uint64_t worker_ready = monotonic_ns();
    if (!rc && step)
        rc = w5_managed_load_previous_token(rank->runtime, &rank->token, rank->run,
            rank->request, rank->node, rank->nodes, step, vocab, rank->timeout_ms,
            &previous_token);
    if (!rc && step)
        rc = rank_log("[w4_guest] stage w5_managed_previous_token_loaded node=%u step=%" PRIu64
               " producer=node%u previous_step=%" PRIu64 " token=%" PRIu64
               " source=mem_service_v2 target=prompt_history callable=0 status=ok\n",
               rank->node + 1U, step, rank->nodes, step - 1U, previous_token);
    if (!rc && !first)
        rc = open_input(rank, rank->node - 1U, step, step, 'h', "hidden", &rank->hidden, &status);
    if (!rc && step)
        rc = open_input(rank, rank->node, step, step - 1U, 'k', "kv", &rank->kv, &status);
    uint64_t inputs_ready = monotonic_ns();
    if (!rc)
        rc = w5_managed_open_writer(rank->runtime, rank->run, rank->request, rank->node,
            step, W5_OUTPUT_OFFSET + rank->output_capacity,
            rank->timeout_ms, &rank->writer, &status);
    if (rc) goto out;

    decode_token = (uint32_t)previous_token;
    struct w5_managed_serving_request request = {
        .writer = rank->writer,
        .output_offset = W5_OUTPUT_OFFSET,
        .output_capacity = rank->output_capacity,
        .expected = {rank->node, rank->layer_start, rank->layer_end, rank->next_node,
                     rank->nodes, 40, hidden_bytes, step, vocab},
    };
    uint64_t compute_started = monotonic_ns();
    rc = w5_pypto_compute(&rank->worker, &request, rank->hidden, rank->kv, rank->request,
        length, step ? &decode_token : prompt, first ? (step ? 1 : prompt_count) : 0,
        rank->timeout_ms, &output);
    uint64_t compute_finished = monotonic_ns();
    if (!rc && last) {
        struct llm_terminal_token_record terminal;
        uint64_t selected;
        output.terminal.text_checksum = output.terminal.candidate_text_checksums[0];
        output.terminal.piece_word0 = output.terminal.candidate_piece_word0[0];
        output.terminal.piece_word1 = output.terminal.candidate_piece_word1[0];
        w5_managed_terminal_record(&output.terminal, &terminal);
        rc = llm_infer_apply_top_k_sampler(&rank->sampler, &terminal, rank->node, step,
            length, &selected);
        if (!rc) {
            output.terminal.runner_up_token = terminal.runner_up_token;
            output.terminal.runner_up_logit_bits = terminal.runner_up_logit_bits;
            output.terminal.margin_milli = terminal.margin_milli;
            rc = w5_pypto_encode_terminal(&output, vocab, selected);
        }
    }
    if (!rc)
        rc = w5_managed_serving_prepare_local(&request, output.payload, output.payload_bytes,
            &rank->operation);
    if (!rc)
        W5_MANAGED_MEASURE(rc, "model_publish", step,
            w5_managed_serving_finish(rank->operation, &result, &status));
    uint64_t publish_finished = monotonic_ns();
    if (!rc && last) rc = log_token(rank, step, &result.decoded.terminal);
    if (!rc)
        rc = rank_log("[w4_guest] stage w5_managed_model_range_complete node=%u step=%" PRIu64
               " layers=[%u,%u) next=%u callable=0 model_io=pypto inputs=%u outputs=%u"
               " hidden_bytes=%" PRIu64 " kv_bytes=%" PRIu64
               " hidden_checksum=0x%016" PRIx64 " kv_checksum=0x%016" PRIx64
               " allocation_home=guest-node-%u terminal=%u status=ok\n",
               rank->node + 1U, step, rank->layer_start, rank->layer_end, rank->next_node + 1U,
               (unsigned)((!first || step) + (step != 0)), result.reference_count,
               result.decoded.hidden.bytes, result.decoded.kv.bytes,
               result.decoded.hidden.service_checksum, result.decoded.kv.service_checksum,
               rank->node, (unsigned)last);
    if (!rc)
        rc = rank_log("[w4_guest] stage model_worker_timing local=node%c step=%" PRIu64
               " node=%u layers=[%u,%u) count=%u next=%u total_ms=%" PRIu64
               " setup_ms=%" PRIu64 " input_wait_ms=%" PRIu64
               " compute_window_ms=%" PRIu64 " publish_ms=%" PRIu64
               " kv_backend=obmm status=ok\n",
               'A' + (int)rank->node, step, rank->node + 1U, rank->layer_start, rank->layer_end,
               rank->layer_end - rank->layer_start, rank->next_node + 1U,
               (publish_finished - started) / 1000000U, (worker_ready - started) / 1000000U,
               (inputs_ready - worker_ready) / 1000000U, (compute_finished - compute_started) / 1000000U,
               (publish_finished - compute_finished) / 1000000U);
out:
    free(output.payload);
    int close_rc = close_round(rank);
    if (!rc) rc = close_rc;
    if (!rc && step >= W5_MANAGED_RETIRE_LAG) {
        struct mem_service_client_allocation retired;
        rc = w5_managed_request_retire_local_step(w5_managed_runtime_client(rank->runtime),
            llm_infer_managed_object_key, rank->run, rank->request, rank->node,
            step - W5_MANAGED_RETIRE_LAG, rank->timeout_ms, &retired);
    }
    if (!rc) {
        ++rank->next_step;
        rc = rank_log("[w4_guest] assessment managed_model_complete=true legacy_range_publish=not_run"
                      " service_probe=not_run dispatch_path=mem_service_managed_pypto\n");
    }
    return rc;
}

void w5_pypto_rank_restart_worker(struct w5_pypto_rank *rank)
{
    w5_pypto_stop(&rank->worker);
}

int w5_pypto_rank_finish(struct w5_pypto_rank *rank)
{
    if (!rank || !rank->next_step || rank->cleanup) return -EINVAL;
    const struct w5_managed_request_cleanup_config config = {
        .client = w5_managed_runtime_client(rank->runtime),
        .holder_node_id = w5_managed_runtime_client_node_id(rank->runtime),
        .holder_provider_incarnation = w5_managed_runtime_client_provider_incarnation(rank->runtime),
        .object_key = llm_infer_managed_object_key,
        .run = rank->run, .request = rank->request,
        .first_step = 0, .step_count = rank->next_step,
        .timeout_ms = rank->timeout_ms, .local_node = rank->node, .node_count = rank->nodes,
    };
    struct w5_managed_request_cleanup_result result = {0};
    int rc = w5_managed_request_cleanup_create(&config, &rank->cleanup);
    if (!rc)
        W5_MANAGED_MEASURE(rc, "request_cleanup", rank->run,
            w5_managed_request_cleanup_execute(rank->cleanup, &result));
    if (!rc) rc = w5_managed_request_cleanup_destroy(&rank->cleanup);
    if (rc) return rc;
    return rank_log(
           "[w4_guest] stage w5_managed_request_cleanup node=%u steps=%" PRIu64
           " allocations=%" PRIu64 " final_generation=%" PRIu64 " live_objects=%" PRIu64
           " backing_bytes=%" PRIu64 " address_bytes=%" PRIu64 " export_mappings=%" PRIu64
           " import_mappings=%" PRIu64 " live_refs=%" PRIu64 " in_flight=%" PRIu64
           " quarantined_objects=%" PRIu64 " quarantined_bytes=%" PRIu64 " status=ok\n",
           rank->node + 1U, rank->next_step, result.allocation_count, result.final_generation,
           result.stats.live_objects, result.stats.backing_allocated_bytes,
           result.stats.address_reserved_bytes, result.stats.export_mappings,
           result.stats.import_mappings, result.stats.live_refs, result.stats.in_flight,
           result.stats.quarantined_objects, result.stats.quarantined_bytes);
}
