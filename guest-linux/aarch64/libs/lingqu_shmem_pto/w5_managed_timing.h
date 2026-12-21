/* SPDX-License-Identifier: LicenseRef-MITNC-1.0 */
#ifndef W5_MANAGED_TIMING_H
#define W5_MANAGED_TIMING_H

#include <stdbool.h>
#include <stdint.h>

struct w5_managed_timing {
    const char *stage;
    uint64_t identity;
    uint64_t wall_start, cpu_start, child_wall, child_cpu;
    struct w5_managed_timing *parent;
    bool active, detached;
};

void w5_managed_timing_begin(struct w5_managed_timing *span,
    const char *stage, uint64_t identity, bool detached);
int w5_managed_timing_end(struct w5_managed_timing *span, int rc);

#define W5_MANAGED_MEASURE(result, label, identity, expression) do { \
    struct w5_managed_timing measured_span; \
    w5_managed_timing_begin(&measured_span, label, identity, false); \
    (result) = (expression); \
    w5_managed_timing_end(&measured_span, result); \
} while (0)

#endif
