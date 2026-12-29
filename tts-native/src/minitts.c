#include "minitts.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const double MT_F   = 0.08;
static const double MT_RES = 0.02;

static const float PAUSE_STAND_IN[96] = {
    0.6112762f, 0.24949366f, 0.1665063f, 0.4025403f, 0.5646205f, -0.4149166f, 0.10755532f, -0.038453653f,
    0.3853294f, 0.1757354f, -0.550444f, 0.10692329f, 0.10014097f, -0.23271012f, 0.26907453f, 0.61406296f,
    -0.047926623f, 0.5332284f, -1.126599f, -0.2731144f, 0.3273891f, 0.3373711f, -0.9643106f, 0.1506864f,
    -0.35352263f, -0.20590968f, 0.1990969f, -0.52834076f, -0.06728998f, -0.39207283f, 0.41507992f, 0.03517689f,
    0.04766832f, 0.43705487f, 0.25113392f, -0.8302005f, 0.20948689f, -0.48914346f, -0.18777925f, 1.1601789f,
    -0.03142424f, -0.18367578f, 0.29389355f, 0.030138498f, -0.1018864f, 0.31021658f, -0.19949816f, -0.11135071f,
    0.49549243f, -0.27706102f, -0.16384463f, 0.38984975f, -0.22244768f, -0.5266474f, 0.11486789f, -0.15722695f,
    -0.39986977f, -0.36638632f, -0.52667964f, -0.26790655f, 0.19017392f, 0.4445065f, -0.11385598f, 0.12889928f,
    -0.27398425f, 0.35831022f, -0.3820128f, -0.547522f, -1.0243864f, 0.65310645f, 0.12512888f, 0.74695355f,
    -0.06483613f, 0.02257923f, 0.020700276f, -0.6066596f, -0.25877777f, -0.30546424f, 0.29634687f, -0.0680371f,
    0.17914379f, -0.10488617f, 0.29672763f, -0.3475399f, 0.18124537f, 0.005471935f, -0.41592774f, 0.028068697f,
    0.11583642f, 0.38030186f, 0.21914835f, -0.11258179f, -0.015433341f, -0.40923777f, 0.5304573f, 0.0395652f,
};

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static inline float siluf(float x) {
    return x / (1.0f + expf(-x));
}

/* Exact C++ std::mt19937_64 */
typedef struct {
    uint64_t mt[312];
    int mti;
} Mt64;

static void mt64_seed(Mt64 *rng, uint64_t seed) {
    rng->mt[0] = seed;
    for (int i = 1; i < 312; i++) {
        rng->mt[i] = 6364136223846793005ull * (rng->mt[i - 1] ^ (rng->mt[i - 1] >> 62)) + (uint64_t)i;
    }
    rng->mti = 312;
}

static uint64_t mt64_next(Mt64 *rng) {
    static const uint64_t mag01[2] = {0ull, 0xB5026F5AA96619E9ull};
    uint64_t x;
    if (rng->mti >= 312) {
        int i;
        for (i = 0; i < 312 - 156; i++) {
            x = (rng->mt[i] & 0xFFFFFFFF80000000ull) | (rng->mt[i + 1] & 0x7FFFFFFFull);
            rng->mt[i] = rng->mt[i + 156] ^ (x >> 1) ^ mag01[x & 1ull];
        }
        for (; i < 311; i++) {
            x = (rng->mt[i] & 0xFFFFFFFF80000000ull) | (rng->mt[i + 1] & 0x7FFFFFFFull);
            rng->mt[i] = rng->mt[i + (156 - 312)] ^ (x >> 1) ^ mag01[x & 1ull];
        }
        x = (rng->mt[311] & 0xFFFFFFFF80000000ull) | (rng->mt[0] & 0x7FFFFFFFull);
        rng->mt[311] = rng->mt[155] ^ (x >> 1) ^ mag01[x & 1ull];
        rng->mti = 0;
    }
    x = rng->mt[rng->mti++];
    x ^= (x >> 29) & 0x5555555555555555ull;
    x ^= (x << 17) & 0x71D67FFFEDA60000ull;
    x ^= (x << 37) & 0xFFF7EEE000000000ull;
    x ^= (x >> 43);
    return x;
}

static inline float mt64_unit(Mt64 *rng) {
    return (float)mt64_next(rng) / 18446744073709551616.0f;
}

static void draw_eps(Mt64 *g, float *out, int n) {
    for (int i = 0; i < n; i += 2) {
        float u, v, s;
        do {
            u = 2.0f * mt64_unit(g) - 1.0f;
            v = 2.0f * mt64_unit(g) - 1.0f;
            s = u * u + v * v;
        } while (s > 1.0f || s == 0.0f);
        float f = sqrtf(-2.0f * logf(s) / s);
        out[i] = u * f;
        if (i + 1 < n) out[i + 1] = v * f;
    }
}

static void draw_q(Mt64 *gc, float *out, int n) {
    for (int i = 0; i < n; i++) {
        float v;
        do {
            v = -logf(1.0f - mt64_unit(gc));
        } while (!(v > 0.0f));
        out[i] = v;
    }
}

static const GgufTensor *req_t(const GgufFile *g, const char *name, char *err, size_t err_sz) {
    const GgufTensor *t = gguf_find_tensor(g, name);
    if (!t) snprintf(err, err_sz, "missing tensor: %s", name);
    return t;
}

static const GgufTensor *req_blk(const GgufFile *g, const char *pre, int idx, const char *leaf,
                                 char *err, size_t err_sz) {
    char buf[128];
    snprintf(buf, sizeof(buf), "%s.%d.%s", pre, idx, leaf);
    return req_t(g, buf, err, err_sz);
}

