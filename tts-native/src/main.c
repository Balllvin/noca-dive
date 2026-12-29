#include "cache.h"
#include "fast_proto.h"
#include "ipc.h"
#include "minidec.h"
#include "minitts.h"

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach.h>
#endif

typedef struct {
    const char *id;
    const char *lang;
    const char *file;
    const char *transcript;
} VoiceDef;

static const VoiceDef VOICE_DEFS[] = {
    { "amelia", "en", "voices/amelia.mtv", "It is part of the National Underground Railroad Network" },
    { "oscar",  "en", "voices/oscar.mtv",  "Bitcoin mining can be done with graphics cards" },
};
static const size_t N_VOICE_DEFS = sizeof(VOICE_DEFS) / sizeof(VOICE_DEFS[0]);

static const char *DEFAULT_CACHE_PHRASES[] = {
    "Guide mode",
    "Act mode",
    "Stopped",
    "Paused",
    "Resumed",
    "Muted",
    "Unmuted",
    "Annotations cleared",
    "Scrolling down",
    "Scrolling up",
    "Ready",
};
static const size_t N_CACHE_PHRASES = sizeof(DEFAULT_CACHE_PHRASES) / sizeof(DEFAULT_CACHE_PHRASES[0]);

static const VoiceDef *find_voice_def(const char *id) {
    if (!id) return NULL;
    for (size_t i = 0; i < N_VOICE_DEFS; i++) {
        if (strcasecmp(VOICE_DEFS[i].id, id) == 0) return &VOICE_DEFS[i];
    }
    return NULL;
}

static double mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1000.0 + (double)ts.tv_nsec * 1e-6;
}

static uint64_t epoch_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (uint64_t)tv.tv_sec * 1000ull + (uint64_t)(tv.tv_usec / 1000);
}

static double rss_mb(void) {
#ifdef __APPLE__
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (double)info.phys_footprint / (1024.0 * 1024.0);
    }
#endif
    return 0.0;
}

static double clamp_rate(double r) {
    if (!isfinite(r)) return 1.0;
    if (r < 0.75) r = 0.75;
    if (r > 1.75) r = 1.75;
    return floor(r * 20.0 + 0.5) / 20.0;
}

static void f32_to_s16(const float *in, int n, int16_t *out) {
    for (int i = 0; i < n; i++) {
        float x = in[i];
        if (!isfinite(x)) x = 0.0f;
        if (x > 1.0f) x = 1.0f;
        if (x < -1.0f) x = -1.0f;
        out[i] = (x < 0.0f) ? (int16_t)lrintf(x * 32768.0f) : (int16_t)lrintf(x * 32767.0f);
    }
}

static bool write_wav(const char *path, const int16_t *pcm, size_t n_samples, uint32_t sample_rate) {
    FILE *f = fopen(path, "wb");
    if (!f) return false;
    uint32_t data_bytes = (uint32_t)(n_samples * 2);
    uint32_t riff_size = 36 + data_bytes;
    uint32_t byte_rate = sample_rate * 2;
    uint32_t fmt_size = 16;
    uint16_t audio_fmt = 1, channels = 1, block_align = 2, bits = 16;

    bool ok = fwrite("RIFF", 1, 4, f) == 4 &&
              fwrite(&riff_size, 4, 1, f) == 1 &&
              fwrite("WAVEfmt ", 1, 8, f) == 8 &&
              fwrite(&fmt_size, 4, 1, f) == 1 &&
              fwrite(&audio_fmt, 2, 1, f) == 1 &&
              fwrite(&channels, 2, 1, f) == 1 &&
              fwrite(&sample_rate, 4, 1, f) == 1 &&
              fwrite(&byte_rate, 4, 1, f) == 1 &&
              fwrite(&block_align, 2, 1, f) == 1 &&
              fwrite(&bits, 2, 1, f) == 1 &&
              fwrite("data", 1, 4, f) == 4 &&
              fwrite(&data_bytes, 4, 1, f) == 1 &&
              (n_samples == 0 || fwrite(pcm, 2, n_samples, f) == n_samples);
    fclose(f);
    return ok;
}

static char *base64_encode(const uint8_t *src, size_t len) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t out_len = 4 * ((len + 2) / 3);
    char *out = (char *)malloc(out_len + 1);
    size_t j = 0;
    for (size_t i = 0; i < len;) {
        uint32_t a = i < len ? src[i++] : 0;
        uint32_t b = i < len ? src[i++] : 0;
        uint32_t c = i < len ? src[i++] : 0;
        uint32_t t = (a << 16) | (b << 8) | c;
        out[j++] = tbl[(t >> 18) & 63];
        out[j++] = tbl[(t >> 12) & 63];
        out[j++] = tbl[(t >> 6) & 63];
        out[j++] = tbl[t & 63];
    }
    static const int mod[3] = {0, 2, 1};
    for (int i = 0; i < mod[len % 3]; i++) out[out_len - 1 - (size_t)i] = '=';
    out[out_len] = '\0';
    return out;
}

static void json_escape(const char *s, char *out, size_t out_sz) {
    size_t j = 0;
    for (size_t i = 0; s && s[i] && j + 6 < out_sz; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c == '"' || c == '\\') { out[j++] = '\\'; out[j++] = (char)c; }
        else if (c == '\n') { out[j++] = '\\'; out[j++] = 'n'; }
        else if (c == '\r') { out[j++] = '\\'; out[j++] = 'r'; }
        else if (c == '\t') { out[j++] = '\\'; out[j++] = 't'; }
        else if (c >= 0x20) out[j++] = (char)c;
    }
    out[j] = '\0';
}

/* Minimal JSON extractors for trusted local IPC commands */
static bool json_get_str(const char *json, const char *key, char *out, size_t out_sz) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    if (*p != ':') return false;
    p++;
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    if (*p != '"') return false;
    p++;
    size_t j = 0;
    while (*p && *p != '"' && j + 1 < out_sz) {
        if (*p == '\\' && p[1]) {
            p++;
            if (*p == 'n') out[j++] = '\n';
            else if (*p == 'r') out[j++] = '\r';
            else if (*p == 't') out[j++] = '\t';
            else out[j++] = *p;
            p++;
        } else {
            out[j++] = *p++;
        }
    }
    out[j] = '\0';
    return true;
}

