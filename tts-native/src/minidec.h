#ifndef NOCA_MINIDEC_H
#define NOCA_MINIDEC_H

#include "gguf.h"
#include "kernels.h"
#include <stdbool.h>
#include <stddef.h>

typedef struct {
    const float *alpha, *inv;
} MdSnake;

typedef struct {
    const float *w, *b;
    int cin, cout, k, dil;
} MdConv;

typedef struct {
    MdSnake a1, a2;
    MdConv c1;
    const float *w2, *b2;
} MdRes;

typedef struct {
    MdSnake act;
    const float *w, *b;
    int r, cin, cout, n_res;
    MdRes *res;
} MdStage;

typedef struct {
    const float *n1, *n2, *ls1, *ls2;
    const GgufTensor *qkv, *o, *w1g, *w1u, *w2;
} MdLayer;

typedef struct {
    GgufFile gguf;
    RopeTable rope;
    int d, dim, heads, ff, window, spf, sr, warm_frames, n_layers, n_stages;
    const float *winv, *w_rvq, *nmean, *nstd, *inp_b, *up_w, *up_b, *tf_norm;
    const GgufTensor *inp_w;
    MdLayer *layers;
    MdConv conv0, out;
    MdSnake out_act;
    MdStage *stages;
    int n_hists;
} MdModel;

typedef struct {
    int pos;
    float *up_tail; /* [2 * dim] */
    int n_kv;
    float **k;      /* each [window * dim] circular/sliding */
    float **v;
    float **hist;
    float **tail;
    /* Persistent single-frame decode workspace (zero per-frame malloc/free) */
    float *ws_buf;
    size_t ws_bytes;
    KernelScratch sc;
} MdState;

bool md_model_load(MdModel *m, const char *path, char *err, size_t err_sz);
void md_model_free(MdModel *m);

void md_state_init(const MdModel *m, MdState *st);
void md_state_copy(const MdModel *m, MdState *dst, const MdState *src);
void md_state_free(const MdModel *m, MdState *st);
void md_state_reset(const MdModel *m, MdState *st);

/* y[n * 512] -> audio[n * spf] (24 kHz mono f32 clamped [-1, 1]) */
void md_warm_up(const MdModel *m, MdState *st, const float *y_ref, int n_ref);
void md_decode(const MdModel *m, MdState *st, const float *y, int n, float *audio_out);

#endif