static void compute_time_emb(MtModel *m) {
    const GgufTensor *freq = gguf_find_tensor(&m->gguf, "head.times.0.freq");
    const GgufTensor *w0 = gguf_find_tensor(&m->gguf, "head.times.0.mlp.0.weight");
    const GgufTensor *b0 = gguf_find_tensor(&m->gguf, "head.times.0.mlp.0.bias");
    const GgufTensor *w2 = gguf_find_tensor(&m->gguf, "head.times.0.mlp.2.weight");
    const GgufTensor *b2 = gguf_find_tensor(&m->gguf, "head.times.0.mlp.2.bias");
    const GgufTensor *alpha = gguf_find_tensor(&m->gguf, "head.times.0.mlp.3.alpha");

    int nf = (int)freq->dims[0];
    int W = m->head_width;
    int S = m->steps;
    const float *fp = (const float *)freq->data;
    const float *w0p = (const float *)w0->data, *b0p = (const float *)b0->data;
    const float *w2p = (const float *)w2->data, *b2p = (const float *)b2->data;
    const float *ap = (const float *)alpha->data;

    m->time_emb = (float *)calloc((size_t)S * (size_t)W, sizeof(float));
    float *in = (float *)malloc((size_t)(2 * nf) * sizeof(float));
    float *h1 = (float *)malloc((size_t)W * sizeof(float));
    float *h2 = (float *)malloc((size_t)W * sizeof(float));

    for (int s = 0; s < S; s++) {
        float t = (float)((double)s / (double)S);
        for (int j = 0; j < nf; j++) {
            float a = t * fp[j];
            in[j] = cosf(a);
            in[nf + j] = sinf(a);
        }
        for (int o = 0; o < W; o++) {
            double acc = 0.0;
            for (int j = 0; j < 2 * nf; j++) acc += (double)w0p[(size_t)o * (size_t)(2 * nf) + (size_t)j] * in[j];
            h1[o] = siluf((float)acc + b0p[o]);
        }
        double mean = 0.0;
        for (int o = 0; o < W; o++) {
            double acc = 0.0;
            for (int j = 0; j < W; j++) acc += (double)w2p[(size_t)o * (size_t)W + (size_t)j] * h1[j];
            h2[o] = (float)acc + b2p[o];
            mean += h2[o];
        }
        mean /= (double)W;
        double var = 0.0;
        for (int o = 0; o < W; o++) {
            double dv = h2[o] - mean;
            var += dv * dv;
        }
        float den = sqrtf((float)(var / (double)(W - 1)) + 1e-5f);
        float *dst = m->time_emb + (size_t)s * (size_t)W;
        for (int o = 0; o < W; o++) dst[o] = h2[o] * ap[o] / den;
    }
    free(in);
    free(h1);
    free(h2);
}

bool mt_model_load(MtModel *m, const char *path, char *err, size_t err_sz) {
    memset(m, 0, sizeof(*m));
    if (!gguf_open(&m->gguf, path, err, err_sz)) return false;
    const GgufFile *g = &m->gguf;

    const char *arch = NULL;
    uint64_t alen = 0;
    if (!gguf_str(g, "general.architecture", &arch, &alen) || alen != 7 || memcmp(arch, "minitts", 7) != 0) {
        snprintf(err, err_sz, "not a minitts GGUF");
        mt_model_free(m);
        return false;
    }

    uint32_t u = 0;
    gguf_u32(g, "minitts.tok_vocab", &u); m->tok_vocab = (int)u;
    gguf_u32(g, "minitts.xdim", &u); m->xdim = (int)u;
    gguf_u32(g, "minitts.d", &u); m->d = (int)u;
    gguf_u32(g, "minitts.layers", &u); m->layers = (int)u;
    gguf_u32(g, "minitts.heads", &u); m->heads = (int)u;
    gguf_u32(g, "minitts.ffn", &u); m->ffn = (int)u;
    gguf_u32(g, "minitts.head_depth", &u); m->head_depth = (int)u;
    gguf_u32(g, "minitts.head_width", &u); m->head_width = (int)u;
    gguf_u32(g, "minitts.z_dim", &u); m->z_dim = (int)u;
    gguf_u32(g, "minitts.table_size", &u); m->table_size = (int)u;
    gguf_u32(g, "minitts.ids.lang0", &u); m->lang0 = (int)u;
    gguf_u32(g, "minitts.ids.text_unit", &u); m->text_unit = (int)u;
    gguf_u32(g, "minitts.ids.timestamps", &u); m->timestamps = (int)u;
    gguf_u32(g, "minitts.ids.ev0", &u); m->ev0 = (int)u;
    u = 0; gguf_u32(g, "minitts.ids.n_ipa", &u); m->n_ipa = (int)u;
    gguf_f32(g, "minitts.frames.scale", &m->frames_scale);

    gguf_u32(g, "minitts.settings.steps", &u); m->steps = (int)u;
    gguf_f64(g, "minitts.settings.temp", &m->temp);
    gguf_f64(g, "minitts.settings.text", &m->text_cfg);
    gguf_f64(g, "minitts.settings.voice", &m->voice_cfg);
    m->event_temp = 1.0; gguf_f64(g, "minitts.settings.event_temp", &m->event_temp);
    m->ref_gap = false; gguf_bool(g, "minitts.settings.ref_gap", &m->ref_gap);
    u = 0; gguf_u32(g, "minitts.settings.dur_floor", &u); m->dur_floor = (int)u;
    gguf_u32(g, "minitts.settings.max_frames_cap", &u); m->max_frames_cap = (int)u;

    if (!gguf_arr_str(g, "minitts.languages", &m->languages, &m->n_languages) ||
        !gguf_arr_f64(g, "minitts.settings.r50", &m->r50, &m->n_r50) ||
        !spm_load(&m->spm, g, err, err_sz)) {
        mt_model_free(m);
        return false;
    }

    const char *ptag = NULL;
    uint64_t ptlen = 0;
    if (gguf_str(g, "minitts.post.tag", &ptag, &ptlen) && ptlen > 0) {
        size_t pa = 0, pb = 0;
        if (!gguf_arr_f64(g, "minitts.post.a", &m->post_a, &pa) ||
            !gguf_arr_f64(g, "minitts.post.b", &m->post_b, &pb) ||
            (int)pa != m->xdim || (int)pb != m->xdim) {
            snprintf(err, err_sz, "bad post.a / post.b");
            mt_model_free(m);
            return false;
        }
        m->has_post = true;
    }

    m->emb = req_t(g, "emb.weight", err, err_sz);
    m->inp = req_t(g, "inp.weight", err, err_sz);
    m->bos = req_t(g, "bos", err, err_sz);
    m->ln_w = req_t(g, "ln.weight", err, err_sz);
    m->ln_b = req_t(g, "ln.bias", err, err_sz);
    m->zproj = req_t(g, "zproj.weight", err, err_sz);
    m->ev_w = req_t(g, "ev.weight", err, err_sz);
    m->ev_b = req_t(g, "ev.bias", err, err_sz);
    m->h_inp_w = req_t(g, "head.inp.weight", err, err_sz);
    m->h_inp_b = req_t(g, "head.inp.bias", err, err_sz);
    m->h_cond_w = req_t(g, "head.cond.weight", err, err_sz);
    m->h_cond_b = req_t(g, "head.cond.bias", err, err_sz);
    m->h_fada_w = req_t(g, "head.fada.1.weight", err, err_sz);
    m->h_fada_b = req_t(g, "head.fada.1.bias", err, err_sz);
    m->h_out_w = req_t(g, "head.out.weight", err, err_sz);
    m->h_out_b = req_t(g, "head.out.bias", err, err_sz);
    m->fr_mean = req_t(g, "frames.mean", err, err_sz);
    m->fr_down_t = req_t(g, "frames.down_t", err, err_sz);
    m->fr_up_t = req_t(g, "frames.up_t", err, err_sz);
    m->loop_emb = gguf_find_tensor(g, "loop_emb");

    if (!m->emb || !m->inp || !m->bos || !m->ln_w || !m->ln_b || !m->zproj || !m->ev_w || !m->ev_b ||
        !m->h_inp_w || !m->h_inp_b || !m->h_cond_w || !m->h_cond_b || !m->h_fada_w || !m->h_fada_b ||
        !m->h_out_w || !m->h_out_b || !m->fr_mean || !m->fr_down_t || !m->fr_up_t) {
        mt_model_free(m);
        return false;
    }

    m->blocks = (MtBlock *)calloc((size_t)m->layers, sizeof(MtBlock));
    for (int i = 0; i < m->layers; i++) {
        MtBlock *b = &m->blocks[i];
        b->ln1_w = req_blk(g, "blocks", i, "ln1.weight", err, err_sz);
        b->ln1_b = req_blk(g, "blocks", i, "ln1.bias", err, err_sz);
        b->qkv   = req_blk(g, "blocks", i, "qkv.weight", err, err_sz);
        b->o     = req_blk(g, "blocks", i, "o.weight", err, err_sz);
        b->ln2_w = req_blk(g, "blocks", i, "ln2.weight", err, err_sz);
        b->ln2_b = req_blk(g, "blocks", i, "ln2.bias", err, err_sz);
        b->w1    = req_blk(g, "blocks", i, "w1.weight", err, err_sz);
        b->w2    = req_blk(g, "blocks", i, "w2.weight", err, err_sz);
        if (!b->ln1_w || !b->qkv || !b->o || !b->w1 || !b->w2) { mt_model_free(m); return false; }
    }

    m->hblocks = (MtHeadBlock *)calloc((size_t)m->head_depth, sizeof(MtHeadBlock));
    for (int i = 0; i < m->head_depth; i++) {
        MtHeadBlock *h = &m->hblocks[i];
        h->ln_w   = req_blk(g, "head.blocks", i, "ln.weight", err, err_sz);
        h->ln_b   = req_blk(g, "head.blocks", i, "ln.bias", err, err_sz);
        h->mlp0_w = req_blk(g, "head.blocks", i, "mlp.0.weight", err, err_sz);
        h->mlp0_b = req_blk(g, "head.blocks", i, "mlp.0.bias", err, err_sz);
        h->mlp2_w = req_blk(g, "head.blocks", i, "mlp.2.weight", err, err_sz);
        h->mlp2_b = req_blk(g, "head.blocks", i, "mlp.2.bias", err, err_sz);
        h->ada_w  = req_blk(g, "head.blocks", i, "ada.1.weight", err, err_sz);
        h->ada_b  = req_blk(g, "head.blocks", i, "ada.1.bias", err, err_sz);
        if (!h->ln_w || !h->mlp0_w || !h->mlp2_w || !h->ada_w) { mt_model_free(m); return false; }
    }

    uint32_t la = 0, lb = 0, ln = 0, luse = 0;
    const char *lmode = NULL;
    uint64_t lmlen = 0;
    if (gguf_u32(g, "minitts.loop.a", &la) && gguf_u32(g, "minitts.loop.b", &lb) &&
        gguf_u32(g, "minitts.loop.n", &ln) && gguf_u32(g, "minitts.loop.use", &luse) &&
        gguf_str(g, "minitts.loop.mode", &lmode, &lmlen)) {
        bool is_range = (lmlen == 5 && memcmp(lmode, "range", 5) == 0);
        int max_sched = m->layers + (int)luse * (int)(lb - la);
        m->schedule = (MtBlockApp *)malloc((size_t)max_sched * sizeof(MtBlockApp));
        int k = 0;
        if (is_range) {
            for (int i = 0; i < (int)lb; i++) m->schedule[k++] = (MtBlockApp){i, -1};
            for (int p = 0; p < (int)luse; p++) {
                for (int i = (int)la; i < (int)lb; i++) m->schedule[k++] = (MtBlockApp){i, p};
            }
            for (int i = (int)lb; i < m->layers; i++) m->schedule[k++] = (MtBlockApp){i, -1};
            m->n_gates = (int)ln;
        } else {
            for (int i = 0; i < m->layers; i++) {
                m->schedule[k++] = (MtBlockApp){i, -1};
                if (i >= (int)la && i < (int)lb) {
                    for (int p = 0; p < (int)luse; p++) m->schedule[k++] = (MtBlockApp){i, (i - (int)la) * (int)ln + p};
                }
            }
            m->n_gates = (int)ln * (int)(lb - la);
        }
        m->n_sched = k;
        const GgufTensor *lg = req_t(g, "loop_gate", err, err_sz);
        if (!lg) { mt_model_free(m); return false; }
        m->loop_gate = (float *)malloc((size_t)m->n_gates * sizeof(float));
        memcpy(m->loop_gate, lg->data, (size_t)m->n_gates * sizeof(float));
    } else {
        m->schedule = (MtBlockApp *)malloc((size_t)m->layers * sizeof(MtBlockApp));
        for (int i = 0; i < m->layers; i++) m->schedule[i] = (MtBlockApp){i, -1};
        m->n_sched = m->layers;
    }

    rope_init(&m->rope, m->d / m->heads, 2048, 10000.0f);
    compute_time_emb(m);
    return true;
}