static bool json_get_num(const char *json, const char *key, double *out) {
    char pat[64];
    snprintf(pat, sizeof(pat), "\"%s\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    if (*p != ':') return false;
    p++;
    while (*p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p) return false;
    *out = v;
    return true;
}

typedef struct {
    char model_dir[512];
    bool loaded;
    double load_ms;
    MtModel mt;
    MdModel md;
    MtVoice voices[2];
    MdState warm[2];
    bool voice_ok[2];
    PhraseCache cache;
} Engine;

static void engine_init(Engine *e, const char *model_dir) {
    memset(e, 0, sizeof(*e));
    snprintf(e->model_dir, sizeof(e->model_dir), "%s", model_dir);
    cache_init(&e->cache, 128, 32 * 1024 * 1024);
}

static void engine_unload(Engine *e) {
    for (int i = 0; i < (int)N_VOICE_DEFS; i++) {
        if (e->voice_ok[i]) {
            md_state_free(&e->md, &e->warm[i]);
            mt_voice_free(&e->voices[i]);
            e->voice_ok[i] = false;
        }
    }
    if (e->loaded) {
        md_model_free(&e->md);
        mt_model_free(&e->mt);
        e->loaded = false;
    }
    cache_clear(&e->cache);
}

static bool engine_ensure_loaded(Engine *e, char *err, size_t err_sz) {
    if (e->loaded) return true;
    double t0 = mono_ms();
    char bpath[768], dpath[768];
    snprintf(bpath, sizeof(bpath), "%s/neutts-backbone-q8_0.gguf", e->model_dir);
    snprintf(dpath, sizeof(dpath), "%s/neutts-decoder-q8_0.gguf", e->model_dir);
    if (!mt_model_load(&e->mt, bpath, err, err_sz)) return false;
    if (!md_model_load(&e->md, dpath, err, err_sz)) {
        mt_model_free(&e->mt);
        return false;
    }
    for (int i = 0; i < (int)N_VOICE_DEFS; i++) {
        char vpath[768];
        snprintf(vpath, sizeof(vpath), "%s/%s", e->model_dir, VOICE_DEFS[i].file);
        if (mt_voice_load(&e->mt, vpath, VOICE_DEFS[i].transcript, &e->voices[i], err, err_sz)) {
            md_state_init(&e->md, &e->warm[i]);
            md_warm_up(&e->md, &e->warm[i], e->voices[i].raw.y, e->voices[i].raw.frames);
            e->voice_ok[i] = true;
        }
    }
    e->loaded = true;
    e->load_ms = mono_ms() - t0;
    return true;
}

typedef void (*ChunkOutFn)(const int16_t *pcm, int n_samples, uint32_t chunk_idx, void *user);

typedef struct {
    const Engine *e;
    MdState dec_st;
    bool trim;
    size_t cut_samples;
    bool cut_known;
    size_t emitted_samples;
    uint32_t chunk_idx;
    double t_start;
    double ttfa_ms;
    double decode_ms;
    int16_t *collect_pcm;
    size_t collect_len;
    size_t collect_cap;
    float *pending_y;
    int pending_n;
    int pending_cap;
    ChunkOutFn on_chunk;
    void *chunk_user;
    _Atomic uint64_t *cancel_gen;
    uint64_t my_gen;

    /* Overlapped decoder ring (single producer mt_generate -> single consumer md_decode) */
    pthread_t dec_th;
    pthread_mutex_t pipe_mu;
    pthread_cond_t pipe_cv;
    float pipe_y[64 * 512];
    int pipe_head;
    int pipe_tail;
    bool pipe_eof;
    bool pipe_abort;
} SynthCtx;

static void synth_emit_frame(SynthCtx *ctx, const float *y512) {
    float audio[1920];
    int16_t pcm[1920];
    double td = mono_ms();
    md_decode(&ctx->e->md, &ctx->dec_st, y512, 1, audio);
    ctx->decode_ms += mono_ms() - td;
    f32_to_s16(audio, ctx->e->md.spf, pcm);

    int start = 0;
    if (ctx->cut_samples > 0) {
        if (ctx->cut_samples >= (size_t)ctx->e->md.spf) {
            ctx->cut_samples -= (size_t)ctx->e->md.spf;
            return;
        }
        start = (int)ctx->cut_samples;
        ctx->cut_samples = 0;
    }
    int n = ctx->e->md.spf - start;
    if (n <= 0) return;
    if (ctx->ttfa_ms == 0.0) ctx->ttfa_ms = mono_ms() - ctx->t_start;

    if (ctx->collect_pcm) {
        if (ctx->collect_len + (size_t)n > ctx->collect_cap) {
            size_t ncap = ctx->collect_cap ? ctx->collect_cap * 2 : 65536;
            while (ncap < ctx->collect_len + (size_t)n) ncap *= 2;
            ctx->collect_pcm = (int16_t *)realloc(ctx->collect_pcm, ncap * sizeof(int16_t));
            ctx->collect_cap = ncap;
        }
        memcpy(ctx->collect_pcm + ctx->collect_len, pcm + start, (size_t)n * sizeof(int16_t));
        ctx->collect_len += (size_t)n;
    }
    if (ctx->on_chunk) ctx->on_chunk(pcm + start, n, ctx->chunk_idx, ctx->chunk_user);
    ctx->chunk_idx++;
    ctx->emitted_samples += (size_t)n;
}

static void *synth_dec_thread(void *arg) {
    SynthCtx *ctx = (SynthCtx *)arg;
    float y[512];
    for (;;) {
        pthread_mutex_lock(&ctx->pipe_mu);
        while (!ctx->pipe_abort && !ctx->pipe_eof && ctx->pipe_head == ctx->pipe_tail) {
            pthread_cond_wait(&ctx->pipe_cv, &ctx->pipe_mu);
        }
        if (ctx->pipe_abort || (ctx->pipe_eof && ctx->pipe_head == ctx->pipe_tail)) {
            pthread_mutex_unlock(&ctx->pipe_mu);
            break;
        }
        memcpy(y, ctx->pipe_y + (size_t)(ctx->pipe_tail & 63) * 512, 512 * sizeof(float));
        ctx->pipe_tail++;
        pthread_cond_signal(&ctx->pipe_cv);
        pthread_mutex_unlock(&ctx->pipe_mu);

        if (ctx->cancel_gen && atomic_load_explicit(ctx->cancel_gen, memory_order_relaxed) != ctx->my_gen) {
            break;
        }
        synth_emit_frame(ctx, y);
    }
    return NULL;
}

static void synth_enqueue_frame(SynthCtx *ctx, const float *y512) {
    pthread_mutex_lock(&ctx->pipe_mu);
    while (!ctx->pipe_abort && (ctx->pipe_head - ctx->pipe_tail) >= 64) {
        if (ctx->cancel_gen && atomic_load_explicit(ctx->cancel_gen, memory_order_relaxed) != ctx->my_gen) {
            ctx->pipe_abort = true;
            break;
        }
        pthread_cond_wait(&ctx->pipe_cv, &ctx->pipe_mu);
    }
    if (!ctx->pipe_abort) {
        memcpy(ctx->pipe_y + (size_t)(ctx->pipe_head & 63) * 512, y512, 512 * sizeof(float));
        ctx->pipe_head++;
        pthread_cond_signal(&ctx->pipe_cv);
    }
    pthread_mutex_unlock(&ctx->pipe_mu);
}

static bool synth_frame_cb(const float *y512, int frame_idx, const int32_t *stream, int stream_len,
                           int max_frames, void *user) {
    (void)frame_idx;
    SynthCtx *ctx = (SynthCtx *)user;
    if (ctx->cancel_gen && atomic_load_explicit(ctx->cancel_gen, memory_order_relaxed) != ctx->my_gen) {
        return false;
    }
    if (y512) {
        if (!ctx->cut_known) {
            if (ctx->pending_n == ctx->pending_cap) {
                int ncap = ctx->pending_cap ? ctx->pending_cap * 2 : 16;
                ctx->pending_y = (float *)realloc(ctx->pending_y, (size_t)ncap * 512 * sizeof(float));
                ctx->pending_cap = ncap;
            }
            memcpy(ctx->pending_y + (size_t)ctx->pending_n * 512, y512, 512 * sizeof(float));
            ctx->pending_n++;
        } else {
            synth_enqueue_frame(ctx, y512);
            return true;
        }
    }
    if (!ctx->cut_known) {
        if (!ctx->trim) {
            ctx->cut_known = true;
            ctx->cut_samples = 0;
        } else {
            double fs = mt_first_unit_start(stream, stream_len, max_frames);
            if (fs >= 0.0) {
                double s = nearbyint(fs * 1e4) / 1e4;
                ctx->cut_samples = (size_t)nearbyint(s * (double)ctx->e->md.sr);
                ctx->cut_known = true;
            }
        }
        if (ctx->cut_known && ctx->pending_n > 0) {
            for (int i = 0; i < ctx->pending_n; i++) {
                if (ctx->cancel_gen && atomic_load_explicit(ctx->cancel_gen, memory_order_relaxed) != ctx->my_gen) {
                    return false;
                }
                synth_enqueue_frame(ctx, ctx->pending_y + (size_t)i * 512);
            }
            ctx->pending_n = 0;
        }
    }
    return true;
}

typedef struct {
    double prefill_ms;
    double gen_ms;
    double decode_ms;
    double ttfa_ms;
    double total_ms;
    double audio_ms;
    double rtf;
    uint32_t chunks;
    size_t samples;
    bool cancelled;
    bool cache_hit;
} SynthMetrics;

static int voice_idx_by_id(const char *id) {
    for (int i = 0; i < (int)N_VOICE_DEFS; i++) {
        if (strcasecmp(VOICE_DEFS[i].id, id) == 0) return i;
    }
    return -1;
}

static bool engine_synth(Engine *e, const char *voice_id, const char *text, uint64_t seed, bool trim,
                         bool use_cache, _Atomic uint64_t *cancel_gen, uint64_t my_gen,
                         ChunkOutFn on_chunk, void *chunk_user, int16_t **pcm_out,
                         SynthMetrics *met, char *err, size_t err_sz) {
    memset(met, 0, sizeof(*met));
    double t0 = mono_ms();
    int vi = voice_idx_by_id(voice_id);
    if (vi < 0) { snprintf(err, err_sz, "unknown voice: %s", voice_id); return false; }

    if (use_cache) {
        const int16_t *cached = NULL;
        size_t n_samp = 0;
        if (cache_get(&e->cache, VOICE_DEFS[vi].id, text, &cached, &n_samp)) {
            if (on_chunk) on_chunk(cached, (int)n_samp, 0, chunk_user);
            if (pcm_out) {
                *pcm_out = (int16_t *)malloc(n_samp * sizeof(int16_t));
                memcpy(*pcm_out, cached, n_samp * sizeof(int16_t));
            }
            met->cache_hit = true;
            met->chunks = 1;
            met->samples = n_samp;
            met->audio_ms = (double)n_samp * 1000.0 / 24000.0;
            met->total_ms = mono_ms() - t0;
            met->ttfa_ms = met->total_ms;
            met->rtf = met->audio_ms > 0.0 ? (met->total_ms / met->audio_ms) : 0.0;
            return true;
        }
    }

    if (!engine_ensure_loaded(e, err, err_sz)) return false;
    if (!e->voice_ok[vi]) { snprintf(err, err_sz, "voice file missing for %s", VOICE_DEFS[vi].id); return false; }

    SynthCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.e = e;
    ctx.trim = trim;
    ctx.t_start = t0;
    ctx.on_chunk = on_chunk;
    ctx.chunk_user = chunk_user;
    ctx.cancel_gen = cancel_gen;
    ctx.my_gen = my_gen;
    md_state_init(&e->md, &ctx.dec_st);
    md_state_copy(&e->md, &ctx.dec_st, &e->warm[vi]);
    if (pcm_out || (use_cache && strlen(text) <= 120)) {
        ctx.collect_cap = 65536;
        ctx.collect_pcm = (int16_t *)malloc(ctx.collect_cap * sizeof(int16_t));
    }

    pthread_mutex_init(&ctx.pipe_mu, NULL);
    pthread_cond_init(&ctx.pipe_cv, NULL);
    pthread_create(&ctx.dec_th, NULL, synth_dec_thread, &ctx);

    MtGenStats gs;
    kernels_set_spin(1);
    bool ok = mt_generate(&e->mt, &e->voices[vi], VOICE_DEFS[vi].lang, text, seed,
                          cancel_gen, my_gen, synth_frame_cb, &ctx, &gs, err, err_sz);
    if (ok && !gs.cancelled && ctx.pending_n > 0) {
        for (int i = 0; i < ctx.pending_n; i++) {
            if (cancel_gen && atomic_load_explicit(cancel_gen, memory_order_relaxed) != my_gen) {
                gs.cancelled = true;
                break;
            }
            synth_enqueue_frame(&ctx, ctx.pending_y + (size_t)i * 512);
        }
    }
    pthread_mutex_lock(&ctx.pipe_mu);
    if (gs.cancelled || !ok) ctx.pipe_abort = true;
    ctx.pipe_eof = true;
    pthread_cond_broadcast(&ctx.pipe_cv);
    pthread_mutex_unlock(&ctx.pipe_mu);
    pthread_join(ctx.dec_th, NULL);
    pthread_cond_destroy(&ctx.pipe_cv);
    pthread_mutex_destroy(&ctx.pipe_mu);
    kernels_set_spin(0);
    free(ctx.pending_y);
    free(gs.stream);
    md_state_free(&e->md, &ctx.dec_st);

    if (!ok) {
        free(ctx.collect_pcm);
        return false;
    }
    if (use_cache && !gs.cancelled && strlen(text) <= 120 && ctx.collect_len > 0) {
        cache_put(&e->cache, VOICE_DEFS[vi].id, text, ctx.collect_pcm, ctx.collect_len);
    }
    if (pcm_out) *pcm_out = ctx.collect_pcm;
    else free(ctx.collect_pcm);

    met->prefill_ms = gs.prefill_ms;
    met->gen_ms = gs.gen_ms;
    met->decode_ms = ctx.decode_ms;
    met->ttfa_ms = ctx.ttfa_ms;
    met->total_ms = mono_ms() - t0;
    met->samples = ctx.emitted_samples;
    met->chunks = ctx.chunk_idx;
    met->audio_ms = (double)ctx.emitted_samples * 1000.0 / 24000.0;
    met->rtf = met->audio_ms > 0.0 ? (met->total_ms / met->audio_ms) : 0.0;
    met->cancelled = gs.cancelled;
    return true;
}

static void warm_phrase_cache(Engine *e, const char *voice_id) {
    char err[256];
    for (size_t i = 0; i < N_CACHE_PHRASES; i++) {
        SynthMetrics met;
        engine_synth(e, voice_id, DEFAULT_CACHE_PHRASES[i], 42, true, true, NULL, 0, NULL, NULL, NULL, &met, err, sizeof(err));
    }
}

/* Daemon state */
typedef struct SpeakJob {
    char utterance_id[64];
    uint64_t utterance_num;
    char text[4096];
    char voice[32];
    double rate;
    uint64_t seed;
    uint64_t gen;
    struct SpeakJob *next;
} SpeakJob;

typedef struct {
    Engine engine;
    ShmPcmRing shm;
    bool has_shm;
    int ndjson_listen;
    int bin_listen;
    int ndjson_clients[8];
    int bin_clients[8];
    char ndjson_path[512];
    char bin_path[512];
    char shm_name[64];

    char session_id[64];
    char voice[32];
    double rate;
    bool muted;
    int idle_unload_ms;
    double last_active_ms;
    _Atomic uint64_t cancel_gen;
    _Atomic bool stop_daemon;
    uint64_t next_utt_num;
    uint32_t seq;
    uint64_t started_ms;

    pthread_mutex_t mu;
    pthread_cond_t cv;
    SpeakJob *q_head, *q_tail;
    SpeakJob *active_job;
    bool unload_req;
    pthread_t worker;
} Daemon;

static Daemon *g_daemon = NULL;

static void on_sig(int sig) {
    (void)sig;
    if (g_daemon) {
        atomic_store_explicit(&g_daemon->stop_daemon, true, memory_order_release);
        atomic_fetch_add_explicit(&g_daemon->cancel_gen, 1, memory_order_acq_rel);
    }
}

static void daemon_broadcast_ndjson(Daemon *d, const char *type, const char *payload_json) {
    char line[65536];
    uint32_t s = ++d->seq;
    int n = snprintf(line, sizeof(line),
                     "{\"v\":1,\"type\":\"%s\",\"seq\":%u,\"session_id\":\"%s\",\"ts_ms\":%llu,\"payload\":%s}\n",
                     type, s, d->session_id, (unsigned long long)epoch_ms(), payload_json);
    if (n <= 0 || (size_t)n >= sizeof(line)) return;
    for (int i = 0; i < 8; i++) {
        if (d->ndjson_clients[i] >= 0) {
            if (!send_all(d->ndjson_clients[i], line, (size_t)n)) {
                close(d->ndjson_clients[i]);
                d->ndjson_clients[i] = -1;
            }
        }
        if (d->bin_clients[i] >= 0) {
            if (!send_ndb2(d->bin_clients[i], ND_KIND_JSON_EVENT, 0, s, line, (uint32_t)(n - 1))) {
                close(d->bin_clients[i]);
                d->bin_clients[i] = -1;
            }
        }
    }
}

static void daemon_emit_state(Daemon *d, const char *state, const char *extra_kv) {
    char payload[512];
    snprintf(payload, sizeof(payload),
             "{\"state\":\"%s\",\"worker_loaded\":%s,\"voice\":\"%s\",\"rate\":%.2f,\"muted\":%s,\"cache_hits\":%llu,\"cache_misses\":%llu,\"rss_mb\":%.2f%s%s}",
             state, d->engine.loaded ? "true" : "false", d->voice, d->rate,
             d->muted ? "true" : "false",
             (unsigned long long)d->engine.cache.hits, (unsigned long long)d->engine.cache.misses,
             rss_mb(), extra_kv && extra_kv[0] ? "," : "", extra_kv ? extra_kv : "");
    daemon_broadcast_ndjson(d, "tts.state", payload);
}

typedef struct {
    Daemon *d;
    const SpeakJob *job;
} LiveChunkCtx;

static void daemon_on_chunk(const int16_t *pcm, int n_samples, uint32_t chunk_idx, void *user) {
    LiveChunkCtx *lc = (LiveChunkCtx *)user;
    Daemon *d = lc->d;
    const SpeakJob *job = lc->job;
    if (atomic_load_explicit(&d->cancel_gen, memory_order_relaxed) != job->gen) return;

    uint32_t byte_len = (uint32_t)(n_samples * 2);
    NdPcmHeader ph = {
        .utterance_id = job->utterance_num,
        .generation = job->gen,
        .chunk_index = chunk_idx,
        .sample_rate = ND_TTS_SAMPLE_RATE,
        .byte_len = byte_len,
        .channels = ND_TTS_CHANNELS,
        .format = ND_PCM_FMT_S16LE,
    };

    pthread_mutex_lock(&d->mu);
    uint32_t s = ++d->seq;
    bool wrote_shm = false;
    if (d->has_shm) {
        wrote_shm = shm_pcm_write(&d->shm, job->gen, (const uint8_t *)pcm, byte_len);
    }
    for (int i = 0; i < 8; i++) {
        if (d->bin_clients[i] >= 0) {
            bool ok = wrote_shm
                ? send_ndb2_pcm(d->bin_clients[i], ND_KIND_TTS_PCM_NOTIFY, s, &ph, NULL)
                : send_ndb2_pcm(d->bin_clients[i], ND_KIND_TTS_PCM_CHUNK, s, &ph, pcm);
            if (!ok) { close(d->bin_clients[i]); d->bin_clients[i] = -1; }
        }
    }
    bool has_ndjson = false;
    for (int i = 0; i < 8; i++) if (d->ndjson_clients[i] >= 0) has_ndjson = true;
    if (has_ndjson) {
        char *b64 = base64_encode((const uint8_t *)pcm, byte_len);
        double dur_ms = (double)n_samples * 1000.0 / 24000.0;
        size_t p_cap = strlen(b64) + 512;
        char *line = (char *)malloc(p_cap);
        int n = snprintf(line, p_cap,
                         "{\"v\":1,\"type\":\"tts.chunk\",\"seq\":%u,\"session_id\":\"%s\",\"ts_ms\":%llu,"
                         "\"payload\":{\"utterance_id\":\"%s\",\"chunk_index\":%u,\"sample_rate\":24000,\"channels\":1,"
                         "\"format\":\"s16le\",\"pcm_b64\":\"%s\",\"duration_ms\":%.2f,\"voice\":\"%s\",\"rate\":%.2f}}\n",
                         s, d->session_id, (unsigned long long)epoch_ms(), job->utterance_id, chunk_idx,
                         b64, dur_ms, job->voice, job->rate);
        for (int i = 0; i < 8; i++) {
            if (d->ndjson_clients[i] >= 0) {
                if (!send_all(d->ndjson_clients[i], line, (size_t)n)) {
                    close(d->ndjson_clients[i]);
                    d->ndjson_clients[i] = -1;
                }
            }
        }
        free(line);
        free(b64);
    }
    pthread_mutex_unlock(&d->mu);
}

static void daemon_stop_all_locked(Daemon *d, const char *reason) {
    uint64_t new_gen = atomic_fetch_add_explicit(&d->cancel_gen, 1, memory_order_acq_rel) + 1;
    if (d->has_shm) atomic_store_explicit(&d->shm.hdr->generation, new_gen, memory_order_release);
    if (d->has_shm) {
        uint64_t w = atomic_load_explicit(&d->shm.hdr->write_pos, memory_order_acquire);
        atomic_store_explicit(&d->shm.hdr->read_pos, w, memory_order_release);
    }
    int dropped = 0;
    SpeakJob *j = d->q_head;
    while (j) { SpeakJob *nx = j->next; free(j); j = nx; dropped++; }
    d->q_head = d->q_tail = NULL;
    char payload[256];
    snprintf(payload, sizeof(payload), "{\"utterance_id\":\"%s\",\"reason\":\"%s\",\"dropped_chunks\":%d}",
             d->active_job ? d->active_job->utterance_id : "", reason, dropped);
    daemon_broadcast_ndjson(d, "tts.stopped", payload);
}

static void *worker_thread_fn(void *arg) {
    Daemon *d = (Daemon *)arg;
    while (!atomic_load_explicit(&d->stop_daemon, memory_order_relaxed)) {
        pthread_mutex_lock(&d->mu);
        while (!atomic_load_explicit(&d->stop_daemon, memory_order_relaxed) && !d->q_head && !d->unload_req) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 200 * 1000 * 1000;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
            pthread_cond_timedwait(&d->cv, &d->mu, &ts);
            if (d->engine.loaded && !d->q_head && d->idle_unload_ms > 0 &&
                (mono_ms() - d->last_active_ms) >= (double)d->idle_unload_ms) {
                d->unload_req = true;
            }
        }
        if (atomic_load_explicit(&d->stop_daemon, memory_order_relaxed)) {
            pthread_mutex_unlock(&d->mu);
            break;
        }
        if (d->unload_req) {
            d->unload_req = false;
            engine_unload(&d->engine);
            daemon_emit_state(d, "unloaded", "\"unload_reason\":\"idle_or_explicit\"");
            pthread_mutex_unlock(&d->mu);
            continue;
        }
        SpeakJob *job = d->q_head;
        d->q_head = job->next;
        if (!d->q_head) d->q_tail = NULL;
        d->active_job = job;
        d->last_active_ms = mono_ms();
        pthread_mutex_unlock(&d->mu);

        if (atomic_load_explicit(&d->cancel_gen, memory_order_relaxed) != job->gen) {
            pthread_mutex_lock(&d->mu);
            d->active_job = NULL;
            free(job);
            pthread_mutex_unlock(&d->mu);
            continue;
        }

        LiveChunkCtx lc = { d, job };
        SynthMetrics met;
        char err[256] = "";
        bool ok = engine_synth(&d->engine, job->voice, job->text, job->seed, true, true,
                               &d->cancel_gen, job->gen, daemon_on_chunk, &lc, NULL, &met, err, sizeof(err));

        pthread_mutex_lock(&d->mu);
        d->last_active_ms = mono_ms();
        d->active_job = NULL;
        if (!ok) {
            char ep[512], esc[256];
            json_escape(err, esc, sizeof(esc));
            snprintf(ep, sizeof(ep), "{\"code\":\"synth_error\",\"message\":\"%s\",\"utterance_id\":\"%s\"}",
                     esc, job->utterance_id);
            daemon_broadcast_ndjson(d, "tts.error", ep);
        } else if (!met.cancelled && atomic_load_explicit(&d->cancel_gen, memory_order_relaxed) == job->gen) {
            char dp[384];
            snprintf(dp, sizeof(dp),
                     "{\"utterance_id\":\"%s\",\"audio_ms\":%.2f,\"synth_ms\":%.2f,\"ttfa_ms\":%.2f,\"rtf\":%.4f,\"chunks\":%u,\"cache_hit\":%s,\"voice\":\"%s\",\"rate\":%.2f}",
                     job->utterance_id, met.audio_ms, met.total_ms, met.ttfa_ms, met.rtf, met.chunks,
                     met.cache_hit ? "true" : "false", job->voice, job->rate);
            daemon_broadcast_ndjson(d, "tts.done", dp);
            daemon_emit_state(d, "ready", "");
        }
        free(job);
        pthread_mutex_unlock(&d->mu);
    }
    return NULL;
}

