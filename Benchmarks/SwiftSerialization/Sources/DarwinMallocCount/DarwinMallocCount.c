#include "DarwinMallocCount.h"

#ifdef __APPLE__

#include <stdatomic.h>
#include <stddef.h>

typedef void(malloc_logger_t)(uint32_t type,
                              uintptr_t arg1,
                              uintptr_t arg2,
                              uintptr_t arg3,
                              uintptr_t result,
                              uint32_t num_hot_frames_to_skip);

extern malloc_logger_t *malloc_logger;

#define MALLOC_LOG_TYPE_ALLOCATE   2u
#define MALLOC_LOG_TYPE_DEALLOCATE 4u
#define MALLOC_LOG_TYPE_HAS_ZONE   8u
#define MALLOC_LOG_TYPE_CLEARED    64u

static _Atomic uint64_t g_alloc_count = 0;
static _Atomic uint64_t g_alloc_bytes = 0;
static malloc_logger_t *g_prev_logger = NULL;

static void bench_malloc_logger(uint32_t type,
                                uintptr_t arg1,
                                uintptr_t arg2,
                                uintptr_t arg3,
                                uintptr_t result,
                                uint32_t num_hot_frames_to_skip) {
    uint32_t base = type & ~(MALLOC_LOG_TYPE_HAS_ZONE | MALLOC_LOG_TYPE_CLEARED);
    if (base == MALLOC_LOG_TYPE_ALLOCATE) {
        // malloc / calloc / valloc / memalign: arg2 is requested size
        atomic_fetch_add_explicit(&g_alloc_count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_alloc_bytes, (uint64_t)arg2, memory_order_relaxed);
    } else if (base == (MALLOC_LOG_TYPE_ALLOCATE | MALLOC_LOG_TYPE_DEALLOCATE)) {
        // realloc: arg2 is old ptr, arg3 is new requested size
        atomic_fetch_add_explicit(&g_alloc_count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_alloc_bytes, (uint64_t)arg3, memory_order_relaxed);
    }

    malloc_logger_t *prev = g_prev_logger;
    if (prev != NULL && prev != bench_malloc_logger) {
        prev(type, arg1, arg2, arg3, result, num_hot_frames_to_skip);
    }
}

bool darwin_malloc_count_supported(void) {
    return true;
}

void darwin_malloc_count_begin(void) {
    atomic_store_explicit(&g_alloc_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_alloc_bytes, 0, memory_order_relaxed);
    g_prev_logger = malloc_logger;
    malloc_logger = bench_malloc_logger;
}

void darwin_malloc_count_end(uint64_t *out_allocs, uint64_t *out_bytes) {
    malloc_logger = g_prev_logger;
    g_prev_logger = NULL;
    if (out_allocs) {
        *out_allocs = atomic_load_explicit(&g_alloc_count, memory_order_relaxed);
    }
    if (out_bytes) {
        *out_bytes = atomic_load_explicit(&g_alloc_bytes, memory_order_relaxed);
    }
}

#else

bool darwin_malloc_count_supported(void) {
    return false;
}

void darwin_malloc_count_begin(void) {}

void darwin_malloc_count_end(uint64_t *out_allocs, uint64_t *out_bytes) {
    if (out_allocs) *out_allocs = 0;
    if (out_bytes) *out_bytes = 0;
}

#endif
