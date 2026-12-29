#include "minidec.h"

#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static const GgufTensor *md_req(const GgufFile *g, const char *name, char *err, size_t err_sz) {
    const GgufTensor *t = gguf_find_tensor(g, name);
    if (!t) snprintf(err, err_sz, "minidec missing tensor: %s", name);
    return t;
}

static bool load_conv(const GgufFile *g, const char *prefix, int dil, MdConv *c, char *err, size_t err_sz) {
    char wn[128], bn[128];
    snprintf(wn, sizeof(wn), "%s.weight", prefix);
    snprintf(bn, sizeof(bn), "%s.bias", prefix);
    const GgufTensor *wt = md_req(g, wn, err, err_sz);
    const GgufTensor *bt = md_req(g, bn, err, err_sz);
    if (!wt || !bt) return false;
    c->w = (const float *)wt->data;
    c->b = (const float *)bt->data;
    c->cin = (int)wt->dims[0];
    c->cout = (int)wt->dims[1];
    c->k = (int)wt->dims[2];
    c->dil = dil;
    return true;
}

static bool load_snake(const GgufFile *g, const char *prefix, MdSnake *s, char *err, size_t err_sz) {
    char an[128], in[128];
    snprintf(an, sizeof(an), "%s.alpha", prefix);
    snprintf(in, sizeof(in), "%s.inv", prefix);
    const GgufTensor *at = md_req(g, an, err, err_sz);
    const GgufTensor *it = md_req(g, in, err, err_sz);
    if (!at || !it) return false;
    s->alpha = (const float *)at->data;
    s->inv = (const float *)it->data;
    return true;
}