static void daemon_handle_json(Daemon *d, const char *line, int reply_fd, bool is_bin) {
    char type[64] = "";
    if (!json_get_str(line, "type", type, sizeof(type))) return;

    pthread_mutex_lock(&d->mu);
    if (strcmp(type, "ping") == 0) {
        char buf[512];
        uint32_t s = ++d->seq;
        int n = snprintf(buf, sizeof(buf),
                         "{\"v\":1,\"type\":\"tts.pong\",\"seq\":%u,\"session_id\":\"%s\",\"ts_ms\":%llu,"
                         "\"payload\":{\"ok\":true,\"worker_loaded\":%s,\"voice\":\"%s\",\"rate\":%.2f,\"muted\":%s,\"rss_mb\":%.2f,\"cache_hits\":%llu,\"uptime_ms\":%llu}}\n",
                         s, d->session_id, (unsigned long long)epoch_ms(),
                         d->engine.loaded ? "true" : "false", d->voice, d->rate, d->muted ? "true" : "false",
                         rss_mb(), (unsigned long long)d->engine.cache.hits,
                         (unsigned long long)(epoch_ms() - d->started_ms));
        if (is_bin) send_ndb2(reply_fd, ND_KIND_JSON_EVENT, 0, s, buf, (uint32_t)(n - 1));
        else send_all(reply_fd, buf, (size_t)n);
    } else if (strcmp(type, "stop") == 0) {
        char reason[64] = "stop";
        json_get_str(line, "reason", reason, sizeof(reason));
        daemon_stop_all_locked(d, reason);
    } else if (strcmp(type, "mute") == 0) {
        d->muted = true;
        daemon_stop_all_locked(d, "mute");
        daemon_emit_state(d, d->engine.loaded ? "ready" : "idle", "");
    } else if (strcmp(type, "unmute") == 0) {
        d->muted = false;
        daemon_emit_state(d, d->engine.loaded ? "ready" : "idle", "");
    } else if (strcmp(type, "set_voice") == 0) {
        char v[32] = "";
        if (json_get_str(line, "voice", v, sizeof(v)) && find_voice_def(v)) {
            snprintf(d->voice, sizeof(d->voice), "%s", find_voice_def(v)->id);
            daemon_emit_state(d, d->engine.loaded ? "ready" : "idle", "");
        } else {
            daemon_broadcast_ndjson(d, "tts.error", "{\"code\":\"bad_voice\",\"message\":\"unknown voice id\"}");
        }
    } else if (strcmp(type, "set_rate") == 0) {
        double r = 1.0;
        if (json_get_num(line, "rate", &r) && r >= 0.75 && r <= 1.75) {
            d->rate = clamp_rate(r);
            daemon_emit_state(d, d->engine.loaded ? "ready" : "idle", "");
        } else {
            daemon_broadcast_ndjson(d, "tts.error", "{\"code\":\"bad_rate\",\"message\":\"rate must be in [0.75, 1.75]\"}");
        }
    } else if (strcmp(type, "unload") == 0) {
        daemon_stop_all_locked(d, "unload");
        d->unload_req = true;
        pthread_cond_signal(&d->cv);
    } else if (strcmp(type, "quit") == 0) {
        daemon_stop_all_locked(d, "quit");
        daemon_emit_state(d, "unloaded", "\"stopping\":true");
        atomic_store_explicit(&d->stop_daemon, true, memory_order_release);
        pthread_cond_signal(&d->cv);
    } else if (strcmp(type, "speak") == 0) {
        if (d->muted) {
            daemon_broadcast_ndjson(d, "tts.error", "{\"code\":\"muted\",\"message\":\"TTS is muted\"}");
        } else {
            SpeakJob *job = (SpeakJob *)calloc(1, sizeof(*job));
            if (!json_get_str(line, "utterance_id", job->utterance_id, sizeof(job->utterance_id))) {
                snprintf(job->utterance_id, sizeof(job->utterance_id), "utt_%llu", (unsigned long long)(d->next_utt_num + 1));
            }
            if (!json_get_str(line, "voice", job->voice, sizeof(job->voice)) || !find_voice_def(job->voice)) {
                snprintf(job->voice, sizeof(job->voice), "%s", d->voice);
            }
            if (!json_get_str(line, "text", job->text, sizeof(job->text)) || job->text[0] == '\0') {
                free(job);
            } else {
                double r = d->rate, sd = 42.0;
                if (json_get_num(line, "rate", &r)) job->rate = clamp_rate(r);
                else job->rate = d->rate;
                if (json_get_num(line, "seed", &sd)) job->seed = (uint64_t)llround(sd);
                else job->seed = 42;
                job->utterance_num = ++d->next_utt_num;
                uint64_t g = atomic_load_explicit(&d->cancel_gen, memory_order_acquire);
                if (strstr(line, "\"interrupt\":true") || strstr(line, "\"interrupt\": true")) {
                    daemon_stop_all_locked(d, "barge_in");
                    g = atomic_load_explicit(&d->cancel_gen, memory_order_acquire);
                }
                job->gen = g;
                if (d->q_tail) { d->q_tail->next = job; d->q_tail = job; }
                else { d->q_head = d->q_tail = job; }
                pthread_cond_signal(&d->cv);
            }
        }
    }
    pthread_mutex_unlock(&d->mu);
}

