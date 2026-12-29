#include "kernels.h"

#include <Accelerate/Accelerate.h>
#include <arm_neon.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

typedef struct __attribute__((packed)) {
    uint16_t d;
    int8_t qs[32];
} BlockQ8_0;

/* Persistent hybrid spin/sleep worker pool (0% CPU when idle, <1 us barrier during synth). */
#define MAX_POOL_THREADS 6

typedef void (*PoolFn)(int tid, int nth, void *ctx);

static int g_threads = 4;
static pthread_t g_workers[MAX_POOL_THREADS];
static int g_n_workers = 0; /* total spawned helper threads = g_active_nth - 1 */
static pthread_mutex_t g_pool_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pool_cv = PTHREAD_COND_INITIALIZER;

static _Atomic uint64_t g_epoch = 0;
static _Atomic int g_done = 0;
static _Atomic int g_stop = 0;
static _Atomic int g_spin_mode = 0;
static _Atomic int g_sleepers = 0;
static PoolFn g_fn = NULL;
static void *g_ctx = NULL;
static int g_task_nth = 1;

static void *pool_worker(void *arg) {
    int tid = (int)(intptr_t)arg;
    uint64_t seen = 0;
    while (!atomic_load_explicit(&g_stop, memory_order_acquire)) {
        uint64_t cur = atomic_load_explicit(&g_epoch, memory_order_acquire);
        if (cur == seen) {
            if (atomic_load_explicit(&g_spin_mode, memory_order_relaxed)) {
                for (int s = 0; s < 50000 && cur == seen; s++) {
                    __asm__ volatile("yield");
                    cur = atomic_load_explicit(&g_epoch, memory_order_acquire);
                }
            }
            if (cur == seen) {
                pthread_mutex_lock(&g_pool_mu);
                atomic_fetch_add_explicit(&g_sleepers, 1, memory_order_acq_rel);
                while (!atomic_load_explicit(&g_stop, memory_order_acquire) &&
                       atomic_load_explicit(&g_epoch, memory_order_acquire) == seen) {
                    pthread_cond_wait(&g_pool_cv, &g_pool_mu);
                }
                atomic_fetch_sub_explicit(&g_sleepers, 1, memory_order_acq_rel);
                pthread_mutex_unlock(&g_pool_mu);
                continue;
            }
        }
        seen = cur;
        if (tid < g_task_nth && g_fn) {
            g_fn(tid, g_task_nth, g_ctx);
        }
        atomic_fetch_add_explicit(&g_done, 1, memory_order_release);
    }
    return NULL;
}

static void pool_ensure_started(int nth) {
    if (nth <= 1) return;
    int need = nth - 1;
    if (need > MAX_POOL_THREADS) need = MAX_POOL_THREADS;
    if (g_n_workers >= need) return;
    pthread_mutex_lock(&g_pool_mu);
    atomic_store_explicit(&g_stop, 0, memory_order_release);
    while (g_n_workers < need) {
        int tid = g_n_workers + 1;
        pthread_create(&g_workers[g_n_workers], NULL, pool_worker, (void *)(intptr_t)tid);
        g_n_workers++;
    }
    pthread_mutex_unlock(&g_pool_mu);
}

static void pool_run(int nth, PoolFn fn, void *ctx) {
    if (nth <= 1) {
        fn(0, 1, ctx);
        return;
    }
    pool_ensure_started(nth);
    if (nth > g_n_workers + 1) nth = g_n_workers + 1;
    g_fn = fn;
    g_ctx = ctx;
    g_task_nth = nth;
    atomic_store_explicit(&g_done, 0, memory_order_release);
    atomic_fetch_add_explicit(&g_epoch, 1, memory_order_release);
    if (atomic_load_explicit(&g_sleepers, memory_order_acquire) > 0) {
        pthread_mutex_lock(&g_pool_mu);
        pthread_cond_broadcast(&g_pool_cv);
        pthread_mutex_unlock(&g_pool_mu);
    }
    fn(0, nth, ctx);
    while (atomic_load_explicit(&g_done, memory_order_acquire) < g_n_workers) {
        __asm__ volatile("yield");
    }
}

void kernels_set_threads(int n) {
    if (n < 1) n = 1;
    if (n > MAX_POOL_THREADS + 1) n = MAX_POOL_THREADS + 1;
    g_threads = n;
}

int kernels_get_threads(void) {
    return g_threads;
}

void kernels_set_spin(int on) {
    atomic_store_explicit(&g_spin_mode, on ? 1 : 0, memory_order_release);
    if (!on && g_n_workers > 0) {
        pthread_mutex_lock(&g_pool_mu);
        pthread_cond_broadcast(&g_pool_cv);
        pthread_mutex_unlock(&g_pool_mu);
    }
}

float fp16_to_fp32(uint16_t h) {
    __fp16 v;
    memcpy(&v, &h, 2);
    return (float)v;
}

