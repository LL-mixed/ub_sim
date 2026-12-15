/* HOST unit fixture: named synthetic mappings/buffers only, no Guest or device.
 * The test inserts the actual UMMU and GSVA CPU functions at the
 * marker below. Translation/coherence boundary mocks do not access real RAM.
 */
#include <assert.h>
#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define PAGE 4096ULL
#define HOME 0x1000000ULL
#define BUFFER_PA 0x2000000ULL
#define SIM_DEC_PAGE_SIZE PAGE
#define SIM_DEC_MAP_SOURCE_GVA_MANAGER 2
#define GSVA_ADDRESS_PROFILE_STRICT_GSVA 1
#define GSVA_ADDRESS_PROFILE_COMPAT_GSVA 2
#define IOMMU_RW 3
#define TECTE_ST_MODE_S1 2
#define EVT_NONE 0
#define UMMU_PTW_ERR_NONE 0
enum {
    GSVA_OK = 0,
    GSVA_ERR_ROUTE_MISSING = -20,
    GSVA_ERR_COH_TIMEOUT = -21,
    GSVA_ERR_TLB_STALE = -22,
    GSVA_ERR_SEGMENT_RETIRED = -23,
    GSVA_ERR_COH_PENDING = -24
};
enum { GSVA_COH_I, GSVA_COH_M, GSVA_COH_E, GSVA_COH_RETIRED, GSVA_COH_TIMEOUT };
typedef struct {
    unsigned cna;
} UBDevice;
typedef struct UMMUState {
    void *ummu_devs;
} UMMUState;
typedef struct {
    UMMUState *ummu;
    UBDevice *udev;
} UMMUDevice;
typedef struct {
    int st_mode;
} UMMUTransCfg;
typedef struct {
    int type;
} UMMUEventInfo;
typedef struct {
    int type;
} UMMUPTWEventInfo;
typedef struct {
    void *target_as;
    uint64_t iova, translated_addr, addr_mask;
    int perm;
} IOMMUTLBEntry;
typedef struct {
    uint64_t home_va, size, segment_id;
} GsvaKey;
typedef struct {
    GsvaKey key;
    uint64_t local_va, local_pa, remote_uba;
    unsigned source, address_profile, home_cna, backing_token_id;
    bool direct_home_backing;
    struct {
        unsigned token_id, token_value;
    } token;
} GsvaRouteEntry;
typedef struct {
    GsvaKey key;
    int state;
    uint64_t epoch;
} GsvaCohObject;
typedef struct {
    UBDevice parent;
    UMMUState *ummu;
} BusControllerDev;
static int address_space_memory, other_space;
static UMMUState ummu;
static BusControllerDev controller;
static UMMUDevice device;
static struct {
    BusControllerDev *ubc_dev;
} bus;
static struct {
    void *unused;
    typeof(bus) *bcs;
} decoder;
static typeof(decoder) *g_sim_decoder = &decoder;
static GsvaRouteEntry route;
static GsvaCohObject coherence;
static int g_gsva_routes, g_gsva_coh;
static bool g_gsva_initialized;
static struct {
    uint64_t epoch;
} g_gsva_tlb_stable[1];
static unsigned decode_tid, expected_tid = 67;
static int decode_error, map_mode, walk_error, coherence_error, stale_error, walks;
static bool have_device, have_route, enabled;
static uint64_t masks[8], frames[8];
static bool mapped[8];
static uint8_t buffers[16][PAGE];
static size_t buffer_accesses;

