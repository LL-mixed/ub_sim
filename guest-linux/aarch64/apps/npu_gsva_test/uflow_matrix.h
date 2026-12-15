/* Simulator-only provider exercise. The NPU windows are GSVA-backed,
 * with no independent physical HBM timing or capacity model. Guest 0
 * holds the only managed table. Guest 1 only fills and verifies its bytes. */
#include "mem_service_allocation.h"
#include <inttypes.h>
#include <time.h>

#define UNIT MEM_SERVICE_RANGE_UNIT
#define MATRIX_CHECK(x) do { if (!(x)) { \
    fprintf(stderr, TAG "matrix_error line=%d check=%s errno=%d\n", __LINE__, #x, errno); \
    return -1; } } while (0)

struct matrix_op {
    const char *name;
    unsigned src, src_slot, dst, dst_slot, seed;
};

static const struct matrix_op ops[] = {
    {"ddr_read", 1, 0, 0, 0, 17},
    {"ddr_write", 0, 0, 1, 2, 17},
    {"local_import", 0, 0, 0, 1, 17},
    {"hbm_pull", 1, 1, 0, 2, 89},
    {"hbm_push", 0, 1, 1, 3, 17},
    {"hbm_to_ddr", 0, 2, 1, 4, 89},
    {"ddr_readback", 1, 4, 0, 3, 89},
};

static struct mem_service_managed_table catalog;
static struct obmm_helpers_region home = {.fd = -1};
static uint64_t versions[2][5];

static uint64_t matrix_offset(unsigned slot)
{
    return (2*slot + 1)*UNIT;
}

static uint8_t *window(unsigned owner, unsigned slot)
{
    uint8_t *base = owner == (unsigned)node_idx ? home.addr : peer_region.addr;
    return base + matrix_offset(slot);
}

static uint8_t pattern(unsigned seed, size_t i)
{
    return (uint8_t)(seed + i*31 + i/251);
}

static uint64_t fingerprint(unsigned seed)
{
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < UNIT; ++i) h = (h ^ pattern(seed, i))*1099511628211ULL;
    return h;
}

static int verify_home(unsigned slot, unsigned seed, unsigned step)
{
    const uint8_t *p = window(node_idx, slot);
    uint64_t h = 14695981039346656037ULL;
    __sync_synchronize();
    for (size_t i = 0; i < UNIT; ++i) {
        MATRIX_CHECK(p[i] == pattern(seed, i));
        h = (h ^ p[i])*1099511628211ULL;
    }
    for (int i = 0; i < 64; ++i)
        MATRIX_CHECK(p[i-64] == 0xa5 && p[UNIT+i] == 0xa5);
    printf("UFLOW_OWNER step=%u node=%d slot=%u bytes=65536 guard=128 hash=%016" PRIx64 "\n",
           step, node_idx, slot, h);
    return 0;
}

static int wait_word(volatile uint64_t *word, uint64_t value)
{
    long deadline = obmm_now_ms() + 90000;
    while (*word != value) {
        if (obmm_now_ms() >= deadline) return -1;
        usleep(1000);
    }
    __sync_synchronize();
    return 0;
}

static int owner_loop(volatile uint64_t *mail)
{
    for (unsigned slot = 0; slot < 2; ++slot) {
        unsigned seed = slot ? 89 : 17;
        for (size_t i = 0; i < UNIT; ++i) window(1, slot)[i] = pattern(seed, i);
        MATRIX_CHECK(!verify_home(slot, seed, 0));
    }
    __sync_synchronize();
    mail[1] = 100;
    for (unsigned i = 0; i < sizeof(ops)/sizeof(ops[0]); ++i) {
        if (ops[i].dst != 1) continue;
        MATRIX_CHECK(!wait_word(mail, i+1));
        MATRIX_CHECK(!verify_home(ops[i].dst_slot, ops[i].seed, i+1));
        mail[2] = fingerprint(ops[i].seed);
        __sync_synchronize();
        mail[1] = i+1;
    }
    return wait_word(mail, 99);
}

static int admit_windows(void)
{
    mem_service_managed_table_init(&catalog);
    catalog.pool_limit = 2*GSVA_SEG_SIZE;
    for (unsigned n = 0; n < 2; ++n) {
        const struct obmm_gsva_segment_desc_v1 *d = n ? &peer_desc : &local_desc;
        const char *name = n ? "nodeB" : "nodeA";
        struct mem_service_managed_request request = {
            .key = name, .home_node_id = name, .session_id = "matrix",
            .idempotency_key = name, .size_bytes = d->size, .alignment_bytes = UNIT,
            .capabilities = MEM_SERVICE_MANAGED_CAP_MAP, .home_incarnation = d->epoch,
        };
        struct mem_service_managed_view v;
        MATRIX_CHECK(!mem_service_managed_allocate_range(&catalog, &request, &v));
        MATRIX_CHECK(v.generation == n+1 && d->size == GSVA_SEG_SIZE);
        MATRIX_CHECK(!mem_service_managed_publish(&catalog, name, name, d->epoch,
            v.generation, (const uint8_t *)&d->segment_id, sizeof(d->segment_id),
            d->home_va, d->size, &v));
    }
    return 0;
}