uint16_t fp32_to_fp16(float f) {
    __fp16 v = (__fp16)f;
    uint16_t h;
    memcpy(&h, &v, 2);
    return h;
}

void scratch_init(KernelScratch *s) {
    memset(s, 0, sizeof(*s));
}

void scratch_free(KernelScratch *s) {
    if (s->tmp_w && s->tmp_w_cap > 0) {
        munmap(s->tmp_w, s->tmp_w_cap * sizeof(float));
    }
    free(s->xq);
    free(s->xd);
    free(s->xq2);
    free(s->xd2);
    memset(s, 0, sizeof(*s));
}

static float *ensure_tmp_w(KernelScratch *s, size_t floats) {
    if (s->tmp_w_cap < floats) {
        size_t ncap = s->tmp_w_cap ? s->tmp_w_cap : 1024 * 1024;
        while (ncap < floats) ncap *= 2;
        if (s->tmp_w && s->tmp_w_cap > 0) munmap(s->tmp_w, s->tmp_w_cap * sizeof(float));
        void *p = mmap(NULL, ncap * sizeof(float), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        s->tmp_w = (p == MAP_FAILED) ? NULL : (float *)p;
        s->tmp_w_cap = s->tmp_w ? ncap : 0;
    }
    return s->tmp_w;
}

static void ensure_xq(KernelScratch *s, size_t n_blocks) {
    if (s->x_blk_cap < n_blocks) {
        size_t ncap = s->x_blk_cap ? s->x_blk_cap : 256;
        while (ncap < n_blocks) ncap *= 2;
        s->xq = (int8_t *)realloc(s->xq, ncap * 32);
        s->xd = (float *)realloc(s->xd, ncap * sizeof(float));
        s->xq2 = (int8_t *)realloc(s->xq2, ncap * 32);
        s->xd2 = (float *)realloc(s->xd2, ncap * sizeof(float));
        s->x_blk_cap = ncap;
    }
}

void rope_init(RopeTable *r, int dh, int n_pos, float base) {
    r->n_pos = n_pos;
    r->half = dh / 2;
    r->inv = (float *)malloc((size_t)r->half * sizeof(float));
    r->cs = (float *)malloc((size_t)n_pos * (size_t)r->half * 2 * sizeof(float));
    for (int i = 0; i < r->half; i++) {
        r->inv[i] = 1.0f / powf(base, (float)(2 * i) / (float)dh);
    }
    for (int p = 0; p < n_pos; p++) {
        float *row = r->cs + (size_t)p * (size_t)r->half * 2;
        for (int i = 0; i < r->half; i++) {
            float ang = (float)p * r->inv[i];
            row[2 * i] = cosf(ang);
            row[2 * i + 1] = sinf(ang);
        }
    }
}

void rope_free(RopeTable *r) {
    free(r->inv);
    free(r->cs);
    memset(r, 0, sizeof(*r));
}

void rope_apply_strided(float *base, int stride_f, int T, int H, int dh, const int32_t *pos, const RopeTable *r) {
    int half = dh / 2;
    float own_cs[128];
    for (int t = 0; t < T; t++) {
        int32_t p = pos[t];
        const float *cs = NULL;
        if (p >= 0 && p < r->n_pos) {
            cs = r->cs + (size_t)p * (size_t)half * 2;
        } else {
            for (int i = 0; i < half; i++) {
                float ang = (float)p * r->inv[i];
                own_cs[2 * i] = cosf(ang);
                own_cs[2 * i + 1] = sinf(ang);
            }
            cs = own_cs;
        }
        float *row = base + (size_t)t * (size_t)stride_f;
        for (int h = 0; h < H; h++) {
            float *xh = row + (size_t)h * (size_t)dh;
            int i = 0;
            for (; i + 4 <= half; i += 4) {
                float32x4x2_t c_s = vld2q_f32(cs + 2 * i);
                float32x4_t x1 = vld1q_f32(xh + i);
                float32x4_t x2 = vld1q_f32(xh + i + half);
                vst1q_f32(xh + i, vsubq_f32(vmulq_f32(x1, c_s.val[0]), vmulq_f32(x2, c_s.val[1])));
                vst1q_f32(xh + i + half, vaddq_f32(vmulq_f32(x1, c_s.val[1]), vmulq_f32(x2, c_s.val[0])));
            }
            for (; i < half; i++) {
                float c = cs[2 * i], s = cs[2 * i + 1];
                float x1 = xh[i], x2 = xh[i + half];
                xh[i] = x1 * c - x2 * s;
                xh[i + half] = x1 * s + x2 * c;
            }
        }
    }
}

void rope_apply(float *x, int T, int H, int dh, const int32_t *pos, const RopeTable *r) {
    rope_apply_strided(x, H * dh, T, H, dh, pos, r);
}

static void quantize_row_q8(const float *x, int n_blocks, int8_t *xq, float *xd) {
    for (int b = 0; b < n_blocks; b++) {
        const float *xb = x + b * 32;
        float32x4_t amax = vdupq_n_f32(0.0f);
        for (int i = 0; i < 32; i += 4) {
            amax = vmaxq_f32(amax, vabsq_f32(vld1q_f32(xb + i)));
        }
        float mx = vmaxvq_f32(amax);
        float d = mx / 127.0f;
        float id = (d > 0.0f) ? (1.0f / d) : 0.0f;
        xd[b] = d;
        int8_t *ob = xq + b * 32;
        float32x4_t vid = vdupq_n_f32(id);
        for (int i = 0; i < 32; i += 16) {
            int32x4_t q0 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(xb + i + 0), vid));
            int32x4_t q1 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(xb + i + 4), vid));
            int32x4_t q2 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(xb + i + 8), vid));
            int32x4_t q3 = vcvtnq_s32_f32(vmulq_f32(vld1q_f32(xb + i + 12), vid));
            int16x8_t s0 = vcombine_s16(vqmovn_s32(q0), vqmovn_s32(q1));
            int16x8_t s1 = vcombine_s16(vqmovn_s32(q2), vqmovn_s32(q3));
            vst1q_s8(ob + i, vcombine_s8(vqmovn_s16(s0), vqmovn_s16(s1)));
        }
    }
}