static void *g_hash_table_lookup(void *table, void *key)
{
    return table && have_device && key == &controller.parent ? &device : NULL;
}
static int ummu_decode_config_tid(UMMUDevice *dev, UMMUTransCfg *cfg,
                                  UMMUEventInfo *event, uint32_t tid)
{
    (void)dev;
    (void)event;
    decode_tid = tid;
    cfg->st_mode = map_mode;
    return decode_error ? decode_error : tid == expected_tid ? 0 : -EACCES;
}
static void ummu_ptw(UMMUTransCfg *cfg, uint64_t iova, IOMMUTLBEntry *entry,
                     UMMUPTWEventInfo *error)
{
    (void)cfg;
    walks++;
    if (walk_error == 1 || iova < HOME || (iova - HOME) / PAGE >= 8 ||
        !mapped[(iova - HOME) / PAGE]) {
        error->type = 1;
        return;
    }
    size_t index = (iova - HOME) / PAGE;
    entry->addr_mask = masks[index];
    entry->iova = iova & ~entry->addr_mask;
    entry->translated_addr = frames[index];
    if (walk_error == 2) {
        entry->target_as = &other_space;
    }
}
static bool gsva_arm_mmu_enabled(void)
{
    return enabled;
}
static GsvaRouteEntry *gsva_route_lookup_va(void *table, uint64_t a, uint64_t b,
                                            uint64_t va)
{
    (void)table;
    (void)a;
    (void)b;
    return have_route && va >= route.local_va && va - route.local_va < route.key.size
               ? &route
               : NULL;
}
static int gsva_coh_write_acquire_tx(void *a, void *b, BusControllerDev *c,
                                     GsvaKey *d, unsigned e, unsigned f, unsigned g)
{
    (void)a;
    (void)b;
    (void)c;
    (void)d;
    (void)e;
    (void)f;
    (void)g;
    return coherence_error;
}
#define gsva_coh_read_acquire_tx gsva_coh_write_acquire_tx
static GsvaCohObject *gsva_coh_lookup(void *table, GsvaKey *key)
{
    (void)table;
    (void)key;
    return &coherence;
}
static void gsva_tlb_stable_flush_key(GsvaKey *key, const char *reason)
{
    (void)key;
    (void)reason;
}
static int gsva_tlb_stale_check(uint64_t va, uint64_t epoch)
{
    (void)va;
    (void)epoch;
    return stale_error;
}
static unsigned gsva_tlb_stable_index(uint64_t va)
{
    (void)va;
    return 0;
}
static bool gsva_tlb_stable_matches(uint64_t va, uint64_t epoch, uint64_t segment)
{
    (void)va;
    (void)epoch;
    (void)segment;
    return false;
}
static void gsva_tlb_stable_set(uint64_t va, uint64_t epoch, uint64_t segment)
{
    (void)va;
    (void)epoch;
    (void)segment;
}
static bool ubc_trace_data_path_enabled(void)
{
    return false;
}
static const char *gsva_coh_state_name(int state)
{
    (void)state;
    return "fixture";
}
static void qemu_log(const char *format, ...)
{
    (void)format;
}

/* INSERT_VERIFIED_PRODUCTION_FUNCTIONS */

