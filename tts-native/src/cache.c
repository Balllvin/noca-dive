#include "cache.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

static uint64_t hash_key(const char *voice, const char *norm) {
    uint64_t h = 14695981039346656037ull;
    for (const char *p = voice; *p; p++) { h ^= (uint8_t)*p; h *= 1099511628211ull; }
    h ^= 0xFFu; h *= 1099511628211ull;
    for (const char *p = norm; *p; p++) { h ^= (uint8_t)*p; h *= 1099511628211ull; }
    return h;
}

char *cache_normalize_text(const char *text) {
    size_t len = strlen(text);
    char *out = (char *)malloc(len + 1);
    size_t j = 0;
    bool prev_space = true;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)text[i];
        if (isspace(c)) {
            if (!prev_space) { out[j++] = ' '; prev_space = true; }
            continue;
        }
        if (c < 128) c = (unsigned char)tolower(c);
        out[j++] = (char)c;
        prev_space = false;
    }
    while (j > 0 && (out[j - 1] == ' ' || out[j - 1] == '.' || out[j - 1] == '!' || out[j - 1] == '?')) {
        j--;
    }
    out[j] = '\0';
    return out;
}

void cache_init(PhraseCache *c, size_t max_entries, size_t max_bytes) {
    memset(c, 0, sizeof(*c));
    c->max_entries = max_entries;
    c->max_bytes = max_bytes;
}

void cache_clear(PhraseCache *c) {
    PhraseCacheEntry *e = c->head;
    while (e) {
        PhraseCacheEntry *nx = e->next;
        free(e->voice);
        free(e->norm_text);
        free(e->pcm);
        free(e);
        e = nx;
    }
    c->head = NULL;
    c->count = 0;
    c->total_bytes = 0;
}

bool cache_get(PhraseCache *c, const char *voice, const char *text, const int16_t **pcm_out, size_t *samples_out) {
    char *norm = cache_normalize_text(text);
    uint64_t h = hash_key(voice, norm);
    for (PhraseCacheEntry *e = c->head; e; e = e->next) {
        if (e->hash == h && strcmp(e->voice, voice) == 0 && strcmp(e->norm_text, norm) == 0) {
            e->last_use = ++c->clock;
            c->hits++;
            *pcm_out = e->pcm;
            *samples_out = e->n_samples;
            free(norm);
            return true;
        }
    }
    free(norm);
    c->misses++;
    return false;
}

static void evict_one(PhraseCache *c) {
    PhraseCacheEntry **best_pp = NULL;
    uint64_t oldest = UINT64_MAX;
    for (PhraseCacheEntry **pp = &c->head; *pp; pp = &(*pp)->next) {
        if ((*pp)->last_use < oldest) {
            oldest = (*pp)->last_use;
            best_pp = pp;
        }
    }
    if (!best_pp) return;
    PhraseCacheEntry *victim = *best_pp;
    *best_pp = victim->next;
    c->count--;
    c->total_bytes -= victim->bytes;
    free(victim->voice);
    free(victim->norm_text);
    free(victim->pcm);
    free(victim);
}

void cache_put(PhraseCache *c, const char *voice, const char *text, const int16_t *pcm, size_t n_samples) {
    if (n_samples == 0 || c->max_entries == 0) return;
    size_t bytes = n_samples * sizeof(int16_t);
    if (bytes > c->max_bytes) return;

    char *norm = cache_normalize_text(text);
    uint64_t h = hash_key(voice, norm);
    for (PhraseCacheEntry *e = c->head; e; e = e->next) {
        if (e->hash == h && strcmp(e->voice, voice) == 0 && strcmp(e->norm_text, norm) == 0) {
            e->last_use = ++c->clock;
            free(norm);
            return;
        }
    }
    while (c->count >= c->max_entries || c->total_bytes + bytes > c->max_bytes) {
        if (!c->head) break;
        evict_one(c);
    }
    PhraseCacheEntry *e = (PhraseCacheEntry *)calloc(1, sizeof(*e));
    e->voice = strdup(voice);
    e->norm_text = norm;
    e->hash = h;
    e->pcm = (int16_t *)malloc(bytes);
    memcpy(e->pcm, pcm, bytes);
    e->n_samples = n_samples;
    e->bytes = bytes;
    e->last_use = ++c->clock;
    e->next = c->head;
    c->head = e;
    c->count++;
    c->total_bytes += bytes;
}