void mt_model_free(MtModel *m) {
    if (!m) return;
    rope_free(&m->rope);
    spm_free(&m->spm);
    gguf_free_str_arr(m->languages, m->n_languages);
    free(m->r50);
    free(m->post_a);
    free(m->post_b);
    free(m->blocks);
    free(m->hblocks);
    free(m->schedule);
    free(m->loop_gate);
    free(m->time_emb);
    gguf_close(&m->gguf);
    memset(m, 0, sizeof(*m));
}

static int lang_index(const MtModel *m, const char *iso) {
    for (size_t i = 0; i < m->n_languages; i++) {
        if (strcmp(m->languages[i], iso) == 0) return (int)i;
    }
    return -1;
}

void mt_x_of_y(const MtModel *m, const float *y, int n, float *x) {
    int X = m->xdim, Y = 512;
    const float *mean = (const float *)m->fr_mean->data;
    const float *dt = (const float *)m->fr_down_t->data;
    for (int r = 0; r < n; r++) {
        const float *yr = y + (size_t)r * (size_t)Y;
        float *xr = x + (size_t)r * (size_t)X;
        for (int k = 0; k < X; k++) {
            double acc = 0.0;
            const float *wk = dt + (size_t)k * (size_t)Y;
            for (int j = 0; j < Y; j++) acc += (double)(yr[j] - mean[j]) * (double)wk[j];
            xr[k] = (float)acc / m->frames_scale;
        }
    }
}

