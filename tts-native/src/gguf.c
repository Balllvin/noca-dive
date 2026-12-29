#include "gguf.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static void set_err(char *err, size_t err_sz, const char *msg) {
    if (err && err_sz > 0) snprintf(err, err_sz, "%s", msg);
}

static bool read_bytes(const uint8_t *base, size_t size, size_t *pos, void *dst, size_t n) {
    if (n > size || *pos > size - n) return false;
    if (dst && n > 0) memcpy(dst, base + *pos, n);
    *pos += n;
    return true;
}

static bool read_u32(const uint8_t *base, size_t size, size_t *pos, uint32_t *out) {
    return read_bytes(base, size, pos, out, 4);
}

static bool read_u64(const uint8_t *base, size_t size, size_t *pos, uint64_t *out) {
    return read_bytes(base, size, pos, out, 8);
}

static bool read_str_dup(const uint8_t *base, size_t size, size_t *pos, char **out) {
    uint64_t len = 0;
    if (!read_u64(base, size, pos, &len)) return false;
    if (len > size || *pos > size - len) return false;
    char *s = (char *)malloc((size_t)len + 1);
    if (!s) return false;
    if (len > 0) memcpy(s, base + *pos, (size_t)len);
    s[len] = '\0';
    *pos += (size_t)len;
    *out = s;
    return true;
}

static size_t scalar_size(uint32_t t) {
    switch (t) {
        case GGUF_TYPE_U8:
        case GGUF_TYPE_I8:
        case GGUF_TYPE_BOOL: return 1;
        case GGUF_TYPE_U16:
        case GGUF_TYPE_I16:  return 2;
        case GGUF_TYPE_U32:
        case GGUF_TYPE_I32:
        case GGUF_TYPE_F32:  return 4;
        case GGUF_TYPE_U64:
        case GGUF_TYPE_I64:
        case GGUF_TYPE_F64:  return 8;
        default: return 0;
    }
}

static bool skip_val(const uint8_t *base, size_t size, size_t *pos, uint32_t t) {
    size_t sz = scalar_size(t);
    if (sz > 0) return read_bytes(base, size, pos, NULL, sz);
    if (t == GGUF_TYPE_STR) {
        uint64_t len = 0;
        if (!read_u64(base, size, pos, &len)) return false;
        return read_bytes(base, size, pos, NULL, (size_t)len);
    }
    if (t == GGUF_TYPE_ARR) {
        uint32_t et = 0;
        uint64_t n = 0;
        if (!read_u32(base, size, pos, &et) || !read_u64(base, size, pos, &n)) return false;
        size_t esz = scalar_size(et);
        if (esz > 0) {
            if (n > (size - *pos) / esz) return false;
            *pos += (size_t)(n * esz);
            return true;
        }
        for (uint64_t i = 0; i < n; i++) {
            if (!skip_val(base, size, pos, et)) return false;
        }
        return true;
    }
    return false;
}

static size_t tensor_nbytes(const GgufTensor *t) {
    uint64_t elems = 1;
    for (uint32_t i = 0; i < t->ndims; i++) elems *= t->dims[i];
    switch (t->qtype) {
        case MT_TENSOR_F32:  return (size_t)elems * 4;
        case MT_TENSOR_F16:  return (size_t)elems * 2;
        case MT_TENSOR_Q8_0: return (size_t)((elems / 32) * 34);
        default: return 0;
    }
}

static int cmp_kv(const void *a, const void *b) {
    return strcmp(((const GgufKv *)a)->key, ((const GgufKv *)b)->key);
}

static int cmp_tensor(const void *a, const void *b) {
    return strcmp(((const GgufTensor *)a)->name, ((const GgufTensor *)b)->name);
}

