#ifndef NOCA_FAST_PROTO_H
#define NOCA_FAST_PROTO_H

#include <stdatomic.h>
#include <stdint.h>

#define ND_FRAME_MAGIC   0x4E444232u /* "NDB2" */
#define ND_SHM_PCM_MAGIC 0x4E445043u /* "NDPC" */
#define ND_PROTO_VERSION 2u

#define ND_FLAG_URGENT     (1u << 0)
#define ND_FLAG_RAW_BINARY (1u << 1)

#define ND_KIND_JSON_EVENT     0x0001u
#define ND_KIND_TTS_PCM_CHUNK  0x0010u
#define ND_KIND_TTS_PCM_NOTIFY 0x0011u
#define ND_KIND_FAST_CMD       0x0030u
#define ND_KIND_TAKEOVER_ABORT 0x0040u

#define ND_FAST_CMD_STOP     1u
#define ND_FAST_CMD_MUTE     4u
#define ND_FAST_CMD_UNMUTE   5u
#define ND_FAST_CMD_TTS_STOP 13u

#define ND_PCM_FMT_S16LE 1u
#define ND_PCM_FMT_F32LE 2u

#define ND_TTS_SAMPLE_RATE 24000u
#define ND_TTS_CHANNELS    1u
#define ND_TTS_RING_BYTES  (1024u * 1024u) /* 1 MiB power-of-two ring (~21.8s @ 24kHz s16le) */

typedef struct {
    uint32_t magic;
    uint16_t kind;
    uint16_t flags;
    uint32_t payload_len;
    uint32_t seq;
} NdFrameHeader;

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t format;
    uint32_t capacity_bytes;
    uint32_t reserved0;
    _Atomic uint64_t write_pos;
    _Atomic uint64_t read_pos;
    _Atomic uint64_t generation;
    uint8_t pad[16];
} NdShmPcmHeader;

typedef struct {
    uint64_t utterance_id;
    uint64_t generation;
    uint32_t chunk_index;
    uint32_t sample_rate;
    uint32_t byte_len;
    uint16_t channels;
    uint16_t format;
} NdPcmHeader;

typedef struct {
    uint16_t opcode;
    uint16_t flags;
    int32_t arg0;
    int32_t arg1;
    uint32_t reserved;
} NdFastCmd;

_Static_assert(sizeof(NdFrameHeader) == 16, "NdFrameHeader must be 16 bytes");
_Static_assert(sizeof(NdShmPcmHeader) == 64, "NdShmPcmHeader must be 64 bytes");
_Static_assert(sizeof(NdPcmHeader) == 32, "NdPcmHeader must be 32 bytes");
_Static_assert(sizeof(NdFastCmd) == 16, "NdFastCmd must be 16 bytes");

#endif