bool md_model_load(MdModel *m, const char *path, char *err, size_t err_sz) {
    memset(m, 0, sizeof(*m));
    if (!gguf_open(&m->gguf, path, err, err_sz)) return false;
    const GgufFile *g = &m->gguf;

    const char *arch = NULL;
    uint64_t alen = 0;
    if (!gguf_str(g, "general.architecture", &arch, &alen) || alen != 7 || memcmp(arch, "minidec", 7) != 0) {
        snprintf(err, err_sz, "not a minidec GGUF");
        md_model_free(m);
        return false;
    }

    uint32_t u = 0;
    gguf_u32(g, "minidec.d", &u); m->d = (int)u;
    gguf_u32(g, "minidec.dim", &u); m->dim = (int)u;
    gguf_u32(g, "minidec.layers", &u); m->n_layers = (int)u;
    gguf_u32(g, "minidec.heads", &u); m->heads = (int)u;
    gguf_u32(g, "minidec.ff", &u); m->ff = (int)u;
    gguf_u32(g, "minidec.window", &u); m->window = (int)u;
    gguf_u32(g, "minidec.samples_per_frame", &u); m->spf = (int)u;
    gguf_u32(g, "minidec.sample_rate", &u); m->sr = (int)u;

    int32_t *ratios = NULL, *widths = NULL, *extra = NULL;
    size_t nr = 0, nw = 0, ne = 0;
    if (!gguf_arr_i32(g, "minidec.ratios", &ratios, &nr) ||
        !gguf_arr_i32(g, "minidec.widths", &widths, &nw) ||
        !gguf_arr_i32(g, "minidec.extra_res", &extra, &ne) ||
        nr != nw || nr != ne) {
        free(ratios); free(widths); free(extra);
        snprintf(err, err_sz, "bad minidec stage metadata");
        md_model_free(m);
        return false;
    }
    m->n_stages = (int)nr;
    uint32_t c0 = 512;
    gguf_u32(g, "minidec.c0", &c0);

    const GgufTensor *t;
    if (!(t = md_req(g, "latent.winv", err, err_sz))) goto fail; m->winv = (const float *)t->data;
    if (!(t = md_req(g, "latent.w_rvq", err, err_sz))) goto fail; m->w_rvq = (const float *)t->data;
    if (!(t = md_req(g, "norm.mean", err, err_sz))) goto fail; m->nmean = (const float *)t->data;
    if (!(t = md_req(g, "norm.std", err, err_sz))) goto fail; m->nstd = (const float *)t->data;
    if (!(m->inp_w = md_req(g, "inp.weight", err, err_sz))) goto fail;
    if (!(t = md_req(g, "inp.bias", err, err_sz))) goto fail; m->inp_b = (const float *)t->data;
    if (!(t = md_req(g, "up.weight", err, err_sz))) goto fail; m->up_w = (const float *)t->data;
    if (!(t = md_req(g, "up.bias", err, err_sz))) goto fail; m->up_b = (const float *)t->data;
    if (!(t = md_req(g, "tf.norm", err, err_sz))) goto fail; m->tf_norm = (const float *)t->data;

    m->layers = (MdLayer *)calloc((size_t)m->n_layers, sizeof(MdLayer));
    for (int l = 0; l < m->n_layers; l++) {
        char buf[64];
        MdLayer *L = &m->layers[l];
        snprintf(buf, sizeof(buf), "tf.%d.n1", l); if (!(t = md_req(g, buf, err, err_sz))) goto fail; L->n1 = (const float *)t->data;
        snprintf(buf, sizeof(buf), "tf.%d.n2", l); if (!(t = md_req(g, buf, err, err_sz))) goto fail; L->n2 = (const float *)t->data;
        snprintf(buf, sizeof(buf), "tf.%d.ls1", l); if (!(t = md_req(g, buf, err, err_sz))) goto fail; L->ls1 = (const float *)t->data;
        snprintf(buf, sizeof(buf), "tf.%d.ls2", l); if (!(t = md_req(g, buf, err, err_sz))) goto fail; L->ls2 = (const float *)t->data;
        snprintf(buf, sizeof(buf), "tf.%d.qkv", l); if (!(L->qkv = md_req(g, buf, err, err_sz))) goto fail;
        snprintf(buf, sizeof(buf), "tf.%d.o", l); if (!(L->o = md_req(g, buf, err, err_sz))) goto fail;
        snprintf(buf, sizeof(buf), "tf.%d.w1g", l); if (!(L->w1g = md_req(g, buf, err, err_sz))) goto fail;
        snprintf(buf, sizeof(buf), "tf.%d.w1u", l); if (!(L->w1u = md_req(g, buf, err, err_sz))) goto fail;
        snprintf(buf, sizeof(buf), "tf.%d.w2", l); if (!(L->w2 = md_req(g, buf, err, err_sz))) goto fail;
    }

    if (!load_conv(g, "conv0", 1, &m->conv0, err, err_sz)) goto fail;
    int cin = (int)c0;
    int n_hists = 1;
    m->stages = (MdStage *)calloc((size_t)m->n_stages, sizeof(MdStage));
    for (int s = 0; s < m->n_stages; s++) {
        MdStage *S = &m->stages[s];
        char p[64];
        snprintf(p, sizeof(p), "st%d.act", s);
        if (!load_snake(g, p, &S->act, err, err_sz)) goto fail;
        snprintf(p, sizeof(p), "st%d.up.weight", s);
        if (!(t = md_req(g, p, err, err_sz))) goto fail;
        S->w = (const float *)t->data;
        snprintf(p, sizeof(p), "st%d.up.bias", s);
        if (!(t = md_req(g, p, err, err_sz))) goto fail;
        S->b = (const float *)t->data;
        S->r = ratios[s];
        S->cin = cin;
        S->cout = widths[s];
        S->n_res = 1 + extra[s];
        S->res = (MdRes *)calloc((size_t)S->n_res, sizeof(MdRes));
        int dil = 1;
        for (int r = 0; r < S->n_res; r++, dil *= 3) {
            MdRes *R = &S->res[r];
            snprintf(p, sizeof(p), "st%d.res%d.a1", s, r); if (!load_snake(g, p, &R->a1, err, err_sz)) goto fail;
            snprintf(p, sizeof(p), "st%d.res%d.conv1", s, r); if (!load_conv(g, p, dil, &R->c1, err, err_sz)) goto fail;
            snprintf(p, sizeof(p), "st%d.res%d.a2", s, r); if (!load_snake(g, p, &R->a2, err, err_sz)) goto fail;
            snprintf(p, sizeof(p), "st%d.res%d.conv2.weight", s, r); if (!(t = md_req(g, p, err, err_sz))) goto fail; R->w2 = (const float *)t->data;
            snprintf(p, sizeof(p), "st%d.res%d.conv2.bias", s, r); if (!(t = md_req(g, p, err, err_sz))) goto fail; R->b2 = (const float *)t->data;
            n_hists++;
        }
        cin = widths[s];
    }
    if (!load_snake(g, "out.act", &m->out_act, err, err_sz)) goto fail;
    if (!load_conv(g, "out.conv", 1, &m->out, err, err_sz)) goto fail;
    m->n_hists = n_hists + 1;

    double D = (double)(m->conv0.k - 1) * m->conv0.dil;
    for (int s = 0; s < m->n_stages; s++) {
        D = (D + 1.0) * m->stages[s].r;
        for (int r = 0; r < m->stages[s].n_res; r++) {
            D += (double)(m->stages[s].res[r].c1.k - 1) * m->stages[s].res[r].c1.dil;
        }
    }
    D += (double)(m->out.k - 1) * m->out.dil;
    m->warm_frames = (int)ceil(2.0 * (D / (double)m->spf + 1.0));

    rope_init(&m->rope, m->dim / m->heads, 1024, 10000.0f);
    free(ratios); free(widths); free(extra);
    return true;

fail:
    free(ratios); free(widths); free(extra);
    md_model_free(m);
    return false;
}