bool gguf_open(GgufFile *g, const char *path, char *err, size_t err_sz) {
    memset(g, 0, sizeof(*g));
    g->alignment = 32;

    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        snprintf(err, err_sz, "open %s failed: %s", path, strerror(errno));
        return false;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 24) {
        close(fd);
        set_err(err, err_sz, "invalid or tiny GGUF file");
        return false;
    }
    size_t map_size = (size_t)st.st_size;
    void *mapped = mmap(NULL, map_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) {
        snprintf(err, err_sz, "mmap %s failed: %s", path, strerror(errno));
        return false;
    }
    g->map = (uint8_t *)mapped;
    g->map_size = map_size;

    size_t pos = 0;
    uint8_t magic[4];
    uint32_t ver = 0;
    uint64_t n_tensors = 0, n_kvs = 0;
    if (!read_bytes(g->map, map_size, &pos, magic, 4) ||
        memcmp(magic, "GGUF", 4) != 0 ||
        !read_u32(g->map, map_size, &pos, &ver) || ver < 2 || ver > 3 ||
        !read_u64(g->map, map_size, &pos, &n_tensors) ||
        !read_u64(g->map, map_size, &pos, &n_kvs)) {
        gguf_close(g);
        set_err(err, err_sz, "bad GGUF header");
        return false;
    }

    g->kvs = (GgufKv *)calloc((size_t)n_kvs, sizeof(GgufKv));
    g->tensors = (GgufTensor *)calloc((size_t)n_tensors, sizeof(GgufTensor));
    if ((n_kvs && !g->kvs) || (n_tensors && !g->tensors)) {
        gguf_close(g);
        set_err(err, err_sz, "out of memory parsing GGUF");
        return false;
    }

    for (uint64_t i = 0; i < n_kvs; i++) {
        GgufKv *kv = &g->kvs[i];
        if (!read_str_dup(g->map, map_size, &pos, &kv->key) ||
            !read_u32(g->map, map_size, &pos, &kv->type)) {
            gguf_close(g);
            set_err(err, err_sz, "truncated GGUF KV");
            return false;
        }
        g->n_kvs = (size_t)i + 1;
        kv->val_ptr = g->map + pos;
        if (kv->type == GGUF_TYPE_ARR) {
            size_t tmp = pos;
            if (!read_u32(g->map, map_size, &tmp, &kv->elem_type) ||
                !read_u64(g->map, map_size, &tmp, &kv->arr_len)) {
                gguf_close(g);
                set_err(err, err_sz, "bad GGUF array KV");
                return false;
            }
            kv->val_ptr = g->map + tmp;
        }
        if (!skip_val(g->map, map_size, &pos, kv->type)) {
            gguf_close(g);
            set_err(err, err_sz, "truncated GGUF KV value");
            return false;
        }
        if (strcmp(kv->key, "general.alignment") == 0 && kv->type == GGUF_TYPE_U32) {
            uint32_t a = 32;
            memcpy(&a, kv->val_ptr, 4);
            if (a >= 1 && (a & (a - 1)) == 0) g->alignment = a;
        }
    }

    for (uint64_t i = 0; i < n_tensors; i++) {
        GgufTensor *t = &g->tensors[i];
        if (!read_str_dup(g->map, map_size, &pos, &t->name) ||
            !read_u32(g->map, map_size, &pos, &t->ndims) || t->ndims > 4) {
            gguf_close(g);
            set_err(err, err_sz, "bad GGUF tensor header");
            return false;
        }
        g->n_tensors = (size_t)i + 1;
        for (uint32_t d = 0; d < t->ndims; d++) {
            if (!read_u64(g->map, map_size, &pos, &t->dims[d])) {
                gguf_close(g);
                set_err(err, err_sz, "truncated GGUF tensor dims");
                return false;
            }
        }
        if (!read_u32(g->map, map_size, &pos, &t->qtype) ||
            !read_u64(g->map, map_size, &pos, &t->offset)) {
            gguf_close(g);
            set_err(err, err_sz, "truncated GGUF tensor meta");
            return false;
        }
    }

    size_t align = g->alignment;
    g->data_offset = (pos + align - 1) & ~(align - 1);
    for (size_t i = 0; i < g->n_tensors; i++) {
        GgufTensor *t = &g->tensors[i];
        t->nbytes = tensor_nbytes(t);
        if (t->nbytes == 0 || g->data_offset + t->offset > map_size ||
            t->nbytes > map_size - (g->data_offset + t->offset)) {
            gguf_close(g);
            set_err(err, err_sz, "GGUF tensor out of bounds or unsupported quant");
            return false;
        }
        t->data = g->map + g->data_offset + t->offset;
    }

    qsort(g->kvs, g->n_kvs, sizeof(GgufKv), cmp_kv);
    qsort(g->tensors, g->n_tensors, sizeof(GgufTensor), cmp_tensor);
    return true;
}

void gguf_close(GgufFile *g) {
    if (!g) return;
    for (size_t i = 0; i < g->n_kvs; i++) free(g->kvs[i].key);
    free(g->kvs);
    for (size_t i = 0; i < g->n_tensors; i++) free(g->tensors[i].name);
    free(g->tensors);
    if (g->map && g->map_size > 0) munmap(g->map, g->map_size);
    memset(g, 0, sizeof(*g));
}

const GgufKv *gguf_find_kv(const GgufFile *g, const char *key) {
    GgufKv needle = { .key = (char *)key };
    return (const GgufKv *)bsearch(&needle, g->kvs, g->n_kvs, sizeof(GgufKv), cmp_kv);
}

const GgufTensor *gguf_find_tensor(const GgufFile *g, const char *name) {
    GgufTensor needle = { .name = (char *)name };
    return (const GgufTensor *)bsearch(&needle, g->tensors, g->n_tensors, sizeof(GgufTensor), cmp_tensor);
}

bool gguf_u32(const GgufFile *g, const char *key, uint32_t *out) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_U32) return false;
    memcpy(out, kv->val_ptr, 4);
    return true;
}

bool gguf_f32(const GgufFile *g, const char *key, float *out) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_F32) return false;
    memcpy(out, kv->val_ptr, 4);
    return true;
}

bool gguf_f64(const GgufFile *g, const char *key, double *out) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_F64) return false;
    memcpy(out, kv->val_ptr, 8);
    return true;
}

bool gguf_bool(const GgufFile *g, const char *key, bool *out) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_BOOL) return false;
    *out = (*kv->val_ptr != 0);
    return true;
}