static inline float q8_d(const BlockQ8_0 *blk) {
    __fp16 v;
    memcpy(&v, &blk->d, 2);
    return (float)v;
}

typedef struct {
    const BlockQ8_0 *W;
    int nb;
    int out_d;
    const float *bias;
    const int8_t *xq0, *xq1;
    const float *xd0, *xd1;
    float *y0, *y1;
    float *deq_dst;
    size_t n_blocks;
} GemvTask;

static void gemv_q8_job(int tid, int nth, void *ctx) {
    const GemvTask *t = (const GemvTask *)ctx;
    int chunk = ((t->out_d + nth - 1) / nth + 3) & ~3;
    int o0 = tid * chunk;
    int o1 = o0 + chunk;
    if (o1 > t->out_d) o1 = t->out_d;
    const BlockQ8_0 *W = t->W;
    int nb = t->nb;
    const int8_t *xq = t->xq0;
    const float *xd = t->xd0;
    const float *bias = t->bias;
    float *ym = t->y0;
    int o = o0;
    for (; o + 4 <= o1; o += 4) {
        const BlockQ8_0 *r0 = W + (size_t)(o + 0) * (size_t)nb;
        const BlockQ8_0 *r1 = W + (size_t)(o + 1) * (size_t)nb;
        const BlockQ8_0 *r2 = W + (size_t)(o + 2) * (size_t)nb;
        const BlockQ8_0 *r3 = W + (size_t)(o + 3) * (size_t)nb;
        float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
        for (int b = 0; b < nb; b++) {
            int8x16_t xv0 = vld1q_s8(xq + b * 32);
            int8x16_t xv1 = vld1q_s8(xq + b * 32 + 16);
            float sx = xd[b];
            a0 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), vld1q_s8(r0[b].qs), xv0), vld1q_s8(r0[b].qs + 16), xv1)) * (q8_d(&r0[b]) * sx);
            a1 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), vld1q_s8(r1[b].qs), xv0), vld1q_s8(r1[b].qs + 16), xv1)) * (q8_d(&r1[b]) * sx);
            a2 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), vld1q_s8(r2[b].qs), xv0), vld1q_s8(r2[b].qs + 16), xv1)) * (q8_d(&r2[b]) * sx);
            a3 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), vld1q_s8(r3[b].qs), xv0), vld1q_s8(r3[b].qs + 16), xv1)) * (q8_d(&r3[b]) * sx);
        }
        if (bias) {
            ym[o + 0] = a0 + bias[o + 0]; ym[o + 1] = a1 + bias[o + 1];
            ym[o + 2] = a2 + bias[o + 2]; ym[o + 3] = a3 + bias[o + 3];
        } else {
            ym[o + 0] = a0; ym[o + 1] = a1; ym[o + 2] = a2; ym[o + 3] = a3;
        }
    }
    for (; o < o1; o++) {
        const BlockQ8_0 *ro = W + (size_t)o * (size_t)nb;
        float a = 0.0f;
        for (int b = 0; b < nb; b++) {
            a += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), vld1q_s8(ro[b].qs), vld1q_s8(xq + b * 32)),
                                             vld1q_s8(ro[b].qs + 16), vld1q_s8(xq + b * 32 + 16))) * (q8_d(&ro[b]) * xd[b]);
        }
        ym[o] = bias ? (a + bias[o]) : a;
    }
}

