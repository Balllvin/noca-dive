#ifndef NOCA_KERNELS_H
#define NOCA_KERNELS_H

#include "gguf.h"
#include <stddef.h>
#include <stdint.h>

typedef struct {
    int n_pos;
    int half;
    float *inv; /* [half] */
    float *cs;  /* [n_pos * half * 2] */
} RopeTable;

typedef struct {
    float *tmp_w;
    size_t tmp_w_cap;
    int8_t *xq;
    float *xd;
    int8_t *xq2;
    float *xd2;
    size_t x_blk_cap;
} KernelScratch;

float fp16_to_fp32(uint16_t h);
uint16_t fp32_to_fp16(float f);

void kernels_set_threads(int n);
int kernels_get_threads(void);
void kernels_set_spin(int on);

void scratch_init(KernelScratch *s);
void scratch_free(KernelScratch *s);

void rope_init(RopeTable *r, int dh, int n_pos, float base);
void rope_free(RopeTable *r);
void rope_apply(float *x, int T, int H, int dh, const int32_t *pos, const RopeTable *r);
void rope_apply_strided(float *base, int stride_f, int T, int H, int dh, const int32_t *pos, const RopeTable *r);

void linear_forward(const GgufTensor *W, const float *bias, const float *X, int M, float *Y, KernelScratch *s);
void linear_forward_st(const GgufTensor *W, const float *bias, const float *X, int M, float *Y, KernelScratch *s);
/* Runs two M=1 rows [x0, x1] in a single weight pass (2x less DRAM bandwidth for CFG c/v decode). */
void linear_forward_pair(const GgufTensor *W, const float *bias, const float *x0, const float *x1,
                         float *y0, float *y1, KernelScratch *s);
void linear_f32_raw(const float *W, int in_d, int out_d, const float *bias, const float *X, int M, float *Y);
void linear_f32_raw_add(const float *W, int in_d, int out_d, const float *bias, const float *X, int M, float *Y);

void layernorm_f32(const float *x, const float *w, const float *b, int rows, int d, float eps, float *out);
void rmsnorm_f32(const float *x, const float *w, int rows, int d, float eps, float *out);
void gelu_tanh_inplace(float *x, size_t n);
void silu_inplace(float *x, size_t n);
void snake_forward(const float *x, const float *alpha, const float *inv, int T, int C, float *out);
void tanh_clamp_inplace(float *x, size_t n);

void kv_store_f16(uint16_t *k_dst, uint16_t *v_dst, int cap, int past, int H, int dh,
                  const float *qkv, int qkv_stride, int T);
void attend_f16(const uint16_t *K_cache, const uint16_t *V_cache, int cap,
                const float *q_base, int q_stride, int n_q, int past, int H, int dh,
                int window, float *out);

void attend_f32_window(const float *K_cache, const float *V_cache, int n_kv,
                       const float *q_base, int q_stride, int n_q, int q_start_kv,
                       int H, int dh, int window, float *out);

void conv1d_causal_f32(const float *W, int cin, int cout, int k, int dil, const float *bias,
                       const float *x, int T, float *hist, float *out, float *scratch_e);
void tconv1d_overlap_f32(const float *W, int cin, int cout, int r, const float *bias,
                         const float *x, int T, float *tail, float *out, float *scratch_z);

#endif