bool gguf_str(const GgufFile *g, const char *key, const char **ptr, uint64_t *len) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_STR) return false;
    memcpy(len, kv->val_ptr, 8);
    *ptr = (const char *)(kv->val_ptr + 8);
    return true;
}

bool gguf_arr_f64(const GgufFile *g, const char *key, double **out, size_t *len) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_ARR || kv->elem_type != GGUF_TYPE_F64) return false;
    size_t n = (size_t)kv->arr_len;
    double *arr = (double *)malloc(n * sizeof(double));
    if (n && !arr) return false;
    if (n) memcpy(arr, kv->val_ptr, n * sizeof(double));
    *out = arr;
    *len = n;
    return true;
}

bool gguf_arr_f32(const GgufFile *g, const char *key, float **out, size_t *len) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_ARR || kv->elem_type != GGUF_TYPE_F32) return false;
    size_t n = (size_t)kv->arr_len;
    float *arr = (float *)malloc(n * sizeof(float));
    if (n && !arr) return false;
    if (n) memcpy(arr, kv->val_ptr, n * sizeof(float));
    *out = arr;
    *len = n;
    return true;
}

bool gguf_arr_i32(const GgufFile *g, const char *key, int32_t **out, size_t *len) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_ARR || kv->elem_type != GGUF_TYPE_I32) return false;
    size_t n = (size_t)kv->arr_len;
    int32_t *arr = (int32_t *)malloc(n * sizeof(int32_t));
    if (n && !arr) return false;
    if (n) memcpy(arr, kv->val_ptr, n * sizeof(int32_t));
    *out = arr;
    *len = n;
    return true;
}

bool gguf_arr_str(const GgufFile *g, const char *key, char ***out, size_t *len) {
    const GgufKv *kv = gguf_find_kv(g, key);
    if (!kv || kv->type != GGUF_TYPE_ARR || kv->elem_type != GGUF_TYPE_STR) return false;
    size_t n = (size_t)kv->arr_len;
    char **arr = (char **)calloc(n, sizeof(char *));
    if (n && !arr) return false;
    const uint8_t *p = kv->val_ptr;
    const uint8_t *end = g->map + g->map_size;
    for (size_t i = 0; i < n; i++) {
        uint64_t sl = 0;
        if (p + 8 > end) { gguf_free_str_arr(arr, i); return false; }
        memcpy(&sl, p, 8);
        p += 8;
        if (sl > (uint64_t)(end - p)) { gguf_free_str_arr(arr, i); return false; }
        arr[i] = (char *)malloc((size_t)sl + 1);
        if (!arr[i]) { gguf_free_str_arr(arr, i); return false; }
        if (sl) memcpy(arr[i], p, (size_t)sl);
        arr[i][sl] = '\0';
        p += sl;
    }
    *out = arr;
    *len = n;
    return true;
}

void gguf_free_str_arr(char **arr, size_t len) {
    if (!arr) return;
    for (size_t i = 0; i < len; i++) free(arr[i]);
    free(arr);
}

bool mtv_load(const char *path, MtvVoice *v, char *err, size_t err_sz) {
    memset(v, 0, sizeof(*v));
    FILE *f = fopen(path, "rb");
    if (!f) {
        snprintf(err, err_sz, "open voice %s failed: %s", path, strerror(errno));
        return false;
    }
    char magic[4];
    uint32_t P = 0, dim = 0, S = 0;
    if (fread(magic, 1, 4, f) != 4 || memcmp(magic, "MTV1", 4) != 0 ||
        fread(&P, 4, 1, f) != 1 || fread(&dim, 4, 1, f) != 1 || fread(&S, 4, 1, f) != 1 ||
        dim != 512) {
        fclose(f);
        set_err(err, err_sz, "invalid MTV1 voice header");
        return false;
    }
    size_t y_count = (size_t)P * dim;
    v->y = (float *)malloc(y_count * sizeof(float));
    v->stream = (int32_t *)malloc((size_t)S * sizeof(int32_t));
    if ((y_count && !v->y) || (S && !v->stream) ||
        fread(v->y, sizeof(float), y_count, f) != y_count ||
        fread(v->stream, sizeof(int32_t), S, f) != S) {
        fclose(f);
        mtv_free(v);
        set_err(err, err_sz, "truncated MTV1 voice file");
        return false;
    }
    fclose(f);
    int nf = 0;
    for (size_t i = 0; i < y_count; i++) {
        if (!isfinite(v->y[i]) || fabsf(v->y[i]) > 10000.0f) {
            mtv_free(v);
            set_err(err, err_sz, "corrupt float in MTV1 voice");
            return false;
        }
    }
    for (uint32_t i = 0; i < S; i++) {
        if (v->stream[i] == -1) nf++;
    }
    if (nf != (int)P) {
        mtv_free(v);
        set_err(err, err_sz, "MTV1 frame marker mismatch");
        return false;
    }
    v->frames = (int)P;
    v->dim = (int)dim;
    v->stream_len = (int)S;
    return true;
}

void mtv_free(MtvVoice *v) {
    if (!v) return;
    free(v->y);
    free(v->stream);
    memset(v, 0, sizeof(*v));
}