static void gemv_q8_pair_job(int tid, int nth, void *ctx) {
    const GemvTask *t = (const GemvTask *)ctx;
    int chunk = ((t->out_d + nth - 1) / nth + 3) & ~3;
    int o0 = tid * chunk;
    int o1 = o0 + chunk;
    if (o1 > t->out_d) o1 = t->out_d;
    const BlockQ8_0 *W = t->W;
    int nb = t->nb;
    const int8_t *xq0 = t->xq0, *xq1 = t->xq1;
    const float *xd0 = t->xd0, *xd1 = t->xd1;
    const float *bias = t->bias;
    float *y0 = t->y0, *y1 = t->y1;
    int o = o0;
    for (; o + 4 <= o1; o += 4) {
        const BlockQ8_0 *r0 = W + (size_t)(o + 0) * (size_t)nb;
        const BlockQ8_0 *r1 = W + (size_t)(o + 1) * (size_t)nb;
        const BlockQ8_0 *r2 = W + (size_t)(o + 2) * (size_t)nb;
        const BlockQ8_0 *r3 = W + (size_t)(o + 3) * (size_t)nb;
        float a00 = 0, a01 = 0, a10 = 0, a11 = 0, a20 = 0, a21 = 0, a30 = 0, a31 = 0;
        for (int b = 0; b < nb; b++) {
            int8x16_t x0a = vld1q_s8(xq0 + b * 32), x0b = vld1q_s8(xq0 + b * 32 + 16);
            int8x16_t x1a = vld1q_s8(xq1 + b * 32), x1b = vld1q_s8(xq1 + b * 32 + 16);
            float s0 = xd0[b], s1 = xd1[b];

            int8x16_t wa = vld1q_s8(r0[b].qs), wb = vld1q_s8(r0[b].qs + 16);
            float d = q8_d(&r0[b]);
            a00 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x0a), wb, x0b)) * (d * s0);
            a01 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x1a), wb, x1b)) * (d * s1);

            wa = vld1q_s8(r1[b].qs); wb = vld1q_s8(r1[b].qs + 16); d = q8_d(&r1[b]);
            a10 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x0a), wb, x0b)) * (d * s0);
            a11 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x1a), wb, x1b)) * (d * s1);

            wa = vld1q_s8(r2[b].qs); wb = vld1q_s8(r2[b].qs + 16); d = q8_d(&r2[b]);
            a20 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x0a), wb, x0b)) * (d * s0);
            a21 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x1a), wb, x1b)) * (d * s1);

            wa = vld1q_s8(r3[b].qs); wb = vld1q_s8(r3[b].qs + 16); d = q8_d(&r3[b]);
            a30 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x0a), wb, x0b)) * (d * s0);
            a31 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, x1a), wb, x1b)) * (d * s1);
        }
        if (bias) {
            y0[o+0]=a00+bias[o+0]; y1[o+0]=a01+bias[o+0]; y0[o+1]=a10+bias[o+1]; y1[o+1]=a11+bias[o+1];
            y0[o+2]=a20+bias[o+2]; y1[o+2]=a21+bias[o+2]; y0[o+3]=a30+bias[o+3]; y1[o+3]=a31+bias[o+3];
        } else {
            y0[o+0]=a00; y1[o+0]=a01; y0[o+1]=a10; y1[o+1]=a11;
            y0[o+2]=a20; y1[o+2]=a21; y0[o+3]=a30; y1[o+3]=a31;
        }
    }
    for (; o < o1; o++) {
        const BlockQ8_0 *ro = W + (size_t)o * (size_t)nb;
        float a0 = 0.0f, a1 = 0.0f;
        for (int b = 0; b < nb; b++) {
            int8x16_t wa = vld1q_s8(ro[b].qs), wb = vld1q_s8(ro[b].qs + 16);
            float dw = q8_d(&ro[b]);
            a0 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, vld1q_s8(xq0 + b * 32)), wb, vld1q_s8(xq0 + b * 32 + 16))) * (dw * xd0[b]);
            a1 += (float)vaddvq_s32(vdotq_s32(vdotq_s32(vdupq_n_s32(0), wa, vld1q_s8(xq1 + b * 32)), wb, vld1q_s8(xq1 + b * 32 + 16))) * (dw * xd1[b]);
        }
        y0[o] = bias ? (a0 + bias[o]) : a0;
        y1[o] = bias ? (a1 + bias[o]) : a1;
    }
}

