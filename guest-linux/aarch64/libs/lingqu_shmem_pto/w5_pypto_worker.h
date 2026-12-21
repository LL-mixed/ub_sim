/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef W5_PYPTO_WORKER_H
#define W5_PYPTO_WORKER_H

#include <sys/types.h>

#include "w5_managed_serving_guest.h"

struct w5_pypto_worker {
    pid_t pid;
    int fd;
};

struct w5_pypto_output {
    unsigned char *payload;
    size_t payload_bytes;
    struct llm_infer_terminal_result terminal;
};

int w5_pypto_start(struct w5_pypto_worker *worker, uint32_t layer_start,
    uint32_t layer_end, uint64_t timeout_ms);
int w5_pypto_compute(struct w5_pypto_worker *worker,
    const struct w5_managed_serving_request *request,
    struct w5_managed_object_guest *hidden, struct w5_managed_object_guest *kv,
    uint64_t request_id, uint64_t sequence_length, const uint32_t *tokens,
    size_t token_count, uint64_t timeout_ms, struct w5_pypto_output *output);
int w5_pypto_encode_terminal(struct w5_pypto_output *output, uint64_t vocab,
    uint64_t selected_token);
void w5_pypto_stop(struct w5_pypto_worker *worker);

#endif
