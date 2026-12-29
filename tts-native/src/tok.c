#include "tok.h"

#include <ctype.h>
#include <float.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t fnv1a(const char *s, size_t len) {
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint8_t)s[i];
        h *= 1099511628211ull;
    }
    return h;
}

static int utf8_len(unsigned char c) {
    static const uint8_t tbl[16] = {1,1,1,1,1,1,1,1,1,1,1,1,2,2,3,4};
    return tbl[c >> 4];
}

static uint32_t utf8_next(const char *s, size_t len, size_t *off) {
    size_t i = *off;
    unsigned char c = (unsigned char)s[i];
    if (c < 0x80) { *off = i + 1; return c; }
    if ((c & 0xE0) == 0xC0 && i + 1 < len) {
        *off = i + 2;
        return ((uint32_t)(c & 0x1F) << 6) | ((uint8_t)s[i + 1] & 0x3F);
    }
    if ((c & 0xF0) == 0xE0 && i + 2 < len) {
        *off = i + 3;
        return ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)((uint8_t)s[i + 1] & 0x3F) << 6) |
               ((uint8_t)s[i + 2] & 0x3F);
    }
    if ((c & 0xF8) == 0xF0 && i + 3 < len) {
        *off = i + 4;
        return ((uint32_t)(c & 0x07) << 18) | ((uint32_t)((uint8_t)s[i + 1] & 0x3F) << 12) |
               ((uint32_t)((uint8_t)s[i + 2] & 0x3F) << 6) | ((uint8_t)s[i + 3] & 0x3F);
    }
    *off = i + 1;
    return c;
}

