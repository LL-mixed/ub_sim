/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#define _GNU_SOURCE
#include "w5_pypto_worker.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "components/mem_service/mem_service_object_contract.h"

/* Both peers run on the same little-endian AArch64 guest. */
struct candidate {
    uint64_t token, bits, length;
    unsigned char text[16];
    uint64_t checksum;
};

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int transfer(int fd, void *buffer, size_t length, uint64_t deadline, bool write)
{
    unsigned char *bytes = buffer;
    while (length) {
        uint64_t now = now_ms();
        if (now >= deadline) return -ETIMEDOUT;
        uint64_t remaining = deadline - now;
        struct pollfd watch = {.fd = fd, .events = write ? POLLOUT : POLLIN};
        int ready = poll(&watch, 1, remaining > INT32_MAX ? INT32_MAX : (int)remaining);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0) return -errno;
        if (!ready) continue;
        ssize_t moved = write ? send(fd, bytes, length, MSG_NOSIGNAL | MSG_DONTWAIT) :
                                recv(fd, bytes, length, MSG_DONTWAIT);
        if (moved < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (moved <= 0) return moved ? -errno : -EPIPE;
        length -= (size_t)moved;
        bytes += moved;
    }
    return 0;
}

void w5_pypto_stop(struct w5_pypto_worker *worker)
{
    if (!worker->pid) return;
    close(worker->fd);
    int status = 0;
    struct rusage usage = {0};
    pid_t waited = 0;
    for (unsigned attempt = 0; attempt < 100 && !waited; ++attempt) {
        waited = wait4(worker->pid, &status, WNOHANG, &usage);
        if (waited < 0 && errno == EINTR) waited = 0;
        if (!waited) usleep(100000);
    }
    if (!waited) {
        kill(-worker->pid, SIGKILL);
        do {
            waited = wait4(worker->pid, &status, 0, &usage);
        } while (waited < 0 && errno == EINTR);
    }
    printf("[w5_pypto] worker_stopped pid=%d status=%d worker_max_rss_kib=%ld\n",
           worker->pid, status, usage.ru_maxrss);
    worker->pid = 0;
    worker->fd = -1;
}

int w5_pypto_start(struct w5_pypto_worker *worker, uint32_t layer_start,
    uint32_t layer_end, uint64_t timeout_ms)
{
    const char *command = getenv("SIM_W5_PYPTO_WORKER");
    const char *config = getenv("SIM_W5_PYPTO_CONFIG");
    int fds[2];
    char first[24], end[24], ready[8];
    if (worker->pid) return 0;
    if (!command || !*command || !config || !*config) return -EINVAL;
    snprintf(first, sizeof(first), "%u", layer_start);
    snprintf(end, sizeof(end), "%u", layer_end);
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, fds)) return -errno;
    pid_t pid = fork();
    if (!pid) {
        setpgid(0, 0);
        close(fds[0]);
        if (fds[1] != 3 && dup2(fds[1], 3) < 0) _exit(126);
        if (fcntl(3, F_SETFD, 0) < 0) _exit(126);
#ifdef SYS_close_range
        if (syscall(SYS_close_range, 4u, ~0u, 0u))
#endif
        {
            long limit = sysconf(_SC_OPEN_MAX);
            for (int fd = 4; fd < limit; ++fd) close(fd);
        }
        execl(command, command, "--config", config, "--layer-start", first,
              "--layer-end", end, "--fd", "3", (char *)NULL);
        perror("exec W5 PyPTO worker");
        _exit(127);
    }
    int error = errno;
    close(fds[1]);
    if (pid < 0) {
        close(fds[0]);
        return -error;
    }
    setpgid(pid, pid);
    worker->pid = pid;
    worker->fd = fds[0];
    int rc = transfer(worker->fd, ready, sizeof(ready), now_ms() + timeout_ms, false);
    if (!rc && memcmp(ready, "W5PYPTO1", sizeof(ready))) rc = -EPROTO;
    if (rc) w5_pypto_stop(worker);
    return rc;
}

static uint64_t positional_checksum(const void *data, size_t length)
{
    const unsigned char *bytes = data;
    uint64_t value = UINT64_C(0xcbf29ce484222325);
    for (size_t i = 0; i < length; ++i) {
        value ^= bytes[i] | (uint64_t)i << 8;
        value *= UINT64_C(1099511628211);
    }
    return value;
}

static size_t payload_size(struct w5_managed_object_guest *object)
{
    return object ? w5_managed_object_reference(object)->object.payload_bytes : 0;
}