static void dequant_q8_job(int tid, int nth, void *ctx) {
    const GemvTask *t = (const GemvTask *)ctx;
    size_t chunk = (t->n_blocks + (size_t)nth - 1) / (size_t)nth;
    size_t b0 = (size_t)tid * chunk;
    size_t b1 = b0 + chunk;
    if (b1 > t->n_blocks) b1 = t->n_blocks;
    const BlockQ8_0 *src = t->W;
    float *dst = t->deq_dst;
    for (size_t b = b0; b < b1; b++) {
        float32x4_t sd = vdupq_n_f32(q8_d(&src[b]));
        float *out = dst + b * 32;
        for (int i = 0; i < 32; i += 16) {
            int8x16_t q8 = vld1q_s8(src[b].qs + i);
            int16x8_t lo16 = vmovl_s8(vget_low_s8(q8));
            int16x8_t hi16 = vmovl_s8(vget_high_s8(q8));
            vst1q_f32(out + i + 0,  vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(lo16))), sd));
            vst1q_f32(out + i + 4,  vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(lo16))), sd));
            vst1q_f32(out + i + 8,  vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(hi16))), sd));
            vst1q_f32(out + i + 12, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(hi16))), sd));
        }
    }
}

static void gemv_q8_0(const BlockQ8_0 *W, int in_d, int out_d, const float *bias,
                      const float *X, int M, float *Y, KernelScratch *s) {
    int nb = in_d / 32;
    ensure_xq(s, (size_t)nb);
    int nth = ((size_t)in_d * (size_t)out_d >= 262144) ? g_threads : 1;
    for (int m = 0; m < M; m++) {
        quantize_row_q8(X + (size_t)m * (size_t)in_d, nb, s->xq, s->xd);
        GemvTask task = { .W = W, .nb = nb, .out_d = out_d, .bias = bias,
                          .xq0 = s->xq, .xd0 = s->xd, .y0 = Y + (size_t)m * (size_t)out_d };
        pool_run(nth, gemv_q8_job, &task);
    }
}

void linear_forward_pair(const GgufTensor *W, const float *bias, const float *x0, const float *x1,
                         float *y0, float *y1, KernelScratch *s) {
    int in_d = (int)W->dims[0];
    int out_d = (int)W->dims[1];
    if (W->qtype == MT_TENSOR_F32) {
        linear_f32_raw((const float *)W->data, in_d, out_d, bias, x0, 1, y0);
        linear_f32_raw((const float *)W->data, in_d, out_d, bias, x1, 1, y1);
        return;
    }
    int nb = in_d / 32;
    ensure_xq(s, (size_t)nb);
    quantize_row_q8(x0, nb, s->xq, s->xd);
    quantize_row_q8(x1, nb, s->xq2, s->xd2);
    int nth = ((size_t)in_d * (size_t)out_d >= 262144) ? g_threads : 1;
    GemvTask task = { .W = (const BlockQ8_0 *)W->data, .nb = nb, .out_d = out_d, .bias = bias,
                      .xq0 = s->xq, .xd0 = s->xd, .xq1 = s->xq2, .xd1 = s->xd2, .y0 = y0, .y1 = y1 };
    pool_run(nth, gemv_q8_pair_job, &task);
}

void linear_f32_raw(const float *W, int in_d, int out_d, const float *bias, const float *X, int M, float *Y) {
    if (M == 1) {
        cblas_sgemv(CblasRowMajor, CblasNoTrans, out_d, in_d, 1.0f, W, in_d, X, 1, 0.0f, Y, 1);
    } else {
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, M, out_d, in_d, 1.0f, X, in_d, W, in_d, 0.0f, Y, out_d);
    }
    if (bias) {
        for (int m = 0; m < M; m++) {
            vDSP_vadd(Y + (size_t)m * (size_t)out_d, 1, bias, 1, Y + (size_t)m * (size_t)out_d, 1, (vDSP_Length)out_d);
        }
    }
}

void linear_f32_raw_add(const float *W, int in_d, int out_d, const float *bias, const float *X, int M, float *Y) {
    if (M == 1) {
        cblas_sgemv(CblasRowMajor, CblasNoTrans, out_d, in_d, 1.0f, W, in_d, X, 1, 1.0f, Y, 1);
    } else {
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, M, out_d, in_d, 1.0f, X, in_d, W, in_d, 1.0f, Y, out_d);
    }
    if (bias) {
        for (int m = 0; m < M; m++) {
            vDSP_vadd(Y + (size_t)m * (size_t)out_d, 1, bias, 1, Y + (size_t)m * (size_t)out_d, 1, (vDSP_Length)out_d);
        }
    }
}

void linear_forward_st(const GgufTensor *W, const float *bias, const float *X, int M, float *Y, KernelScratch *s) {
    int in_d = (int)W->dims[0];
    int out_d = (int)W->dims[1];
    if (W->qtype == MT_TENSOR_F32) {
        linear_f32_raw((const float *)W->data, in_d, out_d, bias, X, M, Y);
        return;
    }
    if (M <= 4) {
        int nb = in_d / 32;
        ensure_xq(s, (size_t)nb);
        for (int m = 0; m < M; m++) {
            quantize_row_q8(X + (size_t)m * (size_t)in_d, nb, s->xq, s->xd);
            GemvTask task = { .W = (const BlockQ8_0 *)W->data, .nb = nb, .out_d = out_d, .bias = bias,
                              .xq0 = s->xq, .xd0 = s->xd, .y0 = Y + (size_t)m * (size_t)out_d };
            gemv_q8_job(0, 1, &task);
        }
        return;
    }
    size_t elems = (size_t)in_d * (size_t)out_d;
    float *wf = ensure_tmp_w(s, elems);
    GemvTask task = { .W = (const BlockQ8_0 *)W->data, .deq_dst = wf, .n_blocks = elems / 32 };
    dequant_q8_job(0, 1, &task);
    linear_f32_raw(wf, in_d, out_d, bias, X, M, Y);
}