static size_t utf8_write(uint32_t cp, char *out) {
    if (cp < 0x80) { out[0] = (char)cp; return 1; }
    if (cp < 0x800) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (char)(0xF0 | (cp >> 18));
    out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    out[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
}

static bool is_ws_cp(uint32_t cpt) {
    return cpt == ' ' || (cpt >= 0x09 && cpt <= 0x0D) || (cpt >= 0x1C && cpt <= 0x1F) ||
           cpt == 0x85 || cpt == 0xA0 || cpt == 0x1680 || (cpt >= 0x2000 && cpt <= 0x200A) ||
           cpt == 0x2028 || cpt == 0x2029 || cpt == 0x202F || cpt == 0x205F || cpt == 0x3000;
}

static bool is_alnum_cp(uint32_t c) {
    if (c < 0x80) return isalnum((int)c) != 0;
    if ((c >= 0x00C0 && c <= 0x02AF) || (c >= 0x0370 && c <= 0x052F) ||
        (c >= 0x1E00 && c <= 0x1FFF) || (c >= 0x3040 && c <= 0x9FFF) ||
        (c >= 0xAC00 && c <= 0xD7AF) || (c >= 0xF900 && c <= 0xFAFF)) return true;
    return false;
}

bool spm_load(SpmTokenizer *tok, const GgufFile *g, char *err, size_t err_sz) {
    memset(tok, 0, sizeof(*tok));
    for (int i = 0; i < 256; i++) tok->byte_id[i] = -1;

    size_t ns = 0, nt = 0;
    if (!gguf_arr_str(g, "minitts.spm.pieces", &tok->pieces, &tok->n_pieces) ||
        !gguf_arr_f32(g, "minitts.spm.scores", &tok->scores, &ns) ||
        !gguf_arr_i32(g, "minitts.spm.types", &tok->types, &nt) ||
        ns != tok->n_pieces || nt != tok->n_pieces) {
        spm_free(tok);
        snprintf(err, err_sz, "missing or mismatched minitts.spm arrays");
        return false;
    }
    uint32_t unk = 0;
    gguf_u32(g, "minitts.spm.unk_id", &unk);
    tok->unk_id = (int32_t)unk;
    gguf_bool(g, "minitts.spm.byte_fallback", &tok->byte_fallback);
    gguf_bool(g, "minitts.spm.hangul_pua", &tok->hangul_pua);
    gguf_bool(g, "minitts.spm.add_dummy_prefix", &tok->add_dummy_prefix);
    gguf_bool(g, "minitts.spm.remove_extra_whitespaces", &tok->remove_extra_ws);
    tok->escape_ws = true;
    gguf_bool(g, "minitts.spm.escape_whitespaces", &tok->escape_ws);

    size_t cap = 16;
    while (cap < tok->n_pieces * 2) cap <<= 1;
    tok->table = (SpmHashEntry *)calloc(cap, sizeof(SpmHashEntry));
    tok->table_cap = cap;
    tok->min_score = FLT_MAX;
    tok->max_score = -FLT_MAX;

    for (size_t i = 0; i < tok->n_pieces; i++) {
        int32_t tp = tok->types[i];
        const char *pc = tok->pieces[i];
        size_t plen = strlen(pc);
        if (tp == 1) { /* NORMAL */
            if (tok->scores[i] < tok->min_score) tok->min_score = tok->scores[i];
            if (tok->scores[i] > tok->max_score) tok->max_score = tok->scores[i];
        }
        if (tp == 1 || tp == 4 || tp == 5) { /* NORMAL, USER_DEFINED, UNUSED */
            uint64_t h = fnv1a(pc, plen) & (cap - 1);
            while (tok->table[h].key != NULL) h = (h + 1) & (cap - 1);
            tok->table[h].key = (char *)pc;
            tok->table[h].len = (uint32_t)plen;
            tok->table[h].id = (int32_t)i;
            if (plen > tok->max_len) tok->max_len = plen;
        } else if (tp == 6) { /* BYTE */
            unsigned val = 0;
            if (sscanf(pc, "<0x%02X>", &val) == 1 && val < 256) tok->byte_id[val] = (int32_t)i;
        }
    }
    return true;
}

void spm_free(SpmTokenizer *tok) {
    if (!tok) return;
    gguf_free_str_arr(tok->pieces, tok->n_pieces);
    free(tok->scores);
    free(tok->types);
    free(tok->table);
    memset(tok, 0, sizeof(*tok));
}

static int32_t spm_lookup(const SpmTokenizer *tok, const char *s, size_t len) {
    size_t mask = tok->table_cap - 1;
    uint64_t h = fnv1a(s, len) & mask;
    while (tok->table[h].key != NULL) {
        if (tok->table[h].len == len && memcmp(tok->table[h].key, s, len) == 0) {
            return tok->table[h].id;
        }
        h = (h + 1) & mask;
    }
    return -1;
}

char *text_quote_map(const char *text) {
    size_t len = strlen(text);
    char *out = (char *)malloc(len + 1);
    size_t j = 0;
    for (size_t i = 0; i < len;) {
        if (i + 3 <= len && (uint8_t)text[i] == 0xE2 && (uint8_t)text[i + 1] == 0x80 &&
            ((uint8_t)text[i + 2] == 0x98 || (uint8_t)text[i + 2] == 0x99)) {
            out[j++] = '\'';
            i += 3;
        } else if (i + 3 <= len && (uint8_t)text[i] == 0xE2 && (uint8_t)text[i + 1] == 0x80 &&
                   ((uint8_t)text[i + 2] == 0x9C || (uint8_t)text[i + 2] == 0x9D)) {
            out[j++] = '"';
            i += 3;
        } else {
            out[j++] = text[i++];
        }
    }
    out[j] = '\0';
    return out;
}

char **text_whitespace_units(const char *norm, size_t *count) {
    size_t len = strlen(norm);
    size_t cap = 16, n = 0;
    char **out = (char **)malloc(cap * sizeof(char *));
    size_t off = 0, tok_start = 0;
    bool in_tok = false;
    while (off < len) {
        size_t at = off;
        uint32_t cp = utf8_next(norm, len, &off);
        if (is_ws_cp(cp)) {
            if (in_tok) {
                size_t tl = at - tok_start;
                char *u = (char *)malloc(tl + 1);
                memcpy(u, norm + tok_start, tl);
                u[tl] = '\0';
                if (n == cap) { cap *= 2; out = (char **)realloc(out, cap * sizeof(char *)); }
                out[n++] = u;
                in_tok = false;
            }
        } else if (!in_tok) {
            tok_start = at;
            in_tok = true;
        }
    }
    if (in_tok) {
        size_t tl = len - tok_start;
        char *u = (char *)malloc(tl + 1);
        memcpy(u, norm + tok_start, tl);
        u[tl] = '\0';
        if (n == cap) { cap *= 2; out = (char **)realloc(out, cap * sizeof(char *)); }
        out[n++] = u;
    }
    *count = n;
    return out;
}

void text_free_units(char **units, size_t count) {
    for (size_t i = 0; i < count; i++) free(units[i]);
    free(units);
}

bool text_is_nonspeech(const char *unit) {
    size_t len = strlen(unit), off = 0;
    while (off < len) {
        if (is_alnum_cp(utf8_next(unit, len, &off))) return false;
    }
    return true;
}

int text_count_speech_units(char *const *units, size_t count) {
    int n = 0;
    for (size_t i = 0; i < count; i++) {
        if (!text_is_nonspeech(units[i])) n++;
    }
    return n;
}

int text_estimate_qwen_tokens(const char *norm) {
    /* Upper-bound Qwen2 token count without parsing 151k merges (only bounds max_frames safety cap). */
    size_t len = strlen(norm);
    int n = 0;
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)norm[i];
        if (isdigit(c)) { n++; i++; continue; }
        if (isalpha(c)) {
            size_t j = i;
            while (j < len && isalpha((unsigned char)norm[j])) j++;
            n += (int)((j - i + 3) / 4);
            i = j;
            continue;
        }
        if (isspace(c)) { i++; continue; }
        n++;
        i += (size_t)utf8_len(c);
    }
    return n > 0 ? n : 1;
}

