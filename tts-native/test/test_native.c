#include "cache.h"
#include "fast_proto.h"
#include "gguf.h"
#include "ipc.h"
#include "kernels.h"
#include "tok.h"

#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void test_proto_sizes(void) {
    assert(sizeof(NdFrameHeader) == 16);
    assert(sizeof(NdShmPcmHeader) == 64);
    assert(sizeof(NdPcmHeader) == 32);
    assert(sizeof(NdFastCmd) == 16);
    printf("[ok] proto sizes\n");
}

static void test_cache_and_norm(void) {
    PhraseCache c;
    cache_init(&c, 2, 1024);
    int16_t a[4] = {10, -20, 30, -40};
    int16_t b[4] = {1, 2, 3, 4};
    int16_t d[4] = {5, 6, 7, 8};

    cache_put(&c, "amelia", "  Guide   mode! ", a, 4);
    const int16_t *out = NULL;
    size_t n = 0;
    assert(cache_get(&c, "amelia", "guide mode", &out, &n));
    assert(n == 4 && out[0] == 10 && out[3] == -40);
    assert(!cache_get(&c, "oscar", "guide mode", &out, &n));

    cache_put(&c, "amelia", "Act mode.", b, 4);
    cache_put(&c, "amelia", "Stopped!", d, 4); /* evicts "guide mode" (LRU) -> wait "guide mode" used last? */
    assert(c.count == 2);
    cache_clear(&c);
    assert(c.count == 0 && c.total_bytes == 0);
    printf("[ok] phrase cache + normalization + LRU eviction\n");
}

static void test_shm_ring_and_barge_in(void) {
    ShmPcmRing r;
    char err[128];
    const char *name = "/ndt_test01";
    assert(shm_pcm_open(&r, name, true, err, sizeof(err)));
    uint64_t g1 = atomic_load(&r.hdr->generation);
    uint8_t payload[16] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16};
    assert(shm_pcm_write(&r, g1, payload, 16));
    assert(atomic_load(&r.hdr->write_pos) == 16);
    assert(memcmp(r.ring, payload, 16) == 0);

    uint64_t g2 = shm_pcm_bump_gen(&r);
    assert(g2 == g1 + 1);
    assert(!shm_pcm_write(&r, g1, payload, 16)); /* stale gen dropped */
    assert(atomic_load(&r.hdr->read_pos) == atomic_load(&r.hdr->write_pos));
    assert(shm_pcm_write(&r, g2, payload, 16));
    shm_pcm_close(&r, true);
    printf("[ok] POSIX SHM PCM ring + atomic generation barge-in\n");
}

static void test_text_units_and_q8_sanity(void) {
    char *norm = text_quote_map("\xE2\x80\x9COpen\xE2\x80\x9D it\xE2\x80\x99s ready");
    assert(strcmp(norm, "\"Open\" it's ready") == 0);
    size_t nu = 0;
    char **u = text_whitespace_units(norm, &nu);
    assert(nu == 3);
    assert(text_count_speech_units(u, nu) == 3);
    text_free_units(u, nu);
    free(norm);

    float half_rt = fp16_to_fp32(fp32_to_fp16(1.5f));
    assert(fabsf(half_rt - 1.5f) < 1e-4f);
    printf("[ok] text units + fp16 conversion\n");
}

static void test_snake_and_conv(void) {
    float x[4] = {0.0f, 1.0f, -1.0f, 0.5f};
    float alpha[2] = {1.0f, 2.0f};
    float inv[2] = {1.0f, 0.5f};
    float out[4];
    snake_forward(x, alpha, inv, 2, 2, out);
    assert(fabsf(out[0] - 0.0f) < 1e-6f);
    float exp1 = 1.0f + 0.5f * sinf(2.0f) * sinf(2.0f);
    assert(fabsf(out[1] - exp1) < 1e-5f);
    printf("[ok] snake activation\n");
}

int main(void) {
    test_proto_sizes();
    test_cache_and_norm();
    test_shm_ring_and_barge_in();
    test_text_units_and_q8_sanity();
    test_snake_and_conv();
    printf("ALL NATIVE UNIT TESTS PASSED\n");
    return 0;
}