void mt_y_of_x(const MtModel *m, const float *x, int n, float *y) {
    int X = m->xdim, Y = 512;
    const float *mean = (const float *)m->fr_mean->data;
    const float *ut = (const float *)m->fr_up_t->data;
    for (int r = 0; r < n; r++) {
        const float *xr = x + (size_t)r * (size_t)X;
        float *yr = y + (size_t)r * (size_t)Y;
        for (int j = 0; j < Y; j++) {
            double acc = 0.0;
            const float *wj = ut + (size_t)j * (size_t)X;
            for (int k = 0; k < X; k++) acc += (double)(xr[k] * m->frames_scale) * (double)wj[k];
            yr[j] = mean[j] + (float)acc;
        }
    }
}

void mt_post(const MtModel *m, float *y, int n) {
    if (!m->has_post) return;
    int X = m->xdim, Y = 512;
    const float *mean = (const float *)m->fr_mean->data;
    const float *dt = (const float *)m->fr_down_t->data;
    const float *ut = (const float *)m->fr_up_t->data;
    double dx[256];
    for (int r = 0; r < n; r++) {
        float *yr = y + (size_t)r * (size_t)Y;
        for (int k = 0; k < X; k++) {
            double acc = 0.0;
            const float *wk = dt + (size_t)k * (size_t)Y;
            for (int j = 0; j < Y; j++) acc += (double)(yr[j] - mean[j]) * (double)wk[j];
            double xp = (double)(float)acc;
            dx[k] = m->post_a[k] * xp + m->post_b[k] - xp;
        }
        for (int j = 0; j < Y; j++) {
            double acc = 0.0;
            const float *wj = ut + (size_t)j * (size_t)X;
            for (int k = 0; k < X; k++) acc += dx[k] * (double)wj[k];
            yr[j] = (float)((double)yr[j] + acc);
        }
    }
}

bool mt_voice_load(const MtModel *m, const char *mtv_path, const char *transcript, MtVoice *v,
                   char *err, size_t err_sz) {
    memset(v, 0, sizeof(*v));
    if (!mtv_load(mtv_path, &v->raw, err, err_sz)) return false;
    char *norm = text_quote_map(transcript);
    v->units = text_whitespace_units(norm, &v->n_units);
    free(norm);
    v->x = (float *)malloc((size_t)v->raw.frames * (size_t)m->xdim * sizeof(float));
    mt_x_of_y(m, v->raw.y, v->raw.frames, v->x);
    return true;
}

void mt_voice_free(MtVoice *v) {
    if (!v) return;
    mtv_free(&v->raw);
    text_free_units(v->units, v->n_units);
    free(v->x);
    memset(v, 0, sizeof(*v));
}

static void kv_init(MtKvCache *kv, int n_layers, int H, int dh, int cap) {
    kv->n_past = 0;
    kv->cap = cap;
    kv->n_layers = n_layers;
    kv->H = H;
    kv->dh = dh;
    kv->k = (uint16_t **)calloc((size_t)n_layers, sizeof(uint16_t *));
    kv->v = (uint16_t **)calloc((size_t)n_layers, sizeof(uint16_t *));
    for (int l = 0; l < n_layers; l++) {
        size_t sz = (size_t)H * (size_t)cap * (size_t)dh * sizeof(uint16_t);
        kv->k[l] = (uint16_t *)malloc(sz);
        kv->v[l] = (uint16_t *)malloc(sz);
    }
}

static void kv_free(MtKvCache *kv) {
    if (!kv) return;
    for (int l = 0; l < kv->n_layers; l++) {
        free(kv->k[l]);
        free(kv->v[l]);
    }
    free(kv->k);
    free(kv->v);
    memset(kv, 0, sizeof(*kv));
}

static void kv_copy_prefix(MtKvCache *dst, const MtKvCache *src, int n) {
    int H = src->H, dh = src->dh;
    for (int l = 0; l < src->n_layers; l++) {
        for (int h = 0; h < H; h++) {
            size_t bytes = (size_t)n * (size_t)dh * sizeof(uint16_t);
            memcpy(dst->k[l] + (size_t)h * (size_t)dst->cap * (size_t)dh,
                   src->k[l] + (size_t)h * (size_t)src->cap * (size_t)dh, bytes);
            memcpy(dst->v[l] + (size_t)h * (size_t)dst->cap * (size_t)dh,
                   src->v[l] + (size_t)h * (size_t)src->cap * (size_t)dh, bytes);
        }
    }
    dst->n_past = n;
}

typedef struct {
    int32_t id; /* >=0 token, -1 frame, -2 bos */
    const float *x;
} MtElem;

static void branch_forward(const MtModel *m, MtKvCache *kv, const MtElem *elems, int N,
                           float *z_out, KernelScratch *sc) {
    int d = m->d, H = m->heads, dh = d / H, X = m->xdim, ffn = m->ffn;
    const float *emb_p = (const float *)m->emb->data;
    const float *bos_p = (const float *)m->bos->data;

    float *x = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    float *h = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    float *qkv = (float *)malloc((size_t)N * (size_t)(3 * d) * sizeof(float));
    float *att = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    float *proj = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    float *ff = (float *)malloc((size_t)N * (size_t)ffn * sizeof(float));
    float *x0 = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    float *u = (float *)malloc((size_t)N * (size_t)d * sizeof(float));
    int32_t *pos = (int32_t *)malloc((size_t)N * sizeof(int32_t));

    int past = kv->n_past;
    for (int i = 0; i < N; i++) {
        pos[i] = past + i;
        int32_t id = elems[i].id >= 0 ? elems[i].id : 0;
        memcpy(x + (size_t)i * (size_t)d, emb_p + (size_t)id * (size_t)d, (size_t)d * sizeof(float));
        if (elems[i].id == -2) {
            vDSP_vadd(x + (size_t)i * (size_t)d, 1, bos_p, 1, x + (size_t)i * (size_t)d, 1, (vDSP_Length)d);
        } else if (elems[i].id == -1) {
            float xq[256];
            for (int j = 0; j < X; j++) xq[j] = fp16_to_fp32(fp32_to_fp16(elems[i].x[j]));
            linear_f32_raw_add((const float *)m->inp->data, X, d, NULL, xq, 1, x + (size_t)i * (size_t)d);
        }
    }

    int last_pass = -999;
    for (int l = 0; l < m->n_sched; l++) {
        int p = m->schedule[l].pass;
        const MtBlock *B = &m->blocks[m->schedule[l].block];
        if (p >= 0 && p != last_pass) {
            memcpy(x0, x, (size_t)N * (size_t)d * sizeof(float));
            if (m->loop_emb) {
                const float *le = (const float *)m->loop_emb->data + (size_t)p * (size_t)d;
                for (int i = 0; i < N; i++) vDSP_vadd(x + (size_t)i * (size_t)d, 1, le, 1, x + (size_t)i * (size_t)d, 1, (vDSP_Length)d);
            }
            memcpy(u, x, (size_t)N * (size_t)d * sizeof(float));
        }
        last_pass = p;

        layernorm_f32(x, (const float *)B->ln1_w->data, (const float *)B->ln1_b->data, N, d, 1e-5f, h);
        linear_forward(B->qkv, NULL, h, N, qkv, sc);

        rope_apply_strided(qkv, 3 * d, N, H, dh, pos, &m->rope);
        rope_apply_strided(qkv + d, 3 * d, N, H, dh, pos, &m->rope);

        kv_store_f16(kv->k[l], kv->v[l], kv->cap, past, H, dh, qkv, 3 * d, N);
        attend_f16(kv->k[l], kv->v[l], kv->cap, qkv, 3 * d, N, past, H, dh, 0, att);

        linear_forward(B->o, NULL, att, N, proj, sc);
        vDSP_vadd(x, 1, proj, 1, x, 1, (vDSP_Length)((size_t)N * (size_t)d));

        layernorm_f32(x, (const float *)B->ln2_w->data, (const float *)B->ln2_b->data, N, d, 1e-5f, h);
        linear_forward(B->w1, NULL, h, N, ff, sc);
        gelu_tanh_inplace(ff, (size_t)N * (size_t)ffn);
        linear_forward(B->w2, NULL, ff, N, proj, sc);
        vDSP_vadd(x, 1, proj, 1, x, 1, (vDSP_Length)((size_t)N * (size_t)d));

        bool end_pass = (p >= 0) && (l + 1 == m->n_sched || m->schedule[l + 1].pass != p);
        if (end_pass) {
            float g = m->loop_gate[p];
            size_t cnt = (size_t)N * (size_t)d;
            for (size_t i = 0; i < cnt; i++) x[i] = x0[i] + g * (x[i] - u[i]);
        }
    }

    kv->n_past = past + N;
    if (z_out) {
        float last_h[1024];
        layernorm_f32(x + (size_t)(N - 1) * (size_t)d, (const float *)m->ln_w->data, (const float *)m->ln_b->data, 1, d, 1e-5f, last_h);
        linear_f32_raw((const float *)m->zproj->data, d, m->z_dim, NULL, last_h, 1, z_out);
    }

    free(x); free(h); free(qkv); free(att); free(proj); free(ff); free(x0); free(u); free(pos);
}