void md_model_free(MdModel *m) {
    if (!m) return;
    rope_free(&m->rope);
    free(m->layers);
    if (m->stages) {
        for (int s = 0; s < m->n_stages; s++) free(m->stages[s].res);
        free(m->stages);
    }
    gguf_close(&m->gguf);
    memset(m, 0, sizeof(*m));
}

static size_t hist_elems(const MdConv *c) {
    return (size_t)(c->k - 1) * (size_t)c->dil * (size_t)c->cin;
}

void md_state_init(const MdModel *m, MdState *st) {
    memset(st, 0, sizeof(*st));
    st->up_tail = (float *)calloc((size_t)(2 * m->dim), sizeof(float));
    st->k = (float **)calloc((size_t)m->n_layers, sizeof(float *));
    st->v = (float **)calloc((size_t)m->n_layers, sizeof(float *));
    for (int l = 0; l < m->n_layers; l++) {
        st->k[l] = (float *)calloc((size_t)m->window * (size_t)m->dim, sizeof(float));
        st->v[l] = (float *)calloc((size_t)m->window * (size_t)m->dim, sizeof(float));
    }
    st->hist = (float **)calloc((size_t)m->n_hists, sizeof(float *));
    st->tail = (float **)calloc((size_t)m->n_stages, sizeof(float *));
    int hi = 0;
    st->hist[hi++] = (float *)calloc(hist_elems(&m->conv0), sizeof(float));
    for (int s = 0; s < m->n_stages; s++) {
        st->tail[s] = (float *)calloc((size_t)m->stages[s].r * (size_t)m->stages[s].cout, sizeof(float));
        for (int r = 0; r < m->stages[s].n_res; r++) {
            st->hist[hi++] = (float *)calloc(hist_elems(&m->stages[s].res[r].c1), sizeof(float));
        }
    }
    st->hist[hi++] = (float *)calloc(hist_elems(&m->out), sizeof(float));
    scratch_init(&st->sc);
}

void md_state_reset(const MdModel *m, MdState *st) {
    st->pos = 0;
    st->n_kv = 0;
    memset(st->up_tail, 0, (size_t)(2 * m->dim) * sizeof(float));
    for (int l = 0; l < m->n_layers; l++) {
        memset(st->k[l], 0, (size_t)m->window * (size_t)m->dim * sizeof(float));
        memset(st->v[l], 0, (size_t)m->window * (size_t)m->dim * sizeof(float));
    }
    int hi = 0;
    memset(st->hist[hi++], 0, hist_elems(&m->conv0) * sizeof(float));
    for (int s = 0; s < m->n_stages; s++) {
        memset(st->tail[s], 0, (size_t)m->stages[s].r * (size_t)m->stages[s].cout * sizeof(float));
        for (int r = 0; r < m->stages[s].n_res; r++) {
            memset(st->hist[hi++], 0, hist_elems(&m->stages[s].res[r].c1) * sizeof(float));
        }
    }
    memset(st->hist[hi++], 0, hist_elems(&m->out) * sizeof(float));
}

void md_state_copy(const MdModel *m, MdState *dst, const MdState *src) {
    dst->pos = src->pos;
    dst->n_kv = src->n_kv;
    memcpy(dst->up_tail, src->up_tail, (size_t)(2 * m->dim) * sizeof(float));
    for (int l = 0; l < m->n_layers; l++) {
        size_t sz = (size_t)m->window * (size_t)m->dim * sizeof(float);
        memcpy(dst->k[l], src->k[l], sz);
        memcpy(dst->v[l], src->v[l], sz);
    }
    int hi = 0;
    memcpy(dst->hist[hi], src->hist[hi], hist_elems(&m->conv0) * sizeof(float)); hi++;
    for (int s = 0; s < m->n_stages; s++) {
        memcpy(dst->tail[s], src->tail[s], (size_t)m->stages[s].r * (size_t)m->stages[s].cout * sizeof(float));
        for (int r = 0; r < m->stages[s].n_res; r++) {
            memcpy(dst->hist[hi], src->hist[hi], hist_elems(&m->stages[s].res[r].c1) * sizeof(float)); hi++;
        }
    }
    memcpy(dst->hist[hi], src->hist[hi], hist_elems(&m->out) * sizeof(float));
}

