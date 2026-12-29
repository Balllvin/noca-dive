#include "noca_shm.h"
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/mman.h>

int noca_shm_open(const char *name, int oflag, unsigned int mode) {
    return shm_open(name, oflag, (mode_t)mode);
}

uint64_t noca_atomic_load_u64_acq(const void *base, int byte_offset) {
    const _Atomic uint64_t *p = (const _Atomic uint64_t *)((const uint8_t *)base + byte_offset);
    return atomic_load_explicit(p, memory_order_acquire);
}

void noca_atomic_store_u64_rel(void *base, int byte_offset, uint64_t value) {
    _Atomic uint64_t *p = (_Atomic uint64_t *)((uint8_t *)base + byte_offset);
    atomic_store_explicit(p, value, memory_order_release);
}

uint32_t noca_atomic_load_u32_acq(const void *base, int byte_offset) {
    const _Atomic uint32_t *p = (const _Atomic uint32_t *)((const uint8_t *)base + byte_offset);
    return atomic_load_explicit(p, memory_order_acquire);
}

void noca_atomic_store_u32_rel(void *base, int byte_offset, uint32_t value) {
    _Atomic uint32_t *p = (_Atomic uint32_t *)((uint8_t *)base + byte_offset);
    atomic_store_explicit(p, value, memory_order_release);
}

uint64_t noca_atomic_add_u64_acqrel(void *base, int byte_offset, uint64_t delta) {
    _Atomic uint64_t *p = (_Atomic uint64_t *)((uint8_t *)base + byte_offset);
    return atomic_fetch_add_explicit(p, delta, memory_order_acq_rel) + delta;
}