static void send_ready_to(Daemon *d, int fd, bool is_bin) {
    char buf[1024];
    uint32_t s = ++d->seq;
    int n = snprintf(buf, sizeof(buf),
                     "{\"v\":1,\"type\":\"tts.ready\",\"seq\":%u,\"session_id\":\"%s\",\"ts_ms\":%llu,"
                     "\"payload\":{\"engine\":\"neutts-mini-1-native\",\"version\":\"2.0\",\"model_dir\":\"%s\","
                     "\"voice\":\"%s\",\"rate\":%.2f,\"muted\":%s,\"sample_rate\":24000,\"channels\":1,\"format\":\"s16le\","
                     "\"worker_loaded\":%s,\"shm_pcm\":\"%s\",\"bin_socket\":\"%s\",\"socket\":\"%s\",\"rss_mb\":%.2f,\"pid\":%d}}\n",
                     s, d->session_id, (unsigned long long)epoch_ms(), d->engine.model_dir, d->voice, d->rate,
                     d->muted ? "true" : "false", d->engine.loaded ? "true" : "false",
                     d->has_shm ? d->shm_name : "", d->bin_path, d->ndjson_path, rss_mb(), (int)getpid());
    if (fd < 0) fwrite(buf, 1, (size_t)n, stdout), fflush(stdout);
    else if (is_bin) send_ndb2(fd, ND_KIND_JSON_EVENT, 0, s, buf, (uint32_t)(n - 1));
    else send_all(fd, buf, (size_t)n);
}

