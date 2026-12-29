#ifndef NOCA_CACHE_H
#define NOCA_CACHE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct PhraseCacheEntry {
    char *voice;
    char *norm_text;
    uint64_t hash;
    int16_t *pcm;
    size_t n_samples;
    size_t bytes;
    uint64_t last_use;
    struct PhraseCacheEntry *next;
} PhraseCacheEntry;

typedef struct {
    PhraseCacheEntry *head;
    size_t count;
    size_t max_entries;
    size_t total_bytes;
    size_t max_bytes;
    uint64_t clock;
    uint64_t hits;
    uint64_t misses;
} PhraseCache;

void cache_init(PhraseCache *c, size_t max_entries, size_t max_bytes);
void cache_clear(PhraseCache *c);
char *cache_normalize_text(const char *text);

/* Returns borrowed pointer valid until next cache_put/cache_clear on single-threaded owner. */
bool cache_get(PhraseCache *c, const char *voice, const char *text, const int16_t **pcm_out, size_t *samples_out);
void cache_put(PhraseCache *c, const char *voice, const char *text, const int16_t *pcm, size_t n_samples);

#endif