static void branch_forward_pair(const MtModel *m, MtKvCache *kv0, MtKvCache *kv1,
                                const MtElem *el0, const MtElem *el1,
                                float *z0, float *z1, KernelScratch *sc) {
    int d = m->d, H = m->heads, dh = d / H, X = m->xdim, ffn = m->ffn;
    const float *emb_p = (const float *)m->emb->data;

    float x0[512], x1[512], h0[512], h1[512], qkv0[1536], qkv1[1536];
    float att0[512], att1[512], proj0[512], proj1[512], ff0[2048], ff1[2048];
    float lx0[512], lx1[512], u0[512], u1[512];
    int32_t pos0 = kv0->n_past, pos1 = kv1->n_past;

    int32_t id0 = el0->id >= 0 ? el0->id : 0;
    int32_t id1 = el1->id >= 0 ? el1->id : 0;
    memcpy(x0, emb_p + (size_t)id0 * (size_t)d, (size_t)d * sizeof(float));
    memcpy(x1, emb_p + (size_t)id1 * (size_t)d, (size_t)d * sizeof(float));
    if (el0->id == -1) {
        float xq[256];
        for (int j = 0; j < X; j++) xq[j] = fp16_to_fp32(fp32_to_fp16(el0->x[j]));
        linear_f32_raw_add((const float *)m->inp->data, X, d, NULL, xq, 1, x0);
    }
    if (el1->id == -1) {
        float xq[256];
        for (int j = 0; j < X; j++) xq[j] = fp16_to_fp32(fp32_to_fp16(el1->x[j]));
        linear_f32_raw_add((const float *)m->inp->data, X, d, NULL, xq, 1, x1);
    }

    int last_pass = -999;
    for (int l = 0; l < m->n_sched; l++) {
        int p = m->schedule[l].pass;
        const MtBlock *B = &m->blocks[m->schedule[l].block];
        if (p >= 0 && p != last_pass) {
            memcpy(lx0, x0, (size_t)d * sizeof(float));
            memcpy(lx1, x1, (size_t)d * sizeof(float));
            if (m->loop_emb) {
                const float *le = (const float *)m->loop_emb->data + (size_t)p * (size_t)d;
                vDSP_vadd(x0, 1, le, 1, x0, 1, (vDSP_Length)d);
                vDSP_vadd(x1, 1, le, 1, x1, 1, (vDSP_Length)d);
            }
            memcpy(u0, x0, (size_t)d * sizeof(float));
            memcpy(u1, x1, (size_t)d * sizeof(float));
        }
        last_pass = p;

        layernorm_f32(x0, (const float *)B->ln1_w->data, (const float *)B->ln1_b->data, 1, d, 1e-5f, h0);
        layernorm_f32(x1, (const float *)B->ln1_w->data, (const float *)B->ln1_b->data, 1, d, 1e-5f, h1);
        linear_forward_pair(B->qkv, NULL, h0, h1, qkv0, qkv1, sc);

        rope_apply_strided(qkv0, 3 * d, 1, H, dh, &pos0, &m->rope);
        rope_apply_strided(qkv0 + d, 3 * d, 1, H, dh, &pos0, &m->rope);
        rope_apply_strided(qkv1, 3 * d, 1, H, dh, &pos1, &m->rope);
        rope_apply_strided(qkv1 + d, 3 * d, 1, H, dh, &pos1, &m->rope);

        kv_store_f16(kv0->k[l], kv0->v[l], kv0->cap, pos0, H, dh, qkv0, 3 * d, 1);
        kv_store_f16(kv1->k[l], kv1->v[l], kv1->cap, pos1, H, dh, qkv1, 3 * d, 1);
        attend_f16(kv0->k[l], kv0->v[l], kv0->cap, qkv0, 3 * d, 1, pos0, H, dh, 0, att0);
        attend_f16(kv1->k[l], kv1->v[l], kv1->cap, qkv1, 3 * d, 1, pos1, H, dh, 0, att1);

        linear_forward_pair(B->o, NULL, att0, att1, proj0, proj1, sc);
        vDSP_vadd(x0, 1, proj0, 1, x0, 1, (vDSP_Length)d);
        vDSP_vadd(x1, 1, proj1, 1, x1, 1, (vDSP_Length)d);

        layernorm_f32(x0, (const float *)B->ln2_w->data, (const float *)B->ln2_b->data, 1, d, 1e-5f, h0);
        layernorm_f32(x1, (const float *)B->ln2_w->data, (const float *)B->ln2_b->data, 1, d, 1e-5f, h1);
        linear_forward_pair(B->w1, NULL, h0, h1, ff0, ff1, sc);
        gelu_tanh_inplace(ff0, (size_t)ffn);
        gelu_tanh_inplace(ff1, (size_t)ffn);
        linear_forward_pair(B->w2, NULL, ff0, ff1, proj0, proj1, sc);
        vDSP_vadd(x0, 1, proj0, 1, x0, 1, (vDSP_Length)d);
        vDSP_vadd(x1, 1, proj1, 1, x1, 1, (vDSP_Length)d);

        bool end_pass = (p >= 0) && (l + 1 == m->n_sched || m->schedule[l + 1].pass != p);
        if (end_pass) {
            float g = m->loop_gate[p];
            for (int i = 0; i < d; i++) {
                x0[i] = lx0[i] + g * (x0[i] - u0[i]);
                x1[i] = lx1[i] + g * (x1[i] - u1[i]);
            }
        }
    }

    kv0->n_past = pos0 + 1;
    kv1->n_past = pos1 + 1;
    layernorm_f32(x0, (const float *)m->ln_w->data, (const float *)m->ln_b->data, 1, d, 1e-5f, h0);
    layernorm_f32(x1, (const float *)m->ln_w->data, (const float *)m->ln_b->data, 1, d, 1e-5f, h1);
    linear_f32_raw((const float *)m->zproj->data, d, m->z_dim, NULL, h0, 1, z0);
    linear_f32_raw((const float *)m->zproj->data, d, m->z_dim, NULL, h1, 1, z1);
}