void md_state_free(const MdModel *m, MdState *st) {
    if (!st) return;
    free(st->up_tail);
    if (st->k) { for (int l = 0; l < m->n_layers; l++) free(st->k[l]); free(st->k); }
    if (st->v) { for (int l = 0; l < m->n_layers; l++) free(st->v[l]); free(st->v); }
    if (st->hist) { for (int i = 0; i < m->n_hists; i++) free(st->hist[i]); free(st->hist); }
    if (st->tail) { for (int s = 0; s < m->n_stages; s++) free(st->tail[s]); free(st->tail); }
    if (st->ws_buf && st->ws_bytes > 0) munmap(st->ws_buf, st->ws_bytes);
    scratch_free(&st->sc);
    memset(st, 0, sizeof(*st));
}

static float *md_ensure_ws(MdState *st, size_t floats) {
    size_t bytes = floats * sizeof(float);
    if (st->ws_bytes < bytes) {
        if (st->ws_buf && st->ws_bytes > 0) munmap(st->ws_buf, st->ws_bytes);
        void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        st->ws_buf = (p == MAP_FAILED) ? NULL : (float *)p;
        st->ws_bytes = st->ws_buf ? bytes : 0;
    }
    return st->ws_buf;
}

static void latent_in(const MdModel *m, const float *y, int n, float *in) {
    float *z = (float *)malloc((size_t)n * 512 * sizeof(float));
    linear_f32_raw(m->winv, 512, 512, NULL, y, n, z);
    linear_f32_raw(m->w_rvq, 512, m->d, NULL, z, n, in);
    for (int r = 0; r < n; r++) {
        float *row = in + (size_t)r * (size_t)m->d;
        for (int c = 0; c < m->d; c++) row[c] = (row[c] - m->nmean[c]) / m->nstd[c];
    }
    free(z);
}