static int send_object(int fd, struct w5_managed_object_guest *object,
    uint64_t deadline, uint64_t *checksum)
{
    if (!object) return 0;
    const struct lingqu_object_ref_wire_v2 *ref = w5_managed_object_reference(object);
    struct mem_service_mapping_lease *lease = NULL;
    struct mem_service_mapping_access_view view;
    int rc = w5_managed_object_acquire_cpu(object, 0, ref->object.payload_bytes,
        MEM_SERVICE_CLIENT_MAP_READ, &lease, &view);
    if (rc) return rc;
    rc = w5_managed_object_wait_range(object, lease, 0, ref->object.payload_bytes,
        ref->object.payload_checksum);
    if (!rc) {
        if (checksum) *checksum = positional_checksum(view.base, view.len);
        rc = transfer(fd, view.base, view.len, deadline, true);
    }
    int release_rc = mem_service_mapping_lease_release(lease);
    return rc ? rc : release_rc;
}

static int read_terminal(int fd, uint64_t deadline, uint64_t vocab, uint64_t checksum,
    struct llm_infer_terminal_result *result)
{
    struct candidate candidates[LLM_INFER_TERMINAL_CANDIDATES];
    int rc = transfer(fd, candidates, sizeof(candidates), deadline, false);
    if (rc) return rc;
    if (!checksum) return -EPROTO;
    for (unsigned i = 0; i < LLM_INFER_TERMINAL_CANDIDATES; ++i) {
        const struct candidate *item = &candidates[i];
        if (item->token >= vocab || !item->checksum || item->bits > UINT32_MAX) return -EPROTO;
        result->candidate_tokens[i] = item->token;
        result->candidate_logit_bits[i] = item->bits;
        result->candidate_piece_bytes[i] = item->length;
        result->candidate_text_checksums[i] = item->checksum;
        memcpy(&result->candidate_piece_word0[i], item->text, 8);
        memcpy(&result->candidate_piece_word1[i], item->text + 8, 8);
    }
    result->sampled_token = candidates[0].token;
    result->runner_up_token = candidates[1].token;
    result->top_logit_bits = candidates[0].bits;
    result->runner_up_logit_bits = candidates[1].bits;
    union { uint32_t bits; float value; } top = {.bits = (uint32_t)candidates[0].bits},
        runner_up = {.bits = (uint32_t)candidates[1].bits};
    if (!isfinite(top.value) || !isfinite(runner_up.value) || top.value < runner_up.value ||
        (double)top.value - runner_up.value > 1e9) return -EPROTO;
    result->margin_milli = (uint64_t)(((double)top.value - runner_up.value) * 1000.0);
    result->logits_checksum = checksum;
    result->full_vocab_checked_token_count = vocab;
    result->full_vocab_logits_checksum = checksum;
    result->candidate_count = LLM_INFER_TERMINAL_CANDIDATES;
    return 0;
}

enum { RANGE_OFFSET = 40960, RANGE_HEADER = 64, RANGE_RECORD = 144 };