static void reset(void)
{
    memset(buffers, 0x5a, sizeof(buffers));
    buffer_accesses = 0;
    ummu.ummu_devs = &ummu;
    controller = (BusControllerDev){.parent = {.cna = 10}, .ummu = &ummu};
    device = (UMMUDevice){.ummu = &ummu, .udev = &controller.parent};
    bus.ubc_dev = &controller;
    decoder.bcs = &bus;
    route =
        (GsvaRouteEntry){.key = {.home_va = HOME, .size = 3 * PAGE, .segment_id = 9},
                         .local_va = HOME,
                         .remote_uba = HOME,
                         .local_pa = BUFFER_PA,
                         .source = SIM_DEC_MAP_SOURCE_GVA_MANAGER,
                         .address_profile = GSVA_ADDRESS_PROFILE_STRICT_GSVA,
                         .home_cna = 10,
                         .backing_token_id = 67,
                         .direct_home_backing = true,
                         .token = {.token_id = 2, .token_value = 0}};
    coherence = (GsvaCohObject){.key = route.key, .state = GSVA_COH_M, .epoch = 1};
    decode_tid = 0;
    expected_tid = 67;
    decode_error = 0;
    map_mode = TECTE_ST_MODE_S1;
    walk_error = 0;
    coherence_error = 0;
    stale_error = 0;
    walks = 0;
    have_device = true;
    have_route = true;
    enabled = true;
    g_gsva_initialized = true;
    for (size_t i = 0; i < 8; i++) {
        mapped[i] = true;
        masks[i] = PAGE - 1;
        frames[i] = BUFFER_PA + i * PAGE;
    }
}
static bool access_range(uint64_t offset, uint8_t *data, size_t bytes, bool write)
{
    if (!bytes || offset > route.key.size || bytes > route.key.size - offset) {
        return false;
    }
    for (size_t i = 0; i < bytes;) {
        uint64_t va = HOME + offset + i, page = 0, span = 0;
        size_t inside = va & (PAGE - 1), chunk = PAGE - inside;
        if (chunk > bytes - i) {
            chunk = bytes - i;
        }
        if (gsva_arm_mmu_translate_full(va, write, 0, &page, &span) != 1) {
            return false;
        }
        if (span != PAGE || page < BUFFER_PA || (page - BUFFER_PA) / PAGE >= 16 ||
            page % PAGE) {
            return false;
        }
        size_t frame = (page - BUFFER_PA) / PAGE;
        buffer_accesses++;
        if (write) {
            memcpy(buffers[frame] + inside, data + i, chunk);
        } else {
            memcpy(data + i, buffers[frame] + inside, chunk);
        }
        i += chunk;
    }
    return true;
}
int main(void)
{
    uint8_t input[12], output[12];
    for (size_t i = 0; i < sizeof(input); i++) {
        input[i] = (uint8_t)(i + 1);
    }
    reset();
    assert(access_range(0, input, sizeof(input), true));
    assert(!memcmp(buffers[0], input, sizeof(input)));
    assert(decode_tid == 67 && decode_tid != route.token.token_id);
    puts("contiguous pages + explicit backing TID: PASS");
    reset();
    frames[1] = BUFFER_PA + 4 * PAGE;
    frames[2] = BUFFER_PA + 7 * PAGE;
    assert(access_range(PAGE - 3, input, sizeof(input), true));
    assert(!memcmp(buffers[0] + PAGE - 3, input, 3));
    assert(!memcmp(buffers[4], input + 3, 9));
    assert(buffers[1][0] == 0x5a);
    assert(access_range(PAGE - 3, output, sizeof(output), false));
    assert(!memcmp(output, input, sizeof(input)));
    puts("noncontiguous pages + cross-page read/write: PASS");
    reset();
    mapped[0] = false;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses && buffers[0][0] == 0x5a);
    reset();
    decode_error = -EAGAIN;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses && !walks);
    reset();
    map_mode = 0;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses && !walks);
    reset();
    route.backing_token_id = 2;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    reset();
    have_device = false;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    reset();
    walk_error = 2;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    puts("unmapped/config/bypass/wrong-TID/device failures have no buffer access: "
         "PASS");
    reset();
    assert(!access_range(3 * PAGE, input, 1, true));
    assert(!access_range(UINT64_MAX - 1, input, 12, true));
    assert(!access_range(0, input, 0, true));
    assert(!buffer_accesses);
    puts("range/overflow/empty denied before access: PASS");
    reset();
    uint64_t translated = 0, span = 0;
    route.key.size = PAGE - 1;
    assert(gsva_arm_mmu_translate_full(HOME, true, 0, &translated, &span) ==
               GSVA_ERR_ROUTE_MISSING &&
           !walks);
    reset();
    route.local_va = UINT64_MAX - PAGE + 1;
    route.key.home_va = route.local_va;
    route.remote_uba = route.local_va;
    assert(gsva_arm_mmu_translate_full(route.local_va, true, 0, &translated, &span) ==
               GSVA_ERR_ROUTE_MISSING &&
           !walks);
    reset();
    route.direct_home_backing = false;
    route.local_pa = UINT64_MAX - PAGE;
    assert(gsva_arm_mmu_translate_full(HOME + PAGE, true, 0, &translated, &span) ==
           GSVA_ERR_ROUTE_MISSING);
    puts("production route partial-page and VA/PA overflow guards: PASS");
    reset();
    uint64_t pa = 123;
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 67, HOME + 1, &pa) <
               0 &&
           !pa);
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 0, HOME, &pa) < 0 &&
           !pa);
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, UINT32_MAX, HOME,
                                      &pa) < 0 &&
           !pa);
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 67, HOME, NULL) < 0);
    masks[0] = UINT64_MAX;
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 67, HOME, &pa) < 0 &&
           !pa);
    masks[0] = 0x17ff;
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 67, HOME, &pa) < 0 &&
           !pa);
    masks[0] = 0xfff;
    frames[0]++;
    assert(ummu_dma_s1_translate_page(&ummu, &controller.parent, 67, HOME, &pa) < 0 &&
           !pa);
    puts("invalid page geometry and null output fail closed: PASS");
    reset();
    route.direct_home_backing = false;
    decode_error = -EAGAIN;
    assert(access_range(PAGE - 3, input, sizeof(input), true));
    assert(!decode_tid && !walks);
    assert(!memcmp(buffers[0] + PAGE - 3, input, 3) &&
           !memcmp(buffers[1], input + 3, 9));
    puts("legacy contiguous window remains compatible: PASS");
    reset();
    coherence_error = GSVA_ERR_COH_TIMEOUT;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    reset();
    coherence.state = GSVA_COH_RETIRED;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    reset();
    coherence.state = GSVA_COH_I;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    reset();
    stale_error = GSVA_ERR_TLB_STALE;
    assert(!access_range(0, input, 1, true));
    assert(!buffer_accesses);
    puts("coherence/retired/stale errors retain denial: PASS");
    reset();
    route.home_cna++;
    assert(!access_range(0, input, 1, true) && !walks && !buffer_accesses);
    reset();
    device.udev = NULL;
    assert(!access_range(0, input, 1, true) && !walks && !buffer_accesses);
    puts("foreign home and mismatched UMMU device denied: PASS");

    reset();
    masks[1] = (1ULL << 21) - 1;
    frames[1] = BUFFER_PA;
    assert(gsva_arm_mmu_translate_full(HOME + PAGE + 7, false, 0, &translated,
                                       &span) == 1);
    assert(translated == BUFFER_PA + PAGE && span == PAGE);
    puts("large leaf preserves the 4 KiB subpage offset: PASS");
    puts("HOST_SYNTHETIC_SG_ALL_PASS");
    return 0;
}
