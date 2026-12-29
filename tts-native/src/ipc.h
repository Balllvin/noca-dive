#ifndef NOCA_IPC_H
#define NOCA_IPC_H

#include "fast_proto.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    int fd;
    char name[32];
    uint8_t *base;
    size_t total_size;
    NdShmPcmHeader *hdr;
    uint8_t *ring;
    uint32_t capacity;
} ShmPcmRing;

bool shm_pcm_open(ShmPcmRing *r, const char *name, bool create, char *err, size_t err_sz);
void shm_pcm_close(ShmPcmRing *r, bool unlink_name);
uint64_t shm_pcm_bump_gen(ShmPcmRing *r);
/* Writes raw PCM bytes into SPSC ring; returns false if ring lacks space (drops stale rather than blocking). */
bool shm_pcm_write(ShmPcmRing *r, uint64_t gen, const uint8_t *bytes, uint32_t byte_len);

int unix_listen_private(const char *socket_path, char *err, size_t err_sz);
bool send_all(int fd, const void *buf, size_t len);
bool recv_all(int fd, void *buf, size_t len);
bool send_ndb2(int fd, uint16_t kind, uint16_t flags, uint32_t seq, const void *payload, uint32_t payload_len);
bool send_ndb2_pcm(int fd, uint16_t kind, uint32_t seq, const NdPcmHeader *ph, const void *pcm_bytes);

#endif