void linear_forward(const GgufTensor *W, const float *bias, const float *X, int M, float *Y, KernelScratch *s) {
    int in_d = (int)W->dims[0];
    int out_d = (int)W->dims[1];
    if (W->qtype == MT_TENSOR_F32) {
        linear_f32_raw((const float *)W->data, in_d, out_d, bias, X, M, Y);
        return;
    }
    if (M <= 4) {
        gemv_q8_0((const BlockQ8_0 *)W->data, in_d, out_d, bias, X, M, Y, s);
        return;
    }
    size_t elems = (size_t)in_d * (size_t)out_d;
    float *wf = ensure_tmp_w(s, elems);
    GemvTask task = { .W = (const BlockQ8_0 *)W->data, .deq_dst = wf, .n_blocks = elems / 32 };
    pool_run(g_threads, dequant_q8_job, &task);
    linear_f32_raw(wf, in_d, out_d, bias, X, M, Y);
}

void layernorm_f32(const float *x, const float *w, const float *b, int rows, int d, float eps, float *out) {
    for (int r = 0; r < rows; r++) {
        const float *xr = x + (size_t)r * (size_t)d;
        float *orow = out + (size_t)r * (size_t)d;
        float mean = 0.0f;
        vDSP_meanv(xr, 1, &mean, (vDSP_Length)d);
        float var = 0.0f;
        for (int i = 0; i < d; i++) {
            float t = xr[i] - mean;
            var += t * t;
        }
        float inv = 1.0f / sqrtf(var / (float)d + eps);
        for (int i = 0; i < d; i++) {
            float n = (xr[i] - mean) * inv;
            orow[i] = n * w[i] + (b ? b[i] : 0.0f);
        }
    }
}

void rmsnorm_f32(const float *x, const float *w, int rows, int d, float eps, float *out) {
    for (int r = 0; r < rows; r++) {
        const float *xr = x + (size_t)r * (size_t)d;
        float *orow = out + (size_t)r * (size_t)d;
        float sq = 0.0f;
        vDSP_svesq(xr, 1, &sq, (vDSP_Length)d);
        float inv = 1.0f / sqrtf(sq / (float)d + eps);
        for (int i = 0; i < d; i++) {
            orow[i] = xr[i] * inv * w[i];
        }
    }
}

void gelu_tanh_inplace(float *x, size_t n) {
    const float kBeta = 0.7978845608028654f;
    const float kKappa = 0.044715f;
    const float kNeg2Beta = -2.0f * kBeta;
    float tmp_stack[2048];
    float *tmp = (n <= 2048) ? tmp_stack : (float *)malloc(n * sizeof(float));
    for (size_t i = 0; i < n; i++) {
        float v = x[i];
        tmp[i] = kNeg2Beta * (v + kKappa * v * v * v);
    }
    int cnt = (int)n;
    vvexpf(tmp, tmp, &cnt);
    for (size_t i = 0; i < n; i++) {
        x[i] = x[i] / (1.0f + tmp[i]);
    }
    if (tmp != tmp_stack) free(tmp);
}

void silu_inplace(float *x, size_t n) {
    float tmp_stack[2560];
    float *tmp = (n <= 2560) ? tmp_stack : (float *)malloc(n * sizeof(float));
    for (size_t i = 0; i < n; i++) tmp[i] = -x[i];
    int cnt = (int)n;
    vvexpf(tmp, tmp, &cnt);
    for (size_t i = 0; i < n; i++) {
        x[i] = x[i] / (1.0f + tmp[i]);
    }
    if (tmp != tmp_stack) free(tmp);
}

void snake_forward(const float *x, const float *alpha, const float *inv, int T, int C, float *out) {
    for (int t = 0; t < T; t++) {
        const float *xt = x + (size_t)t * (size_t)C;
        float *ot = out + (size_t)t * (size_t)C;
        vDSP_vmul(xt, 1, alpha, 1, ot, 1, (vDSP_Length)C);
        int cnt = C;
        vvsinf(ot, ot, &cnt);
        vDSP_vmul(ot, 1, ot, 1, ot, 1, (vDSP_Length)C);
        vDSP_vma(ot, 1, inv, 1, xt, 1, ot, 1, (vDSP_Length)C);
    }
}

