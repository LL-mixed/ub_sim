/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#include "llm_sampler.h"

#include <inttypes.h>
#include <math.h>
#include <stdio.h>

int64_t llm_infer_logit_score_milli(uint64_t logit_bits, int64_t fallback)
{
    union {
        uint32_t bits;
        float value;
    } logit;

    if (logit_bits == 0) {
        return fallback;
    }
    logit.bits = (uint32_t)logit_bits;
    if (!(logit.value == logit.value) || logit.value > 9000000.0f ||
        logit.value < -9000000.0f) {
        return fallback;
    }
    return (int64_t)(logit.value * 1000.0f);
}

bool llm_infer_terminal_token_candidate_index(
    const struct llm_terminal_token_record *terminal_token,
    uint64_t token,
    uint64_t *index_out)
{
    if (!terminal_token) {
        return false;
    }
    for (uint64_t i = 0; i < terminal_token->candidate_count && i < 4U; ++i) {
        if (terminal_token->candidate_tokens[i] == token) {
            if (index_out) {
                *index_out = i;
            }
            return true;
        }
    }
    return false;
}

static uint64_t llm_infer_sampler_mix64(uint64_t value)
{
    value += 0x9e3779b97f4a7c15ULL;
    value = (value ^ (value >> 30)) * 0xbf58476d1ce4e5b9ULL;
    value = (value ^ (value >> 27)) * 0x94d049bb133111ebULL;
    return value ^ (value >> 31);
}

bool llm_infer_rewrite_terminal_token_record_for_selected_candidate(
    struct llm_terminal_token_record *terminal_token,
    uint32_t local_node,
    uint64_t decode_step,
    uint64_t raw_sampled_token,
    uint64_t selected_token,
    const char *stage_name,
    const char *text_source)
{
    uint64_t raw_index = UINT64_MAX;
    uint64_t selected_index = UINT64_MAX;
    uint64_t raw_logit_bits = 0;
    uint64_t selected_logit_bits = 0;
    uint64_t selected_text_checksum = 0;
    uint64_t selected_piece_word0 = 0;
    uint64_t selected_piece_word1 = 0;
    uint64_t old_text_checksum;
    uint64_t old_piece_word0;
    uint64_t old_piece_word1;

    if (!terminal_token) {
        return false;
    }
    old_text_checksum = terminal_token->text_checksum;
    old_piece_word0 = terminal_token->piece_word0;
    old_piece_word1 = terminal_token->piece_word1;
    (void)llm_infer_terminal_token_candidate_index(terminal_token,
                                               raw_sampled_token,
                                               &raw_index);
    if (!llm_infer_terminal_token_candidate_index(terminal_token,
                                              selected_token,
                                              &selected_index)) {
        printf("[w4_guest] fail qwen3 terminal rewrite missing selected candidate"
               " local=node%u step=%" PRIu64
               " raw_token=%" PRIu64 " selected_token=%" PRIu64
               " candidate_count=%" PRIu64 "\n",
               local_node + 1U,
               decode_step,
               raw_sampled_token,
               selected_token,
               terminal_token->candidate_count);
        return false;
    }
    if (raw_index != UINT64_MAX) {
        raw_logit_bits = terminal_token->candidate_logit_bits[raw_index];
    }
    selected_logit_bits = terminal_token->candidate_logit_bits[selected_index];
    selected_text_checksum =
        terminal_token->candidate_text_checksums[selected_index];
    selected_piece_word0 = terminal_token->candidate_piece_word0[selected_index];
    selected_piece_word1 = terminal_token->candidate_piece_word1[selected_index];
    if (selected_text_checksum == 0 ||
        (selected_piece_word0 == 0 && selected_piece_word1 == 0)) {
        printf("[w4_guest] fail qwen3 terminal rewrite missing selected candidate"
               " text metadata local=node%u step=%" PRIu64
               " raw_token=%" PRIu64 " selected_token=%" PRIu64
               " candidate_count=%" PRIu64 "\n",
               local_node + 1U,
               decode_step,
               raw_sampled_token,
               selected_token,
               terminal_token->candidate_count);
        return false;
    }

    terminal_token->sampled_token = selected_token;
    terminal_token->text_checksum = selected_text_checksum;
    terminal_token->piece_word0 = selected_piece_word0;
    terminal_token->piece_word1 = selected_piece_word1;
    terminal_token->top_logit_bits = selected_logit_bits;
    if (selected_token != raw_sampled_token) {
        terminal_token->runner_up_token = raw_sampled_token;
        terminal_token->runner_up_logit_bits = raw_logit_bits;
        terminal_token->margin_milli = 0;
    }
    printf("[w4_guest] stage %s local=node%u"
           " step=%" PRIu64 " raw_token=%" PRIu64
           " selected_token=%" PRIu64 " selected_rank=%" PRIu64
           " runner_up=%" PRIu64
           " old_text_checksum=0x%016" PRIx64
           " new_text_checksum=0x%016" PRIx64
           " old_piece_word0=0x%016" PRIx64
           " old_piece_word1=0x%016" PRIx64
           " new_piece_word0=0x%016" PRIx64
           " new_piece_word1=0x%016" PRIx64
           " text_source=%s status=ok\n",
           stage_name ? stage_name : "qwen3_terminal_record_rewrite",
           local_node + 1U,
           decode_step,
           raw_sampled_token,
           selected_token,
           selected_index,
           terminal_token->runner_up_token,
           old_text_checksum,
           terminal_token->text_checksum,
           old_piece_word0,
           old_piece_word1,
           terminal_token->piece_word0,
           terminal_token->piece_word1,
           text_source ? text_source : "selected_candidate_text_metadata");
    return true;
}

