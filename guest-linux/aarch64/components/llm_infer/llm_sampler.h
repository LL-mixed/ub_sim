/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef LLM_INFER_SAMPLER_H
#define LLM_INFER_SAMPLER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

struct llm_terminal_token_record {
    uint64_t sampled_token;
    uint64_t runner_up_token;
    uint64_t margin_milli;
    uint64_t logits_checksum;
    uint64_t text_checksum;
    uint64_t top_logit_bits;
    uint64_t runner_up_logit_bits;
    uint64_t full_vocab_checked_token_count;
    uint64_t full_vocab_logits_checksum;
    uint64_t piece_word0;
    uint64_t piece_word1;
    uint64_t candidate_count;
    uint64_t candidate_tokens[4];
    uint64_t candidate_logit_bits[4];
    uint64_t candidate_text_checksums[4];
    uint64_t candidate_piece_bytes[4];
    uint64_t candidate_piece_word0[4];
    uint64_t candidate_piece_word1[4];
};

_Static_assert(offsetof(struct llm_terminal_token_record, text_checksum) ==
                   4ULL * sizeof(uint64_t),
               "terminal token logits fields must stay tightly packed");
_Static_assert(offsetof(struct llm_terminal_token_record, piece_word1) ==
                   10ULL * sizeof(uint64_t),
               "terminal token text fields must stay tightly packed");

struct llm_sampler_config {
    uint64_t top_k;
    uint64_t top_p_milli;
    uint64_t temperature_milli;
    uint64_t seed;
};

int64_t llm_infer_logit_score_milli(uint64_t logit_bits, int64_t fallback);

bool llm_infer_terminal_token_candidate_index(
    const struct llm_terminal_token_record *terminal_token,
    uint64_t token,
    uint64_t *index_out);

bool llm_infer_rewrite_terminal_token_record_for_selected_candidate(
    struct llm_terminal_token_record *terminal_token,
    uint32_t local_node,
    uint64_t decode_step,
    uint64_t raw_sampled_token,
    uint64_t selected_token,
    const char *stage_name,
    const char *text_source);

int llm_infer_apply_top_k_sampler(
    const struct llm_sampler_config *config,
    struct llm_terminal_token_record *terminal_token,
    uint32_t local_node,
    uint64_t decode_step,
    uint64_t position,
    uint64_t *selected_token_out);

#endif