void tanh_clamp_inplace(float *x, size_t n) {
    int cnt = (int)n;
    vvtanhf(x, x, &cnt);
    float lo = -1.0f, hi = 1.0f;
    vDSP_vclip(x, 1, &lo, &hi, x, 1, (vDSP_Length)n);
}

void kv_store_f16(uint16_t *k_dst, uint16_t *v_dst, int cap, int past, int H, int dh,
                  const float *qkv, int qkv_stride, int T) {
    int d = H * dh;
    for (int t = 0; t < T; t++) {
        const float *kr = qkv + (size_t)t * (size_t)qkv_stride + (size_t)d;
        const float *vr = kr + d;
        int pos = past + t;
        for (int h = 0; h < H; h++) {
            uint16_t *kp = k_dst + ((size_t)h * (size_t)cap + (size_t)pos) * (size_t)dh;
            uint16_t *vp = v_dst + ((size_t)h * (size_t)cap + (size_t)pos) * (size_t)dh;
            for (int i = 0; i < dh; i += 8) {
                float16x8_t hk = vcombine_f16(vcvt_f16_f32(vld1q_f32(kr + h * dh + i)),
                                              vcvt_f16_f32(vld1q_f32(kr + h * dh + i + 4)));
                float16x8_t hv = vcombine_f16(vcvt_f16_f32(vld1q_f32(vr + h * dh + i)),
                                              vcvt_f16_f32(vld1q_f32(vr + h * dh + i + 4)));
                vst1q_f16((__fp16 *)(kp + i), hk);
                vst1q_f16((__fp16 *)(vp + i), hv);
            }
        }
    }
}

void attend_f16(const uint16_t *K_cache, const uint16_t *V_cache, int cap,
                const float *q_base, int q_stride, int n_q, int past, int H, int dh,
                int window, float *out) {
    int d = H * dh;
    float scale = 1.0f / sqrtf((float)dh);
    float scores_stack[1024];
    int max_kv = past + n_q;
    float *scores = (max_kv <= 1024) ? scores_stack : (float *)malloc((size_t)max_kv * sizeof(float));

    for (int i = 0; i < n_q; i++) {
        int end_k = past + i;
        int start_k = (window > 0 && end_k + 1 > window) ? (end_k + 1 - window) : 0;
        const float *qi_row = q_base + (size_t)i * (size_t)q_stride;
        float *oi_row = out + (size_t)i * (size_t)d;
        for (int h = 0; h < H; h++) {
            const float *qh = qi_row + h * dh;
            const uint16_t *Kh = K_cache + (size_t)h * (size_t)cap * (size_t)dh;
            const uint16_t *Vh = V_cache + (size_t)h * (size_t)cap * (size_t)dh;
            float mx = -INFINITY;
            for (int k = start_k; k <= end_k; k++) {
                const uint16_t *kk = Kh + (size_t)k * (size_t)dh;
                float32x4_t acc = vdupq_n_f32(0.0f);
                for (int j = 0; j < dh; j += 8) {
                    float16x8_t hk = vld1q_f16((const __fp16 *)(kk + j));
                    acc = vfmaq_f32(acc, vcvt_f32_f16(vget_low_f16(hk)), vld1q_f32(qh + j));
                    acc = vfmaq_f32(acc, vcvt_f32_f16(vget_high_f16(hk)), vld1q_f32(qh + j + 4));
                }
                float sc = vaddvq_f32(acc) * scale;
                scores[k] = sc;
                if (sc > mx) mx = sc;
            }
            float sum = 0.0f;
            for (int k = start_k; k <= end_k; k++) {
                float e = expf(scores[k] - mx);
                scores[k] = e;
                sum += e;
            }
            float inv = 1.0f / sum;
            float *oh = oi_row + h * dh;
            memset(oh, 0, (size_t)dh * sizeof(float));
            for (int k = start_k; k <= end_k; k++) {
                float p = scores[k] * inv;
                float32x4_t vp = vdupq_n_f32(p);
                const uint16_t *vk = Vh + (size_t)k * (size_t)dh;
                for (int j = 0; j < dh; j += 8) {
                    float16x8_t hv = vld1q_f16((const __fp16 *)(vk + j));
                    vst1q_f32(oh + j,     vfmaq_f32(vld1q_f32(oh + j),     vcvt_f32_f16(vget_low_f16(hv)), vp));
                    vst1q_f32(oh + j + 4, vfmaq_f32(vld1q_f32(oh + j + 4), vcvt_f32_f16(vget_high_f16(hv)), vp));
                }
            }
        }
    }
    if (scores != scores_stack) free(scores);
}

