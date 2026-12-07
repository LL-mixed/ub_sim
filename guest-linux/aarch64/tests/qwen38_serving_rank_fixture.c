#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define HIDDEN_BYTES (16 * 5120 * 2)

struct read_metrics {
    uint64_t reads, read_bytes, read_ns, copied_bytes, copy_ns;
};

static unsigned char incoming[2 * HIDDEN_BYTES];
static unsigned position, next_step;

int w5_pypto_rank_open(void **rank)
{
    *rank = &next_step;
    return 0;
}

int w5_qwen38_begin(void *rank, uint32_t node, uint64_t step, uint64_t bytes,
                   void **input, uint64_t *previous)
{
    assert(rank == &next_step && node == 7 && step == next_step);
    assert(bytes == (step ? HIDDEN_BYTES : 2 * HIDDEN_BYTES));
    *input = incoming;
    *previous = step ? 11 : 0;
    return 0;
}

int w5_qwen38_stage_open(const char *bundle, const char *runtime, size_t rank,
                        bool copy_local, void **stage)
{
    assert(*bundle && *runtime && rank == 7 && !copy_local);
    *stage = &position;
    return 0;
}

int w5_qwen38_stage_run(void *stage, uint64_t token, const void *input,
                       size_t bytes, unsigned char *output, float *logits,
                       struct read_metrics *metrics)
{
    const uint64_t tokens[] = {73, 74, 11};
    assert(stage == &position && position < 3 && token == tokens[position]);
    assert(input == incoming + (position == 1 ? HIDDEN_BYTES : 0));
    assert(bytes == HIDDEN_BYTES && (logits != NULL) == (position != 0));
    output[0] = 42;
    if (logits) {
        logits[11] = 10;
        logits[12] = 10;
    }
    *metrics = (struct read_metrics){1, bytes, 10, 0, 0};
    ++position;
    return 0;
}

int w5_qwen38_publish(void *rank, uint64_t step, const unsigned char *hidden,
                      uint64_t bytes, uint64_t token, uint64_t checksum,
                      uint64_t reads, uint64_t read_bytes)
{
    assert(rank == &next_step && step == next_step && hidden[0] == 42);
    assert(token == 11 && checksum && reads == (step ? 1 : 2) && read_bytes == bytes);
    ++next_step;
    return 0;
}

int w5_pypto_rank_finish(void *rank)
{
    assert(rank == &next_step && next_step == 2 && position == 3);
    return getenv("W5_TEST_FAIL_FINISH") ? 7 : 0;
}

int w5_qwen38_stage_close(void **stage)
{
    assert(*stage == &position);
    *stage = NULL;
    return 0;
}

int w5_pypto_rank_close(void **rank)
{
    assert(*rank == &next_step);
    *rank = NULL;
    return 0;
}

int w5_pypto_rank_step(void *rank, uint64_t step, const uint32_t *tokens, size_t count)
{
    (void)rank;
    (void)step;
    (void)tokens;
    (void)count;
    return -1;
}

void w5_pypto_rank_restart_worker(void *rank)
{
    (void)rank;
    abort();
}
