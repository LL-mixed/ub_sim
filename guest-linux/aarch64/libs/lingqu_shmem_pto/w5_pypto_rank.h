/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef W5_PYPTO_RANK_H
#define W5_PYPTO_RANK_H

#include <stddef.h>
#include <stdint.h>

struct w5_pypto_rank;

/* Open one request on the rank configured by the W5 launcher. The caller
 * must close any returned handle, including after a failed open. */
int w5_pypto_rank_open(struct w5_pypto_rank **rank_out);

/* The borrowed OBMM view stays valid until publication or rank close. */
int w5_qwen38_begin(struct w5_pypto_rank *rank, uint32_t expected_rank,
    uint64_t step, uint64_t hidden_bytes, const void **incoming, uint64_t *previous_token);
int w5_qwen38_publish(struct w5_pypto_rank *rank, uint64_t step, const void *hidden,
    uint64_t hidden_bytes, uint64_t sampled_token, uint64_t logits_checksum,
    uint64_t input_reads, uint64_t input_bytes);

/* Execute and publish one step. Steps start at zero and advance in order. */
int w5_pypto_rank_step(struct w5_pypto_rank *rank, uint64_t step,
    const uint32_t *prompt, size_t prompt_count);

/* Stop the compute worker after a published step. The next step starts it
 * again and reads the previous KV snapshot through the same rank session. */
void w5_pypto_rank_restart_worker(struct w5_pypto_rank *rank);

/* Complete the W5 request rendezvous and retire its published objects. */
int w5_pypto_rank_finish(struct w5_pypto_rank *rank);

int w5_pypto_rank_close(struct w5_pypto_rank **rank_out);

#endif