static void run_transformer(const MdModel *m, MdState *st, const float *in, int n, float *x_out,
                            KernelScratch *sc) {
    int dim = m->dim, T2 = 2 * n, H = m->heads, dh = dim / H, ff = m->ff, win = m->window;
    float *x0 = (float *)malloc((size_t)n * (size_t)dim * sizeof(float));
    linear_forward_st(m->inp_w, m->inp_b, in, n, x0, sc);

    /* Up 2x overlap-add: Z[t, p, c] = x0[t, c] * up_w[p * dim + c] */
    float *x = (float *)malloc((size_t)T2 * (size_t)dim * sizeof(float));
    for (int t = 0; t < n; t++) {
        const float *xt = x0 + (size_t)t * (size_t)dim;
        for (int i = 0; i < 2; i++) {
            float *out_row = x + (size_t)(t * 2 + i) * (size_t)dim;
            const float *wf = m->up_w + (size_t)i * (size_t)dim;
            for (int c = 0; c < dim; c++) {
                float p = (t > 0) ? (x0[(size_t)(t - 1) * (size_t)dim + c] * m->up_w[(size_t)(2 + i) * (size_t)dim + c])
                                  : st->up_tail[(size_t)i * (size_t)dim + c];
                out_row[c] = xt[c] * wf[c] + p + m->up_b[c];
            }
        }
    }
    for (int i = 0; i < 2; i++) {
        const float *last = x0 + (size_t)(n - 1) * (size_t)dim;
        const float *wp = m->up_w + (size_t)(2 + i) * (size_t)dim;
        float *tl = st->up_tail + (size_t)i * (size_t)dim;
        for (int c = 0; c < dim; c++) tl[c] = last[c] * wp[c];
    }
    free(x0);

    int32_t *pos = (int32_t *)malloc((size_t)T2 * sizeof(int32_t));
    for (int i = 0; i < T2; i++) pos[i] = st->pos + i;

    int prev_kv = st->n_kv;
    int total_kv = prev_kv + T2;
    float *h = (float *)malloc((size_t)T2 * (size_t)dim * sizeof(float));
    float *qkv = (float *)malloc((size_t)T2 * (size_t)(3 * dim) * sizeof(float));
    float *K_all = (float *)malloc((size_t)total_kv * (size_t)dim * sizeof(float));
    float *V_all = (float *)malloc((size_t)total_kv * (size_t)dim * sizeof(float));
    float *att = (float *)malloc((size_t)T2 * (size_t)dim * sizeof(float));
    float *proj = (float *)malloc((size_t)T2 * (size_t)dim * sizeof(float));
    float *g1 = (float *)malloc((size_t)T2 * (size_t)ff * sizeof(float));
    float *u1 = (float *)malloc((size_t)T2 * (size_t)ff * sizeof(float));

    for (int l = 0; l < m->n_layers; l++) {
        const MdLayer *L = &m->layers[l];
        rmsnorm_f32(x, L->n1, T2, dim, 1e-6f, h);
        linear_forward_st(L->qkv, NULL, h, T2, qkv, sc);
        rope_apply_strided(qkv, 3 * dim, T2, H, dh, pos, &m->rope);
        rope_apply_strided(qkv + dim, 3 * dim, T2, H, dh, pos, &m->rope);

        if (prev_kv > 0) {
            memcpy(K_all, st->k[l], (size_t)prev_kv * (size_t)dim * sizeof(float));
            memcpy(V_all, st->v[l], (size_t)prev_kv * (size_t)dim * sizeof(float));
        }
        for (int t = 0; t < T2; t++) {
            memcpy(K_all + (size_t)(prev_kv + t) * (size_t)dim, qkv + (size_t)t * (size_t)(3 * dim) + dim, (size_t)dim * sizeof(float));
            memcpy(V_all + (size_t)(prev_kv + t) * (size_t)dim, qkv + (size_t)t * (size_t)(3 * dim) + 2 * dim, (size_t)dim * sizeof(float));
        }

        attend_f32_window(K_all, V_all, total_kv, qkv, 3 * dim, T2, prev_kv, H, dh, win, att);

        int keep = total_kv < (win - 1) ? total_kv : (win - 1);
        memcpy(st->k[l], K_all + (size_t)(total_kv - keep) * (size_t)dim, (size_t)keep * (size_t)dim * sizeof(float));
        memcpy(st->v[l], V_all + (size_t)(total_kv - keep) * (size_t)dim, (size_t)keep * (size_t)dim * sizeof(float));

        linear_forward_st(L->o, NULL, att, T2, proj, sc);
        for (int t = 0; t < T2; t++) {
            float *xr = x + (size_t)t * (size_t)dim;
            const float *pr = proj + (size_t)t * (size_t)dim;
            for (int c = 0; c < dim; c++) xr[c] += pr[c] * L->ls1[c];
        }

        rmsnorm_f32(x, L->n2, T2, dim, 1e-6f, h);
        linear_forward_st(L->w1g, NULL, h, T2, g1, sc);
        linear_forward_st(L->w1u, NULL, h, T2, u1, sc);
        silu_inplace(g1, (size_t)T2 * (size_t)ff);
        vDSP_vmul(g1, 1, u1, 1, g1, 1, (vDSP_Length)((size_t)T2 * (size_t)ff));
        linear_forward_st(L->w2, NULL, g1, T2, proj, sc);
        for (int t = 0; t < T2; t++) {
            float *xr = x + (size_t)t * (size_t)dim;
            const float *pr = proj + (size_t)t * (size_t)dim;
            for (int c = 0; c < dim; c++) xr[c] += pr[c] * L->ls2[c];
        }
    }

    rmsnorm_f32(x, m->tf_norm, T2, dim, 1e-6f, x_out);
    st->n_kv = total_kv < (win - 1) ? total_kv : (win - 1);
    st->pos += T2;

    free(x); free(pos); free(h); free(qkv); free(K_all); free(V_all); free(att); free(proj); free(g1); free(u1);
}

