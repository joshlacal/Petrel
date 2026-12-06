#ifndef DARWIN_MALLOC_COUNT_HOST_H
#define DARWIN_MALLOC_COUNT_HOST_H

#include <stdbool.h>
#include <stdint.h>

bool darwin_malloc_count_supported(void);
void darwin_malloc_count_begin(void);
void darwin_malloc_count_end(uint64_t *out_allocs, uint64_t *out_bytes);

#endif