static char *hangul_to_pua(const char *s, size_t *out_len) {
    size_t len = strlen(s), off = 0, j = 0;
    char *out = (char *)malloc(len * 3 + 1);
    while (off < len) {
        uint32_t ch = utf8_next(s, len, &off);
        int k = (int)ch - 0xAC00;
        if (k >= 0 && k < 11172) {
            j += utf8_write((uint32_t)(0xE000 + k / (21 * 28)), out + j);
            j += utf8_write((uint32_t)(0xE100 + (k / 28) % 21), out + j);
            if (k % 28) j += utf8_write((uint32_t)(0xE200 + k % 28), out + j);
        } else {
            j += utf8_write(ch, out + j);
        }
    }
    out[j] = '\0';
    *out_len = j;
    return out;
}

static size_t spm_encode_one(const SpmTokenizer *tok, const char *raw, int32_t **buf, size_t *len, size_t *cap) {
    size_t slen = 0;
    char *s = tok->hangul_pua ? hangul_to_pua(raw, &slen) : strdup(raw);
    if (!tok->hangul_pua) slen = strlen(s);
    if (slen == 0) { free(s); return 0; }

    typedef struct { int32_t id; float score; int start; } Node;
    Node *best = (Node *)malloc((slen + 1) * sizeof(Node));
    for (size_t i = 0; i <= slen; i++) { best[i].id = -1; best[i].score = 0.0f; best[i].start = -1; }
    float unk_score = tok->min_score - 10.0f;

    for (size_t start = 0; start < slen;) {
        float here = best[start].score;
        int mblen = utf8_len((unsigned char)s[start]);
        if (start + (size_t)mblen > slen) mblen = (int)(slen - start);
        bool single = false;
        size_t lim = tok->max_len;
        if (start + lim > slen) lim = slen - start;
        for (size_t l = 1; l <= lim; l++) {
            int32_t id = spm_lookup(tok, s + start, l);
            if (id < 0 || tok->types[id] == 5) continue;
            float sc = tok->types[id] == 4 ? (float)l * tok->max_score - 0.1f : tok->scores[id];
            float cand = here + sc;
            if (best[start + l].start == -1 || cand > best[start + l].score) {
                best[start + l].score = cand;
                best[start + l].start = (int)start;
                best[start + l].id = id;
            }
            if ((int)l == mblen) single = true;
        }
        if (!single) {
            float cand = here + unk_score;
            if (best[start + (size_t)mblen].start == -1 || cand > best[start + (size_t)mblen].score) {
                best[start + (size_t)mblen].score = cand;
                best[start + (size_t)mblen].start = (int)start;
                best[start + (size_t)mblen].id = tok->unk_id;
            }
        }
        start += (size_t)mblen;
    }

    int *starts = (int *)malloc((slen + 1) * sizeof(int));
    int32_t *ids = (int32_t *)malloc((slen + 1) * sizeof(int32_t));
    size_t n_path = 0;
    for (int end = (int)slen; end > 0; end = best[end].start) {
        starts[n_path] = best[end].start;
        ids[n_path] = best[end].id;
        n_path++;
    }
    size_t added = 0;
    for (size_t k = n_path; k-- > 0;) {
        int a = starts[k];
        int b = (k > 0) ? starts[k - 1] : (int)slen;
        int32_t id = ids[k];
        if (id == tok->unk_id && tok->byte_fallback) {
            for (int j = a; j < b; j++) {
                if (*len == *cap) { *cap *= 2; *buf = (int32_t *)realloc(*buf, *cap * sizeof(int32_t)); }
                (*buf)[(*len)++] = 1 + tok->byte_id[(uint8_t)s[j]];
                added++;
            }
        } else {
            if (*len == *cap) { *cap *= 2; *buf = (int32_t *)realloc(*buf, *cap * sizeof(int32_t)); }
            (*buf)[(*len)++] = 1 + id;
            added++;
        }
    }
    free(starts);
    free(ids);
    free(best);
    free(s);
    return added;
}

size_t spm_encode_units(const SpmTokenizer *tok, char *const *units, size_t count,
                        int32_t text_unit_id, int32_t **out_ids) {
    size_t cap = 64, len = 0;
    int32_t *buf = (int32_t *)malloc(cap * sizeof(int32_t));

    size_t first_speech = count;
    for (size_t i = 0; i < count; i++) {
        if (!text_is_nonspeech(units[i])) { first_speech = i; break; }
    }
    for (size_t i = 0; i < count; i++) {
        bool is_head = (first_speech < count) && ((i == 0) || (i > first_speech && !text_is_nonspeech(units[i])));
        if (is_head) {
            if (len == cap) { cap *= 2; buf = (int32_t *)realloc(buf, cap * sizeof(int32_t)); }
            buf[len++] = text_unit_id;
        }
        spm_encode_one(tok, units[i], &buf, &len, &cap);
    }
    *out_ids = buf;
    return len;
}