static void run_seanet(const MdModel *m, MdState *st, const float *x_in, int n, float *audio_out) {
    int T = 2 * n;
    int hi = 0;

    /* Determine max workspace needed across stages */
    int max_t = T;
    int max_buf = T * m->dim;
    int max_z = 0;
    int max_e = 0;
    {
        int cur_t = T;
        int e0 = (cur_t + (m->conv0.k - 1) * m->conv0.dil) * m->conv0.cin;
        if (e0 > max_e) max_e = e0;
        for (int s = 0; s < m->n_stages; s++) {
            const MdStage *S = &m->stages[s];
            int z = cur_t * 2 * S->r * S->cout;
            if (z > max_z) max_z = z;
            cur_t *= S->r;
            if (cur_t * S->cout > max_buf) max_buf = cur_t * S->cout;
            for (int r = 0; r < S->n_res; r++) {
                int er = (cur_t + (S->res[r].c1.k - 1) * S->res[r].c1.dil) * S->res[r].c1.cin;
                if (er > max_e) max_e = er;
            }
            if (cur_t > max_t) max_t = cur_t;
        }
        int eo = (cur_t + (m->out.k - 1) * m->out.dil) * m->out.cin;
        if (eo > max_e) max_e = eo;
    }

    size_t total_ws = (size_t)max_buf * 4 + (size_t)max_z + (size_t)max_e;
    float *ws = md_ensure_ws(st, total_ws);
    float *buf_a = ws;
    float *buf_b = buf_a + max_buf;
    float *res_a = buf_b + max_buf;
    float *res_b = res_a + max_buf;
    float *scr_z = res_b + max_buf;
    float *scr_e = scr_z + max_z;

    conv1d_causal_f32(m->conv0.w, m->conv0.cin, m->conv0.cout, m->conv0.k, m->conv0.dil,
                      m->conv0.b, x_in, T, st->hist[hi++], buf_a, scr_e);

    float *cur = buf_a, *nxt = buf_b;
    for (int s = 0; s < m->n_stages; s++) {
        const MdStage *S = &m->stages[s];
        snake_forward(cur, S->act.alpha, S->act.inv, T, S->cin, nxt);
        tconv1d_overlap_f32(S->w, S->cin, S->cout, S->r, S->b, nxt, T, st->tail[s], cur, scr_z);
        T *= S->r;

        for (int r = 0; r < S->n_res; r++) {
            const MdRes *R = &S->res[r];
            snake_forward(cur, R->a1.alpha, R->a1.inv, T, R->c1.cin, res_a);
            conv1d_causal_f32(R->c1.w, R->c1.cin, R->c1.cout, R->c1.k, R->c1.dil,
                              R->c1.b, res_a, T, st->hist[hi++], res_b, scr_e);
            snake_forward(res_b, R->a2.alpha, R->a2.inv, T, R->c1.cout, res_a);
            linear_f32_raw_add(R->w2, R->c1.cout, S->cout, R->b2, res_a, T, cur);
        }
    }

    snake_forward(cur, m->out_act.alpha, m->out_act.inv, T, m->out.cin, nxt);
    conv1d_causal_f32(m->out.w, m->out.cin, m->out.cout, m->out.k, m->out.dil,
                      m->out.b, nxt, T, st->hist[hi++], audio_out, scr_e);
    tanh_clamp_inplace(audio_out, (size_t)T);
}

void md_warm_up(const MdModel *m, MdState *st, const float *y_ref, int n_ref) {
    if (n_ref <= 0) return;
    md_state_reset(m, st);
    float *in = (float *)malloc((size_t)n_ref * (size_t)m->d * sizeof(float));
    float *x = (float *)malloc((size_t)(2 * n_ref) * (size_t)m->dim * sizeof(float));
    latent_in(m, y_ref, n_ref, in);
    run_transformer(m, st, in, n_ref, x, &st->sc);
    int first = n_ref > m->warm_frames ? (n_ref - m->warm_frames) : 0;
    int k = n_ref - first;
    float *audio = (float *)malloc((size_t)k * (size_t)m->spf * sizeof(float));
    run_seanet(m, st, x + (size_t)(2 * first) * (size_t)m->dim, k, audio);
    free(audio); free(x); free(in);
}

void md_decode(const MdModel *m, MdState *st, const float *y, int n, float *audio_out) {
    if (n <= 0) return;
    float in_stack[4 * 512], x_stack[8 * 512];
    float *in = (n <= 4) ? in_stack : (float *)malloc((size_t)n * (size_t)m->d * sizeof(float));
    float *x = (n <= 4) ? x_stack : (float *)malloc((size_t)(2 * n) * (size_t)m->dim * sizeof(float));
    latent_in(m, y, n, in);
    run_transformer(m, st, in, n, x, &st->sc);
    run_seanet(m, st, x, n, audio_out);
    if (x != x_stack) free(x);
    if (in != in_stack) free(in);
}
