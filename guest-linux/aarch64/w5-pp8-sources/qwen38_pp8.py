"""Single-token PP8 stage entries for the BF16 Qwen3.8-27B PyPTO graph."""

import pypto.language as pl

from full_network_core import (
    ATTN_HEAD_DIM, CHANNEL_TILE, HEAD_DIM, HIDDEN, KV_WIDTH, MAX_SEQUENCE,
    MLP_WIDTH, QKV, Q_WIDTH, ROTARY_DIM, TOKENS_PAD, VALUE_HEADS, VALUE_WIDTH,
    VOCAB, attention_step_full, delta_decode_into, final_logits,
)

LAYERS = 8
DELTA = 6
ATTENTION = 2


@pl.jit
def pp_embedding(
    token_ids: pl.Tensor[[MAX_SEQUENCE], pl.INT64],
    position: pl.Scalar[pl.INDEX],
    embedding: pl.Tensor[[VOCAB, HIDDEN], pl.BF16],
    output: pl.Out[pl.Tensor[[TOKENS_PAD, HIDDEN], pl.BF16]],
):
    for block in pl.spmd(HIDDEN // CHANNEL_TILE, name_hint="pp_token_embedding"):
        col = block * CHANNEL_TILE
        token = pl.cast(pl.tensor.read(token_ids, [position]), target_type=pl.INDEX)
        output[0:1, col:col + CHANNEL_TILE] = embedding[token:token + 1, col:col + CHANNEL_TILE]
        output[1:TOKENS_PAD, col:col + CHANNEL_TILE] = pl.full(
            [TOKENS_PAD - 1, CHANNEL_TILE], dtype=pl.BF16, value=0.0
        )
    return output


@pl.jit
def pp_stage(
    incoming: pl.Tensor[[TOKENS_PAD, HIDDEN], pl.BF16],
    position: pl.Scalar[pl.INDEX],
    input_norms: pl.Tensor[[LAYERS, 1, HIDDEN], pl.BF16],
    post_norms: pl.Tensor[[LAYERS, 1, HIDDEN], pl.BF16],
    mlp_gates: pl.Tensor[[LAYERS, MLP_WIDTH, HIDDEN], pl.BF16],
    mlp_ups: pl.Tensor[[LAYERS, MLP_WIDTH, HIDDEN], pl.BF16],
    mlp_downs: pl.Tensor[[LAYERS, HIDDEN, MLP_WIDTH], pl.BF16],
    delta_qkvs: pl.Tensor[[DELTA, QKV, HIDDEN], pl.BF16],
    delta_convs: pl.Tensor[[DELTA, 4, QKV], pl.BF16],
    delta_as: pl.Tensor[[DELTA, 128, HIDDEN], pl.BF16],
    delta_bs: pl.Tensor[[DELTA, 128, HIDDEN], pl.BF16],
    delta_zs: pl.Tensor[[DELTA, VALUE_WIDTH, HIDDEN], pl.BF16],
    delta_a_logs: pl.Tensor[[DELTA, 1, 128], pl.BF16],
    delta_dt_biases: pl.Tensor[[DELTA, 1, 128], pl.BF16],
    delta_norms: pl.Tensor[[DELTA, 1, HEAD_DIM], pl.BF16],
    delta_outs: pl.Tensor[[DELTA, HIDDEN, VALUE_WIDTH], pl.BF16],
    attn_qs: pl.Tensor[[ATTENTION, 2 * Q_WIDTH, HIDDEN], pl.BF16],
    attn_ks: pl.Tensor[[ATTENTION, KV_WIDTH, HIDDEN], pl.BF16],
    attn_vs: pl.Tensor[[ATTENTION, KV_WIDTH, HIDDEN], pl.BF16],
    attn_q_norms: pl.Tensor[[ATTENTION, 1, ATTN_HEAD_DIM], pl.BF16],
    attn_k_norms: pl.Tensor[[ATTENTION, 1, ATTN_HEAD_DIM], pl.BF16],
    attn_outs: pl.Tensor[[ATTENTION, HIDDEN, Q_WIDTH], pl.BF16],
    cos_table: pl.Tensor[[MAX_SEQUENCE, ROTARY_DIM], pl.BF16],
    sin_table: pl.Tensor[[MAX_SEQUENCE, ROTARY_DIM], pl.BF16],
    conv_states: pl.InOut[pl.Tensor[[DELTA, TOKENS_PAD, QKV], pl.BF16]],
    recurrent_states: pl.InOut[pl.Tensor[[DELTA, VALUE_HEADS, HEAD_DIM, HEAD_DIM], pl.FP32]],
    key_states: pl.InOut[pl.Tensor[[ATTENTION, MAX_SEQUENCE, KV_WIDTH], pl.BF16]],
    value_states: pl.InOut[pl.Tensor[[ATTENTION, MAX_SEQUENCE, KV_WIDTH], pl.BF16]],
    output: pl.Out[pl.Tensor[[TOKENS_PAD, HIDDEN], pl.BF16]],
):
    cos = pl.slice(cos_table, [TOKENS_PAD, ROTARY_DIM], [position, 0])
    sin = pl.slice(sin_table, [TOKENS_PAD, ROTARY_DIM], [position, 0])
    hidden = incoming
    for group in pl.unroll(ATTENTION):
        for phase in pl.unroll(3):
            layer = group * 4 + phase
            idx = group * 3 + phase
            next_hidden = pl.create_tensor([TOKENS_PAD, HIDDEN], dtype=pl.BF16)
            conv = pl.create_tensor([TOKENS_PAD, QKV], dtype=pl.BF16)
            recurrent = pl.create_tensor([VALUE_HEADS, HEAD_DIM, HEAD_DIM], dtype=pl.FP32)
            delta_decode_into(
                hidden, input_norms[layer], delta_qkvs[idx], delta_convs[idx],
                delta_as[idx], delta_bs[idx], delta_zs[idx], delta_a_logs[idx],
                delta_dt_biases[idx], delta_norms[idx], delta_outs[idx],
                post_norms[layer], mlp_gates[layer], mlp_ups[layer], mlp_downs[layer],
                conv_states[idx], recurrent_states[idx], next_hidden, conv, recurrent,
            )
            for block in pl.spmd(QKV // CHANNEL_TILE, name_hint="pp_commit_conv"):
                col = block * CHANNEL_TILE
                conv_states[idx, :, col:col + CHANNEL_TILE] = conv[:, col:col + CHANNEL_TILE]
            for head in pl.spmd(VALUE_HEADS, name_hint="pp_commit_recurrent"):
                recurrent_states[idx, head, :, :] = recurrent[head, :, :]
            hidden = next_hidden

        layer = group * 4 + 3
        next_hidden = pl.create_tensor([TOKENS_PAD, HIDDEN], dtype=pl.BF16)
        key = pl.create_tensor([MAX_SEQUENCE, KV_WIDTH], dtype=pl.BF16)
        value = pl.create_tensor([MAX_SEQUENCE, KV_WIDTH], dtype=pl.BF16)
        attention_step_full(
            hidden, input_norms[layer], attn_qs[group], attn_ks[group], attn_vs[group],
            attn_q_norms[group], attn_k_norms[group], attn_outs[group], cos, sin,
            post_norms[layer], mlp_gates[layer], mlp_ups[layer], mlp_downs[layer],
            key_states[group], value_states[group], position, next_hidden, key, value,
        )
        for block in pl.spmd(MAX_SEQUENCE * (KV_WIDTH // CHANNEL_TILE), name_hint="pp_commit_kv"):
            row = block // (KV_WIDTH // CHANNEL_TILE)
            col = (block % (KV_WIDTH // CHANNEL_TILE)) * CHANNEL_TILE
            key_states[group, row:row + 1, col:col + CHANNEL_TILE] = key[row:row + 1, col:col + CHANNEL_TILE]
            value_states[group, row:row + 1, col:col + CHANNEL_TILE] = value[row:row + 1, col:col + CHANNEL_TILE]
        hidden = next_hidden
    for block in pl.spmd(HIDDEN // CHANNEL_TILE, name_hint="pp_hidden_output"):
        col = block * CHANNEL_TILE
        output[:, col:col + CHANNEL_TILE] = hidden[:, col:col + CHANNEL_TILE]
    return conv_states, recurrent_states, key_states, value_states, output


@pl.jit
def pp_logits(
    hidden: pl.Tensor[[TOKENS_PAD, HIDDEN], pl.BF16],
    final_norm: pl.Tensor[[1, HIDDEN], pl.BF16],
    lm_head: pl.Tensor[[VOCAB, HIDDEN], pl.BF16],
    logits: pl.Out[pl.Tensor[[1, VOCAB], pl.FP32]],
):
    final_logits(hidden, final_norm, lm_head, logits)
    return logits
