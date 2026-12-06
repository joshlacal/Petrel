#ifndef DARWIN_MALLOC_COUNT_H
#define DARWIN_MALLOC_COUNT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returns true on Apple platforms where `malloc_logger` in-process counting is available.
bool darwin_malloc_count_supported(void);

/// Begins counting heap allocations (`malloc`, `calloc`, `realloc`, `posix_memalign`, etc.)
/// on the current process until `darwin_malloc_count_end` is called.
/// Chains any previously registered `malloc_logger` (such as Instruments Allocations).
void darwin_malloc_count_begin(void);

/// Stops counting and restores the previous `malloc_logger`.
/// Writes total allocation count and total requested bytes since `darwin_malloc_count_begin`.
void darwin_malloc_count_end(uint64_t *out_allocs, uint64_t *out_bytes);

#ifdef __cplusplus
}
#endif

#endif /* DARWIN_MALLOC_COUNT_H */
