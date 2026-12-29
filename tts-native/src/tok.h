#ifndef NOCA_TOK_H
#define NOCA_TOK_H

#include "gguf.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    char *key;
    uint32_t len;
    int32_t id;
} SpmHashEntry;

typedef struct {
    char **pieces;
    float *scores;
    int32_t *types;
    size_t n_pieces;
    int32_t unk_id;
    bool byte_fallback;
    bool hangul_pua;
    bool add_dummy_prefix;
    bool remove_extra_ws;
    bool escape_ws;
    float min_score;
    float max_score;
    size_t max_len;
    int32_t byte_id[256];
    SpmHashEntry *table;
    size_t table_cap;
} SpmTokenizer;

bool spm_load(SpmTokenizer *tok, const GgufFile *g, char *err, size_t err_sz);
void spm_free(SpmTokenizer *tok);

char *text_quote_map(const char *text);
char **text_whitespace_units(const char *norm, size_t *count);
void text_free_units(char **units, size_t count);
bool text_is_nonspeech(const char *unit);
int text_count_speech_units(char *const *units, size_t count);
int text_estimate_qwen_tokens(const char *norm);

/* Appends 1+piece_id and text_unit markers for all units. Returns length. */
size_t spm_encode_units(const SpmTokenizer *tok, char *const *units, size_t count,
                        int32_t text_unit_id, int32_t **out_ids);

#endif
