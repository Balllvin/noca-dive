#ifndef NOCA_SHM_H
#define NOCA_SHM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int noca_shm_open(const char *name, int oflag, unsigned int mode);
uint64_t noca_atomic_load_u64_acq(const void *base, int byte_offset);
void noca_atomic_store_u64_rel(void *base, int byte_offset, uint64_t value);
uint32_t noca_atomic_load_u32_acq(const void *base, int byte_offset);
void noca_atomic_store_u32_rel(void *base, int byte_offset, uint32_t value);
uint64_t noca_atomic_add_u64_acqrel(void *base, int byte_offset, uint64_t delta);

#ifdef __cplusplus
}
#endif

#endif