static void flow_head_run(const MtModel *m, const float *zg, const float *x0, float *x_out, KernelScratch *sc) {
    int W = m->head_width, S = m->steps, X = m->xdim, Z = m->z_dim;
    float cz[1024];
    linear_f32_raw((const float *)m->h_cond_w->data, Z, W, (const float *)m->h_cond_b->data, zg, 1, cz);

    float sy[16 * 512];
    for (int s = 0; s < S; s++) {
        const float *te = m->time_emb + (size_t)s * (size_t)W;
        float *dst = sy + (size_t)s * (size_t)W;
        for (int i = 0; i < W; i++) dst[i] = siluf(te[i] + cz[i]);
    }

    float *ada[8];
    for (int b = 0; b < m->head_depth; b++) {
        ada[b] = (float *)malloc((size_t)S * (size_t)(3 * W) * sizeof(float));
        linear_forward(m->hblocks[b].ada_w, (const float *)m->hblocks[b].ada_b->data, sy, S, ada[b], sc);
    }
    float *fada = (float *)malloc((size_t)S * (size_t)(2 * W) * sizeof(float));
    linear_forward(m->h_fada_w, (const float *)m->h_fada_b->data, sy, S, fada, sc);

    float x[256], h[512], t[512], m1[512], m2[512], v[256];
    memcpy(x, x0, (size_t)X * sizeof(float));
    float inv_s = 1.0f / (float)S;

    for (int s = 0; s < S; s++) {
        linear_f32_raw((const float *)m->h_inp_w->data, X, W, (const float *)m->h_inp_b->data, x, 1, h);
        for (int b = 0; b < m->head_depth; b++) {
            const MtHeadBlock *B = &m->hblocks[b];
            const float *sh = ada[b] + (size_t)s * (size_t)(3 * W);
            const float *sc1 = sh + W;
            const float *gt = sh + 2 * W;
            layernorm_f32(h, (const float *)B->ln_w->data, (const float *)B->ln_b->data, 1, W, 1e-6f, t);
            for (int i = 0; i < W; i++) t[i] = t[i] * (sc1[i] + 1.0f) + sh[i];
            linear_forward(B->mlp0_w, (const float *)B->mlp0_b->data, t, 1, m1, sc);
            silu_inplace(m1, (size_t)W);
            linear_forward(B->mlp2_w, (const float *)B->mlp2_b->data, m1, 1, m2, sc);
            for (int i = 0; i < W; i++) h[i] += gt[i] * m2[i];
        }
        const float *fsh = fada + (size_t)s * (size_t)(2 * W);
        const float *fsc = fsh + W;
        float mean = 0.0f;
        vDSP_meanv(h, 1, &mean, (vDSP_Length)W);
        float var = 0.0f;
        for (int i = 0; i < W; i++) { float dv = h[i] - mean; var += dv * dv; }
        float inv = 1.0f / sqrtf(var / (float)W + 1e-6f);
        for (int i = 0; i < W; i++) t[i] = (h[i] - mean) * inv * (fsc[i] + 1.0f) + fsh[i];
        linear_f32_raw((const float *)m->h_out_w->data, W, X, (const float *)m->h_out_b->data, t, 1, v);
        for (int i = 0; i < X; i++) x[i] += v[i] * inv_s;
    }

    memcpy(x_out, x, (size_t)X * sizeof(float));
    for (int b = 0; b < m->head_depth; b++) free(ada[b]);
    free(fada);
}

/* Grammar matching minitts.cpp */
enum { PH_FREE = 0, PH_STRESS, PH_OPEN, PH_GAP, PH_PAUSE, PH_TRAIL };

typedef struct {
    int n_units, done, phase;
    double last_end, start, end, until;
    bool has_end;
} MtGrammar;

static double gr_time(int frames, int o) { return frames * MT_F + o * MT_RES; }
static bool gr_slot(double t, int frames, int *o_out) {
    double j0 = frames * MT_F;
    int o = (int)nearbyint((t - j0) / MT_RES);
    *o_out = o;
    return (0 <= o && o < MT_STEPS && fabs(t - (j0 + o * MT_RES)) < 1e-6);
}

static int gr_allowed(const MtGrammar *g, int frames, uint8_t *al) {
    memset(al, 0, MT_NE);
    if (g->phase == PH_GAP) {
        bool last = (g->done == g->n_units);
        int o = 0;
        gr_slot(g->last_end, frames, &o);
        int e = (int)nearbyint(g->last_end / MT_RES);
        for (int d = 1; d <= MT_DURMAX; d++) al[MT_DUR0 + d] = (!last || (e + d) % MT_STEPS == 0) ? 1 : 0;
        if (last) al[MT_EOS] = (o == 0) ? 1 : 0;
        else if (o >= 0 && o < MT_STEPS) al[MT_START0 + o] = 1;
        return -1;
    }
    if (g->phase == PH_PAUSE || g->phase == PH_TRAIL) {
        int o = 0;
        if (gr_slot(g->until, frames, &o)) return g->phase == PH_TRAIL ? MT_EOS : MT_START0 + o;
        al[MT_FRAME] = 1;
        return -1;
    }
    if (g->phase == PH_STRESS) {
        for (int d = 1; d <= MT_DURMAX; d++) al[MT_DUR0 + d] = 1;
        return -1;
    }
    if (g->phase == PH_OPEN) {
        if (!g->has_end) {
            al[MT_FRAME] = 1;
            for (int o = 0; o < MT_STEPS; o++) al[MT_END0 + o] = (gr_time(frames, o) >= g->start + MT_RES - 1e-6) ? 1 : 0;
            return -1;
        }
        int o = 0;
        if (gr_slot(g->end, frames, &o)) return MT_END0 + o;
        al[MT_FRAME] = 1;
        return -1;
    }
    al[MT_FRAME] = 1;
    if (g->done < g->n_units) {
        for (int o = 0; o < MT_STEPS; o++) al[MT_START0 + o] = (gr_time(frames, o) >= g->last_end - 1e-6) ? 1 : 0;
    } else {
        al[MT_EOS] = 1;
    }
    return -1;
}

