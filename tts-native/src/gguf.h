#ifndef NOCA_GGUF_H
#define NOCA_GGUF_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    GGUF_TYPE_U8   = 0,
    GGUF_TYPE_I8   = 1,
    GGUF_TYPE_U16  = 2,
    GGUF_TYPE_I16  = 3,
    GGUF_TYPE_U32  = 4,
    GGUF_TYPE_I32  = 5,
    GGUF_TYPE_F32  = 6,
    GGUF_TYPE_BOOL = 7,
    GGUF_TYPE_STR  = 8,
    GGUF_TYPE_ARR  = 9,
    GGUF_TYPE_U64  = 10,
    GGUF_TYPE_I64  = 11,
    GGUF_TYPE_F64  = 12,
};

enum {
    MT_TENSOR_F32  = 0,
    MT_TENSOR_F16  = 1,
    MT_TENSOR_Q8_0 = 8,
};

typedef struct {
    char *key;
    uint32_t type;
    uint32_t elem_type;
    uint64_t arr_len;
    const uint8_t *val_ptr;
} GgufKv;

typedef struct {
    char *name;
    uint32_t ndims;
    uint64_t dims[4];
    uint32_t qtype;
    uint64_t offset;
    const void *data;
    size_t nbytes;
} GgufTensor;

typedef struct {
    uint8_t *map;
    size_t map_size;
    size_t data_offset;
    uint32_t alignment;
    GgufKv *kvs;
    size_t n_kvs;
    GgufTensor *tensors;
    size_t n_tensors;
} GgufFile;

typedef struct {
    int frames;
    int dim;
    int stream_len;
    float *y;        /* [frames * 512] */
    int32_t *stream; /* [stream_len] */
} MtvVoice;

bool gguf_open(GgufFile *g, const char *path, char *err, size_t err_sz);
void gguf_close(GgufFile *g);

const GgufKv *gguf_find_kv(const GgufFile *g, const char *key);
const GgufTensor *gguf_find_tensor(const GgufFile *g, const char *name);

bool gguf_u32(const GgufFile *g, const char *key, uint32_t *out);
bool gguf_f32(const GgufFile *g, const char *key, float *out);
bool gguf_f64(const GgufFile *g, const char *key, double *out);
bool gguf_bool(const GgufFile *g, const char *key, bool *out);
bool gguf_str(const GgufFile *g, const char *key, const char **ptr, uint64_t *len);
bool gguf_arr_f64(const GgufFile *g, const char *key, double **out, size_t *len);
bool gguf_arr_f32(const GgufFile *g, const char *key, float **out, size_t *len);
bool gguf_arr_i32(const GgufFile *g, const char *key, int32_t **out, size_t *len);
bool gguf_arr_str(const GgufFile *g, const char *key, char ***out, size_t *len);
void gguf_free_str_arr(char **arr, size_t len);

bool mtv_load(const char *path, MtvVoice *v, char *err, size_t err_sz);
void mtv_free(MtvVoice *v);

#endif
