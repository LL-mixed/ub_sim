/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#define _POSIX_C_SOURCE 200809L
#include "w5_managed_timing.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static _Thread_local struct w5_managed_timing *current_span;

static int clock_ns(clockid_t clock, uint64_t *out)
{
    struct timespec value;
    if (clock_gettime(clock, &value)) return -1;
    *out = (uint64_t)value.tv_sec * UINT64_C(1000000000) +
           (uint64_t)value.tv_nsec;
    return 0;
}

void w5_managed_timing_begin(struct w5_managed_timing *span,
    const char *stage, uint64_t identity, bool detached)
{
    const char *enabled = getenv("SIM_W5_MANAGED_TIMING");
    memset(span, 0, sizeof(*span));
    if (!enabled || strcmp(enabled, "1") || !stage) return;
    if (clock_ns(CLOCK_MONOTONIC, &span->wall_start) ||
        clock_ns(CLOCK_PROCESS_CPUTIME_ID, &span->cpu_start)) return;
    span->stage = stage;
    span->identity = identity;
    span->detached = detached;
    span->active = true;
    if (!detached) {
        span->parent = current_span;
        current_span = span;
    }
}

int w5_managed_timing_end(struct w5_managed_timing *span, int rc)
{
    uint64_t wall_end, cpu_end, wall, cpu;
    if (!span->active) return rc;
    span->active = false;
    if (!span->detached) current_span = span->parent;
    if (clock_ns(CLOCK_MONOTONIC, &wall_end) ||
        clock_ns(CLOCK_PROCESS_CPUTIME_ID, &cpu_end) ||
        wall_end < span->wall_start || cpu_end < span->cpu_start) return rc;
    wall = wall_end - span->wall_start;
    cpu = cpu_end - span->cpu_start;
    if (span->parent) {
        span->parent->child_wall += wall;
        span->parent->child_cpu += cpu;
    }
    fprintf(stderr, "[w5_managed_timing] schema=1 stage=%s identity=%" PRIu64
        " scope=%s start_ns=%" PRIu64 " end_ns=%" PRIu64
        " wall_ns=%" PRIu64 " cpu_ns=%" PRIu64
        " exclusive_wall_ns=%" PRIu64 " exclusive_cpu_ns=%" PRIu64
        " rc=%d\n", span->stage, span->identity,
        span->detached ? "submit_to_cq" : "synchronous",
        span->wall_start, wall_end, wall, cpu,
        wall >= span->child_wall ? wall - span->child_wall : 0,
        cpu >= span->child_cpu ? cpu - span->child_cpu : 0, rc);
    return rc;
}