int llm_infer_apply_top_k_sampler(
    const struct llm_sampler_config *config,
    struct llm_terminal_token_record *terminal_token,
    uint32_t local_node,
    uint64_t decode_step,
    uint64_t position,
    uint64_t *selected_token_out)
{
    uint64_t effective_top_k;
    uint64_t nucleus_count = 0;
    uint64_t sorted_indices[4] = {0, 1, 2, 3};
    int64_t scores[4] = {0};
    double weights[4] = {0};
    double total_weight = 0.0;
    double nucleus_weight = 0.0;
    double cumulative_weight = 0.0;
    double max_scaled_score = -1.0e300;
    double temperature;
    double top_p;
    double draw;
    double acc = 0.0;
    uint64_t selected_index = 0;
    uint64_t raw_token;
    uint64_t seed;
    uint64_t mixed;

    if (!config || !terminal_token || !selected_token_out) {
        return -1;
    }
    raw_token = terminal_token->sampled_token;
    *selected_token_out = raw_token;
    if (config->top_k == 1) {
        return llm_infer_rewrite_terminal_token_record_for_selected_candidate(
            terminal_token,
            local_node,
            decode_step,
            raw_token,
            raw_token,
            "llm_infer_sampler_terminal_record_rewrite",
            "greedy_candidate_text_metadata") ? 0 : -1;
    }
    if (terminal_token->candidate_count == 0 || terminal_token->candidate_count > 4) {
        fprintf(stderr,
                "[w4_guest] fail qwen3 sampler candidate_count invalid step=%" PRIu64
                " candidate_count=%" PRIu64 "\n",
                decode_step,
                terminal_token->candidate_count);
        return -1;
    }
    if (config->top_p_milli == 0 || config->top_p_milli > 1000 ||
        config->temperature_milli == 0) {
        fprintf(stderr,
                "[w4_guest] fail qwen3 sampler config invalid step=%" PRIu64
                " top_p_milli=%" PRIu64 " temperature_milli=%" PRIu64 "\n",
                decode_step,
                config->top_p_milli,
                config->temperature_milli);
        return -1;
    }
    effective_top_k =
        config->top_k == 0 || config->top_k > terminal_token->candidate_count ?
            terminal_token->candidate_count :
            config->top_k;
    temperature = (double)config->temperature_milli / 1000.0;
    top_p = (double)config->top_p_milli / 1000.0;
    for (uint64_t i = 0; i < terminal_token->candidate_count; ++i) {
        scores[i] = llm_infer_logit_score_milli(
            terminal_token->candidate_logit_bits[i],
            -(int64_t)i);
    }
    for (uint64_t i = 0; i < effective_top_k; ++i) {
        for (uint64_t j = i + 1; j < effective_top_k; ++j) {
            if (scores[sorted_indices[j]] > scores[sorted_indices[i]]) {
                uint64_t tmp = sorted_indices[i];

                sorted_indices[i] = sorted_indices[j];
                sorted_indices[j] = tmp;
            }
        }
    }
    for (uint64_t rank = 0; rank < effective_top_k; ++rank) {
        uint64_t candidate_index = sorted_indices[rank];
        double scaled_score =
            ((double)scores[candidate_index] / 1000.0) / temperature;

        if (scaled_score > max_scaled_score) {
            max_scaled_score = scaled_score;
        }
    }
    for (uint64_t rank = 0; rank < effective_top_k; ++rank) {
        uint64_t candidate_index = sorted_indices[rank];
        double scaled_score =
            ((double)scores[candidate_index] / 1000.0) / temperature;

        weights[candidate_index] = exp(scaled_score - max_scaled_score);
        if (!(weights[candidate_index] > 0.0) ||
            weights[candidate_index] != weights[candidate_index]) {
            weights[candidate_index] = 0.0;
        }
        total_weight += weights[candidate_index];
    }
    if (!(total_weight > 0.0)) {
        for (uint64_t rank = 0; rank < effective_top_k; ++rank) {
            weights[sorted_indices[rank]] = 1.0;
        }
        total_weight = (double)effective_top_k;
    }
    for (uint64_t rank = 0; rank < effective_top_k; ++rank) {
        uint64_t candidate_index = sorted_indices[rank];

        nucleus_weight += weights[candidate_index];
        cumulative_weight = nucleus_weight / total_weight;
        nucleus_count = rank + 1U;
        if (cumulative_weight >= top_p || rank + 1U == effective_top_k) {
            break;
        }
    }
    seed = config->seed ^
           llm_infer_sampler_mix64(decode_step) ^
           llm_infer_sampler_mix64(position << 1) ^
           llm_infer_sampler_mix64(terminal_token->logits_checksum) ^
           llm_infer_sampler_mix64(terminal_token->full_vocab_logits_checksum);
    mixed = llm_infer_sampler_mix64(seed);
    draw = ((double)(mixed >> 11) * (1.0 / 9007199254740992.0)) * nucleus_weight;
    for (uint64_t rank = 0; rank < nucleus_count; ++rank) {
        uint64_t candidate_index = sorted_indices[rank];

        acc += weights[candidate_index];
        if (draw < acc) {
            selected_index = candidate_index;
            break;
        }
    }
    *selected_token_out = terminal_token->candidate_tokens[selected_index];
    printf("[w4_guest] stage qwen3_sampler_token_select local=node%u"
           " step=%" PRIu64 " position=%" PRIu64
           " policy=top_k_top_p_temperature"
           " top_k=%" PRIu64 " effective_top_k=%" PRIu64
           " top_p_milli=%" PRIu64 " temperature_milli=%" PRIu64
           " nucleus_count=%" PRIu64
           " seed=%" PRIu64 " draw_unit_milli=%" PRIu64
           " total_weight_milli=%" PRIu64 " nucleus_weight_milli=%" PRIu64
           " raw_token=%" PRIu64 " selected_token=%" PRIu64
           " selected_rank=%" PRIu64 " source=terminal_logits status=ok\n",
           local_node + 1U,
           decode_step,
           position,
           config->top_k,
           effective_top_k,
           config->top_p_milli,
           config->temperature_milli,
           nucleus_count,
           config->seed,
           (uint64_t)((draw / nucleus_weight) * 1000.0),
           (uint64_t)(total_weight * 1000.0),
           (uint64_t)(nucleus_weight * 1000.0),
           raw_token,
           *selected_token_out,
           selected_index);
    return llm_infer_rewrite_terminal_token_record_for_selected_candidate(
        terminal_token,
        local_node,
        decode_step,
        raw_token,
        *selected_token_out,
        "llm_infer_sampler_terminal_record_rewrite",
        "sampler_selected_candidate_text_metadata") ? 0 : -1;
}
