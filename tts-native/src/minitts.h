#ifndef NOCA_MINITTS_H
#define NOCA_MINITTS_H

#include "gguf.h"
#include "kernels.h"
#include "tok.h"
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

#define MT_FRAME  0
#define MT_EOS    1
#define MT_START0 2
#define MT_END0   6
#define MT_DUR0   10
#define MT_STEPS  4
#define MT_DURMAX 100
#define MT_NE     (MT_DUR0 + MT_DURMAX + 1) /* 111 */

typedef struct {
    int block;
    int pass;
} MtBlockApp;

typedef struct {
    const GgufTensor *ln1_w, *ln1_b, *qkv, *o, *ln2_w, *ln2_b, *w1, *w2;
} MtBlock;

typedef struct {
    const GgufTensor *ln_w, *ln_b, *mlp0_w, *mlp0_b, *mlp2_w, *mlp2_b, *ada_w, *ada_b;
} MtHeadBlock;

typedef struct {
    GgufFile gguf;
    SpmTokenizer spm;
    RopeTable rope;

    int tok_vocab, xdim, d, layers, heads, ffn;
    int head_depth, head_width, z_dim, table_size;
    int lang0, text_unit, timestamps, ev0, n_ipa;
    char **languages;
    size_t n_languages;
    double *r50;
    size_t n_r50;
    float frames_scale;

    int steps, dur_floor, max_frames_cap;
    double temp, text_cfg, voice_cfg, event_temp;
    bool ref_gap;

    bool has_post;
    double *post_a, *post_b;

    const GgufTensor *emb, *inp, *bos, *ln_w, *ln_b, *zproj, *ev_w, *ev_b;
    const GgufTensor *h_inp_w, *h_inp_b, *h_cond_w, *h_cond_b, *h_fada_w, *h_fada_b, *h_out_w, *h_out_b;
    const GgufTensor *fr_mean, *fr_down_t, *fr_up_t;
    const GgufTensor *loop_emb;
    float *loop_gate;
    int n_gates;

    MtBlock *blocks;
    MtHeadBlock *hblocks;
    MtBlockApp *schedule;
    int n_sched;
    float *time_emb; /* [steps * head_width] */
} MtModel;

typedef struct {
    MtvVoice raw;
    char **units;
    size_t n_units;
    float *x; /* [raw.frames * xdim] */
} MtVoice;

typedef struct {
    int n_past;
    int cap;
    int n_layers;
    int H;
    int dh;
    uint16_t **k; /* each [H * cap * dh] */
    uint16_t **v;
} MtKvCache;

/* Callback invoked as each latent frame y[512] is generated (already post-transformed). Return false to cancel. */
typedef bool (*MtFrameCallback)(const float *y512, int frame_idx, const int32_t *stream, int stream_len,
                                int max_frames, void *user);

bool mt_model_load(MtModel *m, const char *path, char *err, size_t err_sz);
void mt_model_free(MtModel *m);

bool mt_voice_load(const MtModel *m, const char *mtv_path, const char *transcript, MtVoice *v,
                   char *err, size_t err_sz);
void mt_voice_free(MtVoice *v);

void mt_x_of_y(const MtModel *m, const float *y, int n, float *x);
void mt_y_of_x(const MtModel *m, const float *x, int n, float *y);
void mt_post(const MtModel *m, float *y, int n);

double mt_first_unit_start(const int32_t *stream, int stream_len, int max_frames);

typedef struct {
    int frames;
    int max_frames;
    int stream_len;
    int32_t *stream;
    bool eos;
    bool cancelled;
    double prefill_ms;
    double gen_ms;
} MtGenStats;

bool mt_generate(const MtModel *m, const MtVoice *voice, const char *lang, const char *text,
                 uint64_t seed, _Atomic uint64_t *cancel_gen, uint64_t my_gen,
                 MtFrameCallback cb, void *user, MtGenStats *stats, char *err, size_t err_sz);

#endif