static void gr_advance(MtGrammar *g, int c, int frames) {
    if (c >= MT_START0 && c < MT_END0) {
        g->start = gr_time(frames, c - MT_START0);
        g->phase = PH_STRESS;
    } else if (g->phase == PH_GAP && c >= MT_DUR0 && c < MT_NE) {
        g->until = g->last_end + (c - MT_DUR0) * MT_RES;
        g->phase = (g->done == g->n_units) ? PH_TRAIL : PH_PAUSE;
    } else if (c >= MT_DUR0 && c < MT_NE) {
        g->end = g->start + (c - MT_DUR0) * MT_RES;
        g->has_end = true;
        g->phase = PH_OPEN;
    } else if (c >= MT_END0 && c < MT_DUR0) {
        g->last_end = g->has_end ? g->end : gr_time(frames, c - MT_END0);
        g->done++;
        g->has_end = false;
        g->phase = PH_GAP;
    }
}

static int sample_gumbel(const float *lg, const uint8_t *al, const float *q, int n) {
    float mx = -INFINITY;
    for (int i = 0; i < n; i++) if (al[i] && lg[i] > mx) mx = lg[i];
    float p[MT_NE];
    float sum = 0.0f;
    for (int i = 0; i < n; i++) {
        if (al[i]) { p[i] = expf(lg[i] - mx); sum += p[i]; }
        else p[i] = 0.0f;
    }
    float inv = 1.0f / sum;
    int best = -1;
    float bv = -1.0f;
    for (int i = 0; i < n; i++) {
        float r = (p[i] * inv) / q[i];
        if (best < 0 || r > bv) { best = i; bv = r; }
    }
    return best;
}

double mt_first_unit_start(const int32_t *stream, int stream_len, int max_frames) {
    int j = 0, i = 0;
    for (; i < stream_len && !(stream[i] >= MT_START0 && stream[i] < MT_END0); i++) {
        if (stream[i] == -1) j++;
    }
    if (i + 1 >= stream_len) return -1.0;
    int d = stream[i + 1];
    if (d < MT_DUR0 || d >= MT_NE) return -1.0;
    double start = gr_time(j, stream[i] - MT_START0);
    int n = j;
    for (int k = i + 2; k < stream_len; k++) {
        if (stream[k] >= MT_END0 && stream[k] < MT_DUR0) return start;
        if (stream[k] != -1) return -1.0;
        n++;
    }
    double end = start + (d - MT_DUR0) * MT_RES;
    for (int e = n; e < max_frames; e++) {
        int o = 0;
        if (gr_slot(end, e, &o)) return (stream_len + (e - n) + 1 <= 4 * max_frames) ? start : -1.0;
    }
    return -1.0;
}