void attend_f32_window(const float *K_cache, const float *V_cache, int n_kv,
                       const float *q_base, int q_stride, int n_q, int q_start_kv,
                       int H, int dh, int window, float *out) {
    int d = H * dh;
    float scale = 1.0f / sqrtf((float)dh);
    float scores_stack[1024];
    float *scores = (n_kv <= 1024) ? scores_stack : (float *)malloc((size_t)n_kv * sizeof(float));

    for (int i = 0; i < n_q; i++) {
        int qpos = q_start_kv + i;
        int start_k = (window > 0 && qpos + 1 > window) ? (qpos + 1 - window) : 0;
        int end_k = qpos < n_kv ? qpos : n_kv - 1;
        const float *qi = q_base + (size_t)i * (size_t)q_stride;
        float *oi = out + (size_t)i * (size_t)d;
        for (int h = 0; h < H; h++) {
            const float *qh = qi + h * dh;
            float mx = -INFINITY;
            for (int k = start_k; k <= end_k; k++) {
                const float *kk = K_cache + (size_t)k * (size_t)d + h * dh;
                float dot = 0.0f;
                vDSP_dotpr(qh, 1, kk, 1, &dot, (vDSP_Length)dh);
                float sc = dot * scale;
                scores[k] = sc;
                if (sc > mx) mx = sc;
            }
            float sum = 0.0f;
            for (int k = start_k; k <= end_k; k++) {
                float e = expf(scores[k] - mx);
                scores[k] = e;
                sum += e;
            }
            float inv = 1.0f / sum;
            float *oh = oi + h * dh;
            memset(oh, 0, (size_t)dh * sizeof(float));
            for (int k = start_k; k <= end_k; k++) {
                float p = scores[k] * inv;
                const float *vk = V_cache + (size_t)k * (size_t)d + h * dh;
                vDSP_vsma(vk, 1, &p, oh, 1, oh, 1, (vDSP_Length)dh);
            }
        }
    }
    if (scores != scores_stack) free(scores);
}

void conv1d_causal_f32(const float *W, int cin, int cout, int k, int dil, const float *bias,
                       const float *x, int T, float *hist, float *out, float *scratch_e) {
    int Hr = (k - 1) * dil;
    const float *e = x;
    if (Hr > 0) {
        memcpy(scratch_e, hist, (size_t)Hr * (size_t)cin * sizeof(float));
        memcpy(scratch_e + (size_t)Hr * (size_t)cin, x, (size_t)T * (size_t)cin * sizeof(float));
        if (T >= Hr) {
            memcpy(hist, x + (size_t)(T - Hr) * (size_t)cin, (size_t)Hr * (size_t)cin * sizeof(float));
        } else {
            memmove(hist, hist + (size_t)T * (size_t)cin, (size_t)(Hr - T) * (size_t)cin * sizeof(float));
            memcpy(hist + (size_t)(Hr - T) * (size_t)cin, x, (size_t)T * (size_t)cin * sizeof(float));
        }
        e = scratch_e;
    }
    for (int j = 0; j < k; j++) {
        const float *wj = W + (size_t)j * (size_t)cout * (size_t)cin;
        const float *ej = e + (size_t)j * (size_t)dil * (size_t)cin;
        float beta = (j == 0) ? 0.0f : 1.0f;
        if (T == 1) {
            cblas_sgemv(CblasRowMajor, CblasNoTrans, cout, cin, 1.0f, wj, cin, ej, 1, beta, out, 1);
        } else {
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, T, cout, cin, 1.0f, ej, cin, wj, cin, beta, out, cout);
        }
    }
    if (bias) {
        for (int t = 0; t < T; t++) {
            vDSP_vadd(out + (size_t)t * (size_t)cout, 1, bias, 1, out + (size_t)t * (size_t)cout, 1, (vDSP_Length)cout);
        }
    }
}

void tconv1d_overlap_f32(const float *W, int cin, int cout, int r, const float *bias,
                         const float *x, int T, float *tail, float *out, float *scratch_z) {
    int O = 2 * r * cout;
    linear_f32_raw(W, cin, O, NULL, x, T, scratch_z);
    for (int t = 0; t < T; t++) {
        const float *z_t = scratch_z + (size_t)t * (size_t)O;
        const float *prev = (t > 0) ? (scratch_z + (size_t)(t - 1) * (size_t)O + (size_t)r * (size_t)cout) : tail;
        for (int i = 0; i < r; i++) {
            const float *f = z_t + (size_t)i * (size_t)cout;
            const float *p = prev + (size_t)i * (size_t)cout;
            float *o = out + (size_t)(t * r + i) * (size_t)cout;
            vDSP_vadd(f, 1, p, 1, o, 1, (vDSP_Length)cout);
            if (bias) vDSP_vadd(o, 1, bias, 1, o, 1, (vDSP_Length)cout);
        }
    }
    memcpy(tail, scratch_z + (size_t)(T - 1) * (size_t)O + (size_t)r * (size_t)cout, (size_t)r * (size_t)cout * sizeof(float));
}