int w5_pypto_compute(struct w5_pypto_worker *worker,
    const struct w5_managed_serving_request *request,
    struct w5_managed_object_guest *hidden, struct w5_managed_object_guest *kv,
    uint64_t request_id, uint64_t sequence_length, const uint32_t *tokens,
    size_t token_count, uint64_t timeout_ms, struct w5_pypto_output *output)
{
    const struct llm_infer_range_identity *stage = &request->expected;
    uint64_t deadline = now_ms() + timeout_ms;
    uint64_t input_checksum = token_count ? positional_checksum(tokens, token_count * 4) : 0;
    uint64_t frame[] = {request_id, stage->step, sequence_length, token_count,
        payload_size(hidden), payload_size(kv), stage->hidden_bytes, 0};
    uint64_t reply[5];
    size_t overhead = RANGE_OFFSET + RANGE_HEADER + RANGE_RECORD;
    bool terminal = stage->layer_end == stage->total_layers;
    if (!worker->pid) return -EINVAL;
    int rc = transfer(worker->fd, frame, sizeof(frame), deadline, true);
    if (!rc) rc = transfer(worker->fd, (void *)tokens, token_count * 4, deadline, true);
    if (!rc) rc = send_object(worker->fd, hidden, deadline, &input_checksum);
    if (!rc) rc = send_object(worker->fd, kv, deadline, NULL);
    if (!rc) rc = transfer(worker->fd, reply, sizeof(reply), deadline, false);
    if (rc) return rc;
    if (reply[0] || reply[1] != stage->hidden_bytes || !reply[2] ||
        reply[3] != (terminal ? LLM_INFER_TERMINAL_CANDIDATES * sizeof(struct candidate) : 0) ||
        request->output_capacity < overhead || reply[1] > request->output_capacity - overhead ||
        reply[2] > request->output_capacity - overhead - reply[1]) return -EPROTO;
    output->payload_bytes = overhead + reply[1] + reply[2];
    output->payload = calloc(1, output->payload_bytes);
    if (!output->payload) return -ENOMEM;
    unsigned char *body = output->payload + overhead;
    rc = transfer(worker->fd, body, reply[1] + reply[2], deadline, false);
    if (!rc && terminal) rc = read_terminal(worker->fd, deadline, stage->vocab_size, reply[4], &output->terminal);
    if (rc) return rc;
    output->terminal.step = stage->step;
    uint64_t hidden_checksum = positional_checksum(body, reply[1]);
    uint64_t kv_checksum = positional_checksum(body + reply[1], reply[2]);
    uint64_t layers = stage->layer_end - stage->layer_start;
    uint64_t entry[] = {stage->node, stage->layer_start, stage->layer_end, layers,
        stage->next_node, stage->pipeline_nodes, stage->total_layers, stage->hidden_bytes,
        input_checksum, hidden_checksum, hidden_checksum ^ kv_checksum, layers,
        input_checksum, hidden_checksum, reply[1], reply[1], reply[2], kv_checksum};
    uint64_t table[] = {UINT64_C(0x7133773472667430), 1, 18, RANGE_RECORD + reply[1] + reply[2],
        positional_checksum(entry, sizeof(entry)), entry[10], entry[8], entry[9]};
    uint64_t offset = RANGE_OFFSET;
    memcpy(output->payload + 39424 + 40, &offset, sizeof(offset));
    memcpy(output->payload + RANGE_OFFSET, table, sizeof(table));
    memcpy(output->payload + RANGE_OFFSET + RANGE_HEADER, entry, sizeof(entry));
    return 0;
}

int w5_pypto_encode_terminal(struct w5_pypto_output *output, uint64_t vocab,
    uint64_t selected_token)
{
    struct llm_infer_terminal_result *result = &output->terminal;
    unsigned selected = 0;
    while (selected < result->candidate_count && result->candidate_tokens[selected] != selected_token) ++selected;
    if (selected == result->candidate_count || !result->candidate_piece_bytes[selected] ||
        result->candidate_piece_bytes[selected] > 16) return -EPROTO;
    uint64_t logits_header[8] = {UINT64_C(0x713377346c6f6730), 1, 45, 360};
    uint64_t logits[45] = {0};
    uint64_t piece_header[8] = {UINT64_C(0x7133773474787430), 1, 8, 64,
                               result->candidate_piece_bytes[selected]};
    uint64_t piece[8] = {result->step, selected_token, vocab, result->candidate_piece_bytes[selected],
        result->candidate_piece_word0[selected], result->candidate_piece_word1[selected],
        result->candidate_text_checksums[selected]};
    logits[3] = vocab;
    logits[4] = selected_token;
    logits[5] = result->runner_up_token;
    logits[6] = result->margin_milli;
    logits[7] = result->logits_checksum;
    logits[8] = piece[6];
    logits[9] = result->step;
    logits[13] = vocab;
    logits[14] = result->full_vocab_logits_checksum;
    logits[15] = result->candidate_logit_bits[selected];
    logits[16] = result->runner_up_logit_bits;
    logits[20] = result->candidate_count;
    for (unsigned i = 0; i < result->candidate_count; ++i) {
        uint64_t candidate[] = {result->candidate_tokens[i], result->candidate_logit_bits[i],
            result->candidate_text_checksums[i], result->candidate_piece_bytes[i],
            result->candidate_piece_word0[i], result->candidate_piece_word1[i]};
        memcpy(&logits[21 + 6 * i], candidate, sizeof(candidate));
    }
    memcpy(output->payload, logits_header, sizeof(logits_header));
    memcpy(output->payload + sizeof(logits_header), logits, sizeof(logits));
    memcpy(output->payload + sizeof(logits_header) + sizeof(logits), piece_header, sizeof(piece_header));
    memcpy(output->payload + sizeof(logits_header) + sizeof(logits) + sizeof(piece_header), piece, sizeof(piece));
    return 0;
}