static uint64_t matrix_time(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec*UINT64_C(1000000000) + t.tv_nsec;
}

static void matrix_desc(struct ub_npu_buffer_desc_v1 *out, unsigned owner,
                         unsigned slot, bool write)
{
    const struct obmm_gsva_segment_desc_v1 *d = owner ? &peer_desc : &local_desc;
    out->role = write ? NPU_BUF_OUTPUT : NPU_BUF_INPUT;
    out->access = write ? NPU_ACCESS_WRITE : NPU_ACCESS_READ;
    out->gsva_base = d->home_va + matrix_offset(slot);
    out->bytes = UNIT;
    init_peer_key_from_desc(d, &out->key);
    out->token_id = d->token_id;
    out->token_value = d->token_value;
}

static int execute_matrix_op(const struct matrix_op *op, unsigned step)
{
    if (step <= 2) {
        memcpy(window(op->dst, op->dst_slot), window(op->src, op->src_slot), UNIT);
        __sync_synchronize();
        return 0;
    }
    struct ub_npu_cmd_v1 cmd = {
        .version = 1, .opcode = NPU_OP_MEMCOPY, .req_id = 0x9000 + step,
        .source_cna = local_cna, .desc_count = 2,
    };
    struct ub_npu_cpl_v1 cpl = {0};
    matrix_desc(&cmd.descs[0], op->src, op->src_slot, false);
    matrix_desc(&cmd.descs[1], op->dst, op->dst_slot, true);
    MATRIX_CHECK(!npu_submit_and_wait(&cmd, &cpl));
    printf("UFLOW_DEVICE step=%u req=%" PRIu64 " status=%u read=%" PRIu64
           " written=%" PRIu64 "\n", step, (uint64_t)cpl.req_id, cpl.status,
           (uint64_t)cpl.bytes_read, (uint64_t)cpl.bytes_written);
    MATRIX_CHECK(cpl.status == NPU_OK && cpl.req_id == cmd.req_id &&
                 cpl.bytes_read == UNIT && cpl.bytes_written == UNIT);
    return 0;
}

static int matrix_step(unsigned i, volatile uint64_t *mail)
{
    const struct matrix_op *p = &ops[i];
    unsigned step = i+1;
    struct mem_service_transfer r = {
        .session = "matrix", .node = "nodeA", .incarnation = local_desc.epoch,
        .source = p->src+1, .source_offset = matrix_offset(p->src_slot),
        .destination = p->dst+1, .destination_offset = matrix_offset(p->dst_slot),
        .source_version = versions[p->src][p->src_slot],
        .owner_incarnation = p->dst ? peer_desc.epoch : local_desc.epoch,
        .length = UNIT, .checksum = fingerprint(p->seed), .operation = step,
    }, receipt;
    bool dispatch = false;
#define TRANSITION(a) mem_service_transfer_transition(&catalog, MEM_SERVICE_TRANSFER_##a, \
                                                      &r, &receipt, &dispatch)
    MATRIX_CHECK(!TRANSITION(PREPARE));
    r.read_id = receipt.read_id;
    r.write_id = receipt.write_id;
    MATRIX_CHECK(!TRANSITION(SUBMIT) && dispatch);
    uint64_t begin = matrix_time();
    if (execute_matrix_op(p, step)) {
        (void)TRANSITION(UNKNOWN);
        return -1;
    }
    uint64_t duration = matrix_time() - begin;
    r.completion = step <= 2 ? step : 0x9000 + step;
    MATRIX_CHECK(!TRANSITION(COMPLETE) && !receipt.published);
    if (p->dst == 1) {
        mail[0] = step;
        if (wait_word(mail+1, step) || mail[2] != r.checksum) {
            (void)TRANSITION(UNKNOWN);
            return -1;
        }
    } else if (verify_home(p->dst_slot, p->seed, step)) {
        (void)TRANSITION(UNKNOWN);
        return -1;
    }
    MATRIX_CHECK(!TRANSITION(VISIBLE) && receipt.published);
    versions[p->dst][p->dst_slot] = receipt.published;
    printf("UFLOW_STEP step=%u path=%s src=%u dst=%u source_version=%" PRIu64
           " version=%" PRIu64 " bytes=65536 extra_guest_bytes=0 device_scratch=%u"
           " elapsed_ns=%" PRIu64 " hash=%016" PRIx64 "\n",
           step, p->name, p->src, p->dst, r.source_version, receipt.published,
           step <= 2 ? 0U : 65536U, duration, r.checksum);