static int run_daemon(Daemon *d, bool preload, bool warm_cache) {
    g_daemon = d;
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    signal(SIGPIPE, SIG_IGN);

    char err[256];
    if (d->shm_name[0]) {
        if (!shm_pcm_open(&d->shm, d->shm_name, true, err, sizeof(err))) {
            fprintf(stderr, "shm_pcm_open error: %s\n", err);
            return 1;
        }
        d->has_shm = true;
    }
    if (d->ndjson_path[0]) {
        d->ndjson_listen = unix_listen_private(d->ndjson_path, err, sizeof(err));
        if (d->ndjson_listen < 0) { fprintf(stderr, "%s\n", err); return 1; }
    }
    if (d->bin_path[0]) {
        d->bin_listen = unix_listen_private(d->bin_path, err, sizeof(err));
        if (d->bin_listen < 0) { fprintf(stderr, "%s\n", err); return 1; }
    }
    if (preload || warm_cache) {
        if (!engine_ensure_loaded(&d->engine, err, sizeof(err))) {
            fprintf(stderr, "preload error: %s\n", err);
            return 1;
        }
        if (warm_cache) warm_phrase_cache(&d->engine, d->voice);
    }
    d->last_active_ms = mono_ms();
    pthread_create(&d->worker, NULL, worker_thread_fn, d);
    send_ready_to(d, -1, false);

    while (!atomic_load_explicit(&d->stop_daemon, memory_order_relaxed)) {
        struct pollfd pfds[18];
        int map_kind[18];
        int map_slot[18];
        int nf = 0;
        if (d->ndjson_listen >= 0) { pfds[nf] = (struct pollfd){d->ndjson_listen, POLLIN, 0}; map_kind[nf] = 0; map_slot[nf++] = -1; }
        if (d->bin_listen >= 0) { pfds[nf] = (struct pollfd){d->bin_listen, POLLIN, 0}; map_kind[nf] = 1; map_slot[nf++] = -1; }
        for (int i = 0; i < 8; i++) {
            if (d->ndjson_clients[i] >= 0) { pfds[nf] = (struct pollfd){d->ndjson_clients[i], POLLIN, 0}; map_kind[nf] = 2; map_slot[nf++] = i; }
            if (d->bin_clients[i] >= 0) { pfds[nf] = (struct pollfd){d->bin_clients[i], POLLIN, 0}; map_kind[nf] = 3; map_slot[nf++] = i; }
        }
        int rc = poll(pfds, (nfds_t)nf, 100);
        if (rc <= 0) continue;

        for (int p = 0; p < nf; p++) {
            if (!(pfds[p].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            int k = map_kind[p];
            if (k == 0 || k == 1) {
                int cfd = accept(pfds[p].fd, NULL, NULL);
                if (cfd < 0) continue;
                int *arr = (k == 0) ? d->ndjson_clients : d->bin_clients;
                int slot = -1;
                for (int i = 0; i < 8; i++) if (arr[i] < 0) { slot = i; break; }
                if (slot < 0) { close(cfd); continue; }
                arr[slot] = cfd;
                pthread_mutex_lock(&d->mu);
                send_ready_to(d, cfd, k == 1);
                pthread_mutex_unlock(&d->mu);
            } else if (k == 2) {
                int slot = map_slot[p];
                int cfd = d->ndjson_clients[slot];
                char buf[8192];
                ssize_t nr = recv(cfd, buf, sizeof(buf) - 1, 0);
                if (nr <= 0) { close(cfd); d->ndjson_clients[slot] = -1; continue; }
                buf[nr] = '\0';
                char *ctx = NULL;
                for (char *ln = strtok_r(buf, "\n", &ctx); ln; ln = strtok_r(NULL, "\n", &ctx)) {
                    if (ln[0]) daemon_handle_json(d, ln, cfd, false);
                }
            } else if (k == 3) {
                int slot = map_slot[p];
                int cfd = d->bin_clients[slot];
                NdFrameHeader hdr;
                if (!recv_all(cfd, &hdr, sizeof(hdr)) || hdr.magic != ND_FRAME_MAGIC || hdr.payload_len > 65536) {
                    close(cfd); d->bin_clients[slot] = -1; continue;
                }
                uint8_t *pl = hdr.payload_len ? (uint8_t *)malloc(hdr.payload_len + 1) : NULL;
                if (hdr.payload_len && !recv_all(cfd, pl, hdr.payload_len)) {
                    free(pl); close(cfd); d->bin_clients[slot] = -1; continue;
                }
                if (hdr.kind == ND_KIND_JSON_EVENT && pl) {
                    pl[hdr.payload_len] = '\0';
                    daemon_handle_json(d, (const char *)pl, cfd, true);
                } else if (hdr.kind == ND_KIND_FAST_CMD && hdr.payload_len == sizeof(NdFastCmd) && pl) {
                    NdFastCmd cmd;
                    memcpy(&cmd, pl, sizeof(cmd));
                    if (cmd.opcode == ND_FAST_CMD_STOP || cmd.opcode == ND_FAST_CMD_TTS_STOP ||
                        cmd.opcode == ND_FAST_CMD_MUTE) {
                        pthread_mutex_lock(&d->mu);
                        if (cmd.opcode == ND_FAST_CMD_MUTE) d->muted = true;
                        daemon_stop_all_locked(d, cmd.opcode == ND_FAST_CMD_MUTE ? "mute" : "fast_stop");
                        pthread_mutex_unlock(&d->mu);
                    } else if (cmd.opcode == ND_FAST_CMD_UNMUTE) {
                        pthread_mutex_lock(&d->mu);
                        d->muted = false;
                        daemon_emit_state(d, d->engine.loaded ? "ready" : "idle", "");
                        pthread_mutex_unlock(&d->mu);
                    }
                } else if (hdr.kind == ND_KIND_TAKEOVER_ABORT) {
                    pthread_mutex_lock(&d->mu);
                    daemon_stop_all_locked(d, "takeover_abort");
                    pthread_mutex_unlock(&d->mu);
                }
                free(pl);
            }
        }
    }

    pthread_cond_broadcast(&d->cv);
    pthread_join(d->worker, NULL);
    for (int i = 0; i < 8; i++) {
        if (d->ndjson_clients[i] >= 0) close(d->ndjson_clients[i]);
        if (d->bin_clients[i] >= 0) close(d->bin_clients[i]);
    }
    if (d->ndjson_listen >= 0) { close(d->ndjson_listen); unlink(d->ndjson_path); }
    if (d->bin_listen >= 0) { close(d->bin_listen); unlink(d->bin_path); }
    if (d->has_shm) shm_pcm_close(&d->shm, true);
    engine_unload(&d->engine);
    return 0;
}

int main(int argc, char **argv) {
    const char *home = getenv("HOME");
    char default_model[512];
    snprintf(default_model, sizeof(default_model), "%s/models/neutts-mini-1", home ? home : "");
    const char *model_dir = getenv("NOCA_DIVE_TTS_MODEL_DIR");
    if (!model_dir || !model_dir[0]) model_dir = default_model;

    const char *voice = "amelia";
    const char *text = NULL;
    const char *out_wav = NULL;
    const char *ndjson_sock = "";
    const char *bin_sock = "";
    const char *shm_pcm = "";
    double rate = 1.0;
    uint64_t seed = 42;
    bool daemon_mode = false, preload = false, warm_cache = false, trim = true, bench = false;
    int idle_unload_ms = 60000;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--daemon") == 0) daemon_mode = true;
        else if (strcmp(a, "--preload") == 0) preload = true;
        else if (strcmp(a, "--warm-cache") == 0) warm_cache = true;
        else if (strcmp(a, "--no-trim") == 0) trim = false;
        else if (strcmp(a, "--bench") == 0) bench = true;
        else if (strcmp(a, "--model-dir") == 0 && i + 1 < argc) model_dir = argv[++i];
        else if (strcmp(a, "--voice") == 0 && i + 1 < argc) voice = argv[++i];
        else if (strcmp(a, "--text") == 0 && i + 1 < argc) text = argv[++i];
        else if (strcmp(a, "--out") == 0 && i + 1 < argc) out_wav = argv[++i];
        else if (strcmp(a, "--socket") == 0 && i + 1 < argc) ndjson_sock = argv[++i];
        else if (strcmp(a, "--bin-sock") == 0 && i + 1 < argc) bin_sock = argv[++i];
        else if (strcmp(a, "--shm-pcm") == 0 && i + 1 < argc) shm_pcm = argv[++i];
        else if (strcmp(a, "--rate") == 0 && i + 1 < argc) rate = clamp_rate(atof(argv[++i]));
        else if (strcmp(a, "--seed") == 0 && i + 1 < argc) seed = strtoull(argv[++i], NULL, 10);
        else if (strcmp(a, "--idle-unload-ms") == 0 && i + 1 < argc) idle_unload_ms = atoi(argv[++i]);
        else if (strcmp(a, "--threads") == 0 && i + 1 < argc) kernels_set_threads(atoi(argv[++i]));
        else if (strcmp(a, "--help") == 0 || strcmp(a, "-h") == 0) {
            printf("Usage:\n"
                   "  noca-neutts-native --text \"...\" --voice amelia|oscar --out out.wav [--seed 42] [--no-trim]\n"
                   "  noca-neutts-native --bench [--model-dir <dir>] [--warm-cache]\n"
                   "  noca-neutts-native --daemon [--socket <ndjson>] [--bin-sock <ndb2>] [--shm-pcm </nda_name>] [--preload] [--warm-cache] [--idle-unload-ms 60000]\n");
            return 0;
        }
    }

    if (daemon_mode) {
        Daemon d;
        memset(&d, 0, sizeof(d));
        engine_init(&d.engine, model_dir);
        d.ndjson_listen = -1;
        d.bin_listen = -1;
        for (int i = 0; i < 8; i++) { d.ndjson_clients[i] = -1; d.bin_clients[i] = -1; }
        if (!ndjson_sock[0] && !bin_sock[0]) {
            snprintf(d.ndjson_path, sizeof(d.ndjson_path), "%s/.local/state/noca-dive/run/tts.sock", home ? home : "");
        } else {
            snprintf(d.ndjson_path, sizeof(d.ndjson_path), "%s", ndjson_sock);
        }
        snprintf(d.bin_path, sizeof(d.bin_path), "%s", bin_sock);
        snprintf(d.shm_name, sizeof(d.shm_name), "%s", shm_pcm);
        d.started_ms = epoch_ms();
        snprintf(d.session_id, sizeof(d.session_id), "tts_nat_%llu", (unsigned long long)d.started_ms);
        snprintf(d.voice, sizeof(d.voice), "%s", find_voice_def(voice) ? find_voice_def(voice)->id : "amelia");
        d.rate = rate;
        d.idle_unload_ms = idle_unload_ms;
        atomic_init(&d.cancel_gen, 1);
        atomic_init(&d.stop_daemon, false);
        pthread_mutex_init(&d.mu, NULL);
        pthread_cond_init(&d.cv, NULL);
        return run_daemon(&d, preload, warm_cache);
    }

    Engine e;
    engine_init(&e, model_dir);
    char err[256] = "";
    if (bench) {
        double rss_idle = rss_mb();
        if (!engine_ensure_loaded(&e, err, sizeof(err))) { fprintf(stderr, "load failed: %s\n", err); return 1; }
        double rss_loaded = rss_mb();
        printf("LOAD_MS=%.2f RSS_IDLE_MB=%.2f RSS_LOADED_MB=%.2f\n", e.load_ms, rss_idle, rss_loaded);
        const char *cases[4][3] = {
            {"amelia", "p1", "Open my spreadsheet and bold the header row."},
            {"amelia", "p2", "Show me where to export a PDF."},
            {"oscar",  "p1", "Open my spreadsheet and bold the header row."},
            {"oscar",  "p2", "Show me where to export a PDF."},
        };
        for (int i = 0; i < 4; i++) {
            SynthMetrics m;
            if (!engine_synth(&e, cases[i][0], cases[i][2], seed, trim, true, NULL, 0, NULL, NULL, NULL, &m, err, sizeof(err))) {
                fprintf(stderr, "synth failed: %s\n", err); return 1;
            }
            printf("SYNTH %s_%s audio=%.1fms prefill=%.2fms gen=%.2fms dec=%.2fms ttfa=%.2fms total=%.2fms rtf=%.4f chunks=%u\n",
                   cases[i][0], cases[i][1], m.audio_ms, m.prefill_ms, m.gen_ms, m.decode_ms, m.ttfa_ms, m.total_ms, m.rtf, m.chunks);
        }
        if (warm_cache) warm_phrase_cache(&e, "amelia");
        SynthMetrics hm;
        engine_synth(&e, "amelia", "Open my spreadsheet and bold the header row.", seed, trim, true, NULL, 0, NULL, NULL, NULL, &hm, err, sizeof(err));
        printf("CACHE_HIT total=%.3fms audio=%.1fms hit=%s\n", hm.total_ms, hm.audio_ms, hm.cache_hit ? "true" : "false");
        engine_unload(&e);
        printf("RSS_AFTER_UNLOAD_MB=%.2f\n", rss_mb());
        return 0;
    }

    if (!text || !out_wav) {
        fprintf(stderr, "CLI mode requires --text \"...\" --out <file.wav>\n");
        return 1;
    }
    int16_t *pcm = NULL;
    SynthMetrics m;
    if (!engine_synth(&e, voice, text, seed, trim, false, NULL, 0, NULL, NULL, &pcm, &m, err, sizeof(err))) {
        fprintf(stderr, "{\"ok\":false,\"error\":\"%s\"}\n", err);
        engine_unload(&e);
        return 1;
    }
    bool w_ok = write_wav(out_wav, pcm, m.samples, 24000);
    free(pcm);
    double load_ms = e.load_ms;
    double rss_l = rss_mb();
    engine_unload(&e);
    if (!w_ok) { fprintf(stderr, "failed to write %s\n", out_wav); return 1; }
    printf("{\"ok\":true,\"out\":\"%s\",\"voice\":\"%s\",\"rate\":%.2f,\"sample_rate\":24000,\"channels\":1,\"format\":\"s16le\","
           "\"samples\":%zu,\"chunks\":%u,\"audio_ms\":%.2f,\"load_ms\":%.2f,\"prefill_ms\":%.2f,\"gen_ms\":%.2f,\"decode_ms\":%.2f,"
           "\"ttfa_ms\":%.2f,\"synth_ms\":%.2f,\"rtf\":%.4f,\"rss_mb_loaded\":%.2f,\"rss_mb_unloaded\":%.2f}\n",
           out_wav, voice, rate, m.samples, m.chunks, m.audio_ms, load_ms, m.prefill_ms, m.gen_ms, m.decode_ms,
           m.ttfa_ms, m.total_ms, m.rtf, rss_l, rss_mb());
    return 0;
}