bool mt_generate(const MtModel *m, const MtVoice *voice, const char *lang, const char *text,
                 uint64_t seed, _Atomic uint64_t *cancel_gen, uint64_t my_gen,
                 MtFrameCallback cb, void *user, MtGenStats *stats, char *err, size_t err_sz) {
    memset(stats, 0, sizeof(*stats));
    double t0 = now_ms();

    char iso[16];
    size_t li_s = 0;
    for (; lang && lang[li_s] && lang[li_s] != '-' && lang[li_s] != '_' && li_s < 15; li_s++) {
        char c = lang[li_s];
        if (c >= 'A' && c <= 'Z') c = (char)(c + 32);
        iso[li_s] = c;
    }
    iso[li_s] = '\0';
    int li = lang_index(m, iso);
    if (li < 0) { snprintf(err, err_sz, "unsupported language: %s", iso); return false; }

    char *norm = text_quote_map(text);
    size_t nt = 0;
    char **t_units = text_whitespace_units(norm, &nt);
    int n_speech = text_count_speech_units(t_units, nt);
    if (n_speech <= 0) {
        text_free_units(t_units, nt);
        free(norm);
        snprintf(err, err_sz, "text has no speakable words");
        return false;
    }

    size_t n_all = voice->n_units + nt;
    char **all_units = (char **)malloc(n_all * sizeof(char *));
    for (size_t i = 0; i < voice->n_units; i++) all_units[i] = voice->units[i];
    for (size_t i = 0; i < nt; i++) all_units[voice->n_units + i] = t_units[i];

    int32_t *tids = NULL;
    size_t n_tids = spm_encode_units(&m->spm, all_units, n_all, m->text_unit, &tids);
    free(all_units);

    int est_tok = text_estimate_qwen_tokens(norm);
    int mf = (int)ceil(3.0 * m->r50[li] * (double)est_tok) + 50;
    if (mf > m->max_frames_cap) mf = m->max_frames_cap;
    free(norm);
    text_free_units(t_units, nt);

    int X = m->xdim, Z = m->z_dim;
    bool use_v = (m->voice_cfg != 0.0);
    bool timed = false;
    for (int i = 0; i < voice->raw.stream_len; i++) if (voice->raw.stream[i] >= 0) timed = true;

    int e = -1;
    if (m->ref_gap && timed) {
        for (int i = 0; i < voice->raw.stream_len; i++) {
            if (voice->raw.stream[i] >= MT_END0 && voice->raw.stream[i] < MT_DUR0) e = i;
        }
    }
    int ref_end = (e >= 0) ? (e + 1) : voice->raw.stream_len;
    int head_n = 2 + (int)n_tids + 1;
    int cap = head_n + voice->raw.stream_len + 4 * mf + 16;

    KernelScratch sc;
    scratch_init(&sc);
    MtKvCache kv_c, kv_v;
    kv_init(&kv_c, m->n_sched, m->heads, m->d / m->heads, cap);
    if (use_v) kv_init(&kv_v, m->n_sched, m->heads, m->d / m->heads, cap);

    MtElem *head_elems = (MtElem *)malloc((size_t)(head_n + voice->raw.stream_len + 128) * sizeof(MtElem));
    head_elems[0] = (MtElem){m->lang0 + li, NULL};
    head_elems[1] = (MtElem){m->timestamps, NULL};
    for (size_t i = 0; i < n_tids; i++) head_elems[2 + i] = (MtElem){tids[i], NULL};
    head_elems[2 + n_tids] = (MtElem){-2, NULL}; /* BOS */
    free(tids);

    float zc[256], zv[256], zg[256], lg[MT_NE];
    /* Prefill shared prompt [lang, timestamps, text, BOS] once for both c and v. */
    branch_forward(m, &kv_c, head_elems, head_n, zv, &sc);
    if (use_v) kv_copy_prefix(&kv_v, &kv_c, head_n);

    int fi_c = 0, rn = 0;
    for (int i = 0; i < ref_end; i++) {
        int32_t tok = voice->raw.stream[i];
        if (tok == -1) head_elems[rn++] = (MtElem){-1, voice->x + (size_t)(fi_c++) * (size_t)X};
        else head_elems[rn++] = (MtElem){m->ev0 + tok, NULL};
    }
    branch_forward(m, &kv_c, head_elems, rn, zc, &sc);

    Mt64 g_eps, g_q;
    mt64_seed(&g_eps, seed);
    mt64_seed(&g_q, seed ^ 0x9E3779B97F4A7C15ull);

    double ref_until = 0.0;
    bool ref_done = false;
    int pause_n = 0;
    if (e >= 0) {
        for (int i = 0; i < Z; i++) zg[i] = use_v ? (zc[i] + (float)m->voice_cfg * (zc[i] - zv[i])) : zc[i];
        linear_f32_raw((const float *)m->ev_w->data, Z, MT_NE, (const float *)m->ev_b->data, zg, 1, lg);
        int nd = MT_DURMAX + 1;
        float dl[MT_DURMAX + 1], dq[MT_DURMAX + 1];
        uint8_t dall[MT_DURMAX + 1];
        float inv_et = 1.0f / (float)(m->event_temp > 1e-4 ? m->event_temp : 1e-4);
        for (int i = 0; i < nd; i++) { dl[i] = lg[MT_DUR0 + i] * inv_et; dall[i] = 1; }
        draw_q(&g_q, dq, nd);
        int rg = sample_gumbel(dl, dall, dq, nd);

        double end_s = fi_c * MT_F + (voice->raw.stream[e] - MT_END0) * MT_RES;
        double P = end_s + rg * MT_RES;
        int kept = (int)floor(P / MT_F + 1e-6);
        if (kept > voice->raw.frames) kept = voice->raw.frames;
        ref_until = nearbyint((P - kept * MT_F) / MT_RES) * MT_RES;
        ref_done = true;

        MtGrammar pg = {n_speech, 0, PH_PAUSE, 0.0, 0.0, 0.0, ref_until, false};
        uint8_t pal[MT_NE];
        int pn = 0, pc = 0;
        while ((pc = gr_allowed(&pg, pn, pal)) < 0 && pn + 1 < mf) pn++;
        if (pc >= MT_START0 && pc < MT_END0 && pn >= 2) pause_n = pn - 1;

        int mn = 0;
        head_elems[mn++] = (MtElem){m->ev0 + MT_DUR0 + rg, NULL};
        for (int i = fi_c; i < kept; i++) head_elems[mn++] = (MtElem){-1, voice->x + (size_t)i * (size_t)X};
        for (int i = 0; i < pause_n; i++) head_elems[mn++] = (MtElem){-1, PAUSE_STAND_IN};
        branch_forward(m, &kv_c, head_elems, mn, zc, &sc);
        if (use_v && pause_n > 0) {
            for (int i = 0; i < pause_n; i++) head_elems[i] = (MtElem){-1, PAUSE_STAND_IN};
            branch_forward(m, &kv_v, head_elems, pause_n, zv, &sc);
        }
    }
    stats->prefill_ms = now_ms() - t0;
    double t1 = now_ms();

    MtGrammar gram = {n_speech, 0, PH_FREE, 0.0, 0.0, 0.0, 0.0, false};
    if (ref_done) { gram.phase = PH_PAUSE; gram.until = ref_until; }

    int stream_cap = 4 * mf + 64;
    int32_t *stream = (int32_t *)malloc((size_t)stream_cap * sizeof(int32_t));
    int stream_len = 0, nfr = 0;
    float eps[256], x0[256], xf[256], y512[512], qv[MT_NE];
    uint8_t al[MT_NE];
    float sq = sqrtf((float)m->temp);
    float inv_et = 1.0f / (float)(m->event_temp > 1e-4 ? m->event_temp : 1e-4);

    for (int step = 0; step < pause_n; step++) {
        draw_eps(&g_eps, eps, X);
        draw_q(&g_q, qv, MT_NE);
        stream[stream_len++] = -1;
        nfr++;
    }

    for (;;) {
        if (cancel_gen && atomic_load_explicit(cancel_gen, memory_order_relaxed) != my_gen) {
            stats->cancelled = true;
            break;
        }
        for (int i = 0; i < Z; i++) zg[i] = use_v ? (zc[i] + (float)m->voice_cfg * (zc[i] - zv[i])) : zc[i];
        draw_eps(&g_eps, eps, X);
        for (int i = 0; i < X; i++) x0[i] = eps[i] * sq;
        linear_f32_raw((const float *)m->ev_w->data, Z, MT_NE, (const float *)m->ev_b->data, zg, 1, lg);
        if (m->event_temp != 1.0) {
            for (int i = 0; i < MT_NE; i++) lg[i] *= inv_et;
        }
        int c = gr_allowed(&gram, nfr, al);
        if (c < 0) {
            if (m->dur_floor && gram.phase == PH_STRESS && gram.done == 0) {
                for (int i = 0; i < m->dur_floor; i++) al[MT_DUR0 + i] = 0;
            }
            draw_q(&g_q, qv, MT_NE);
            c = sample_gumbel(lg, al, qv, MT_NE);
        }
        if (c == MT_EOS) { stats->eos = true; break; }

        MtElem el;
        if (c == MT_FRAME) {
            flow_head_run(m, zg, x0, xf, &sc);
            stream[stream_len++] = -1;
            nfr++;
            mt_y_of_x(m, xf, 1, y512);
            mt_post(m, y512, 1);
            if (cb && !cb(y512, nfr - 1, stream, stream_len, mf, user)) {
                stats->cancelled = true;
                break;
            }
            if (nfr >= mf || stream_len > 4 * mf) break;
            el = (MtElem){-1, xf};
        } else {
            stream[stream_len++] = c;
            gr_advance(&gram, c, nfr);
            if (cb && !cb(NULL, -1, stream, stream_len, mf, user)) {
                stats->cancelled = true;
                break;
            }
            if (stream_len > 4 * mf) break;
            el = (MtElem){m->ev0 + c, NULL};
        }
        if (use_v) {
            branch_forward_pair(m, &kv_c, &kv_v, &el, &el, zc, zv, &sc);
        } else {
            branch_forward(m, &kv_c, &el, 1, zc, &sc);
        }
    }

    stats->gen_ms = now_ms() - t1;
    stats->frames = nfr;
    stats->max_frames = mf;
    stats->stream = stream;
    stats->stream_len = stream_len;

    free(head_elems);
    kv_free(&kv_c);
    if (use_v) kv_free(&kv_v);
    scratch_free(&sc);
    return true;
}