#undef TRANSITION
    return 0;
}

static int executor_loop(volatile uint64_t *mail)
{
    MATRIX_CHECK(!admit_windows());
    MATRIX_CHECK(!wait_word(mail+1, 100));
    /* The owner initialized and verified two distinct source ranges. */
    for (unsigned slot = 0; slot < 2; ++slot) {
        struct mem_service_managed_mapping lease;
        struct mem_service_range r = {matrix_offset(slot), UNIT, 0, true, false};
        MATRIX_CHECK(!mem_service_range_begin(&catalog, "nodeB", 2, "matrix",
                                              "nodeB", peer_desc.epoch, r, &lease));
        MATRIX_CHECK(!mem_service_range_finish(&catalog, &lease, "nodeB", peer_desc.epoch,
                                               MEM_SERVICE_RANGE_COMPLETE));
        struct mem_service_managed_view v;
        MATRIX_CHECK(!mem_service_managed_inspect(&catalog, "nodeB", &v));
        versions[1][slot] = v.version;
    }
    for (unsigned i = 0; i < sizeof(ops)/sizeof(ops[0]); ++i)
        MATRIX_CHECK(!matrix_step(i, mail));
    mail[0] = 99;
    return 0;
}

static int matrix_barrier(uint64_t generation)
{
    struct obmm_helpers_meta metas[OBMM_POOL_HELPERS_MAX_NODES] = {0};
    bool got[OBMM_POOL_HELPERS_MAX_NODES] = {false};
    MATRIX_CHECK(!obmm_bootstrap_publish(obmm_fd, node_idx, node_count, generation, &local_meta));
    MATRIX_CHECK(!obmm_bootstrap_lookup(obmm_fd, local_cna, node_count, generation, metas, got));
    return 0;
}

static int run_matrix(void)
{
    MATRIX_CHECK(node_count == 2 && peer_count == 1 && (node_idx == 0 || node_idx == 1));
    MATRIX_CHECK(!obmm_map_gsva_region_at(local_meta.export_mem_id,
        (void *)(uintptr_t)local_desc.home_va, GSVA_SEG_SIZE, false, &home));
    for (unsigned i = 0; i < 5; ++i) {
        uint8_t *base = window(node_idx, i);
        memset(base-64, 0xa5, UNIT+128);
    }
    volatile uint64_t *mail = (uint64_t *)((uint8_t *)home.addr + 30*UNIT);
    mail[0] = mail[1] = mail[2] = 0;
    MATRIX_CHECK(!matrix_barrier(GSVA_GENERATION+2));
    MATRIX_CHECK(!setup_peer_context(0));
    if (node_idx == 0) {
        MATRIX_CHECK(!executor_loop((uint64_t *)((uint8_t *)peer_region.addr + 30*UNIT)));
        obmm_unmap_region(&peer_region);
        MATRIX_CHECK(!obmm_do_unimport(obmm_fd, import_mem_id));
        import_mem_id = 0;
    } else MATRIX_CHECK(!owner_loop(mail));
    MATRIX_CHECK(!matrix_barrier(GSVA_GENERATION+3));
    /* A bootstrap record must name a live export. A keeps its own mailbox
     * mapped until B confirms it has released the remote backing. */
    if (node_idx == 1) {
        obmm_unmap_region(&home);
        MATRIX_CHECK(!obmm_do_unexport(obmm_fd, local_meta.export_mem_id));
        volatile uint64_t *ack = (uint64_t *)((uint8_t *)peer_region.addr + 30*UNIT);
        ack[0] = local_desc.segment_id;
        __sync_synchronize();
        obmm_unmap_region(&peer_region);
        MATRIX_CHECK(!obmm_do_unimport(obmm_fd, import_mem_id));
    } else {
        MATRIX_CHECK(!wait_word(mail, peer_desc.segment_id));
        obmm_unmap_region(&home);
        MATRIX_CHECK(!obmm_do_unexport(obmm_fd, local_meta.export_mem_id));
    }
    if (node_idx == 0) {
        struct mem_service_managed_view v;
        for (unsigned n = 0; n < 2; ++n) {
            const char *key = n ? "nodeB" : "nodeA";
            MATRIX_CHECK(!mem_service_managed_retire(&catalog, key, true, n+1, &v));
            MATRIX_CHECK(!mem_service_managed_reclaim(&catalog, key, key,
                n ? peer_desc.epoch : local_desc.epoch, n+1, true, &v));
        }
        MATRIX_CHECK(mem_service_pool_reserved(&catalog) == 0);
    }
    close(obmm_fd);
    printf("UFLOW_DRAIN node=%d imports=0 exports=0 reserved=0\n", node_idx);
    return 0;
}
