#include "ipc.h"

#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

bool shm_pcm_open(ShmPcmRing *r, const char *name, bool create, char *err, size_t err_sz) {
    memset(r, 0, sizeof(*r));
    r->fd = -1;
    if (!name || name[0] != '/' || strlen(name) >= 31) {
        snprintf(err, err_sz, "invalid SHM name (must start with '/' and be <31 bytes on macOS)");
        return false;
    }
    size_t total = sizeof(NdShmPcmHeader) + ND_TTS_RING_BYTES;
    int flags = create ? (O_RDWR | O_CREAT) : O_RDWR;
    int fd = shm_open(name, flags, 0600);
    if (fd < 0) {
        snprintf(err, err_sz, "shm_open(%s) failed: %s", name, strerror(errno));
        return false;
    }
    if (create) {
        if (ftruncate(fd, (off_t)total) != 0) {
            close(fd);
            snprintf(err, err_sz, "ftruncate(%s) failed: %s", name, strerror(errno));
            return false;
        }
        fchmod(fd, 0600);
    }
    void *base = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (base == MAP_FAILED) {
        close(fd);
        snprintf(err, err_sz, "mmap(%s) failed: %s", name, strerror(errno));
        return false;
    }
    r->fd = fd;
    strncpy(r->name, name, sizeof(r->name) - 1);
    r->base = (uint8_t *)base;
    r->total_size = total;
    r->hdr = (NdShmPcmHeader *)base;
    r->ring = r->base + sizeof(NdShmPcmHeader);
    r->capacity = ND_TTS_RING_BYTES;

    if (create) {
        r->hdr->magic = ND_SHM_PCM_MAGIC;
        r->hdr->version = ND_PROTO_VERSION;
        r->hdr->sample_rate = ND_TTS_SAMPLE_RATE;
        r->hdr->channels = ND_TTS_CHANNELS;
        r->hdr->format = ND_PCM_FMT_S16LE;
        r->hdr->capacity_bytes = ND_TTS_RING_BYTES;
        r->hdr->reserved0 = 0;
        atomic_store_explicit(&r->hdr->write_pos, 0, memory_order_release);
        atomic_store_explicit(&r->hdr->read_pos, 0, memory_order_release);
        atomic_store_explicit(&r->hdr->generation, 1, memory_order_release);
    }
    return true;
}

void shm_pcm_close(ShmPcmRing *r, bool unlink_name) {
    if (!r) return;
    if (r->base && r->total_size > 0) munmap(r->base, r->total_size);
    if (r->fd >= 0) close(r->fd);
    if (unlink_name && r->name[0] != '\0') shm_unlink(r->name);
    memset(r, 0, sizeof(*r));
    r->fd = -1;
}

uint64_t shm_pcm_bump_gen(ShmPcmRing *r) {
    if (!r || !r->hdr) return 0;
    uint64_t g = atomic_fetch_add_explicit(&r->hdr->generation, 1, memory_order_acq_rel) + 1;
    uint64_t w = atomic_load_explicit(&r->hdr->write_pos, memory_order_acquire);
    atomic_store_explicit(&r->hdr->read_pos, w, memory_order_release);
    return g;
}

bool shm_pcm_write(ShmPcmRing *r, uint64_t gen, const uint8_t *bytes, uint32_t byte_len) {
    if (!r || !r->hdr || byte_len == 0 || byte_len > r->capacity) return false;
    if (atomic_load_explicit(&r->hdr->generation, memory_order_acquire) != gen) return false;

    uint64_t w = atomic_load_explicit(&r->hdr->write_pos, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&r->hdr->read_pos, memory_order_acquire);
    uint64_t used = w - rd;
    if (used + byte_len > r->capacity) return false;

    uint32_t mask = r->capacity - 1;
    uint32_t off = (uint32_t)(w & mask);
    uint32_t first = r->capacity - off;
    if (first >= byte_len) {
        memcpy(r->ring + off, bytes, byte_len);
    } else {
        memcpy(r->ring + off, bytes, first);
        memcpy(r->ring, bytes + first, byte_len - first);
    }
    atomic_store_explicit(&r->hdr->write_pos, w + byte_len, memory_order_release);
    return true;
}

static bool mkdir_p_0700(const char *path) {
    char tmp[1024];
    snprintf(tmp, sizeof(tmp), "%s", path);
    char *dir = dirname(tmp);
    char cur[1024] = "";
    for (const char *p = dir; *p;) {
        const char *slash = strchr(p, '/');
        size_t n = slash ? (size_t)(slash - p) : strlen(p);
        if (n > 0) {
            strncat(cur, "/", sizeof(cur) - strlen(cur) - 1);
            strncat(cur, p, n < sizeof(cur) - strlen(cur) - 1 ? n : sizeof(cur) - strlen(cur) - 1);
            mkdir(cur, 0700);
        } else if (cur[0] == '\0') {
            strncpy(cur, "", sizeof(cur));
        }
        if (!slash) break;
        p = slash + 1;
    }
    chmod(dir, 0700);
    return true;
}

int unix_listen_private(const char *socket_path, char *err, size_t err_sz) {
    struct sockaddr_un addr;
    if (strlen(socket_path) >= sizeof(addr.sun_path)) {
        snprintf(err, err_sz, "socket path too long: %s", socket_path);
        return -1;
    }
    mkdir_p_0700(socket_path);
    unlink(socket_path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        snprintf(err, err_sz, "socket() failed: %s", strerror(errno));
        return -1;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, socket_path, sizeof(addr.sun_path) - 1);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        snprintf(err, err_sz, "bind(%s) failed: %s", socket_path, strerror(errno));
        return -1;
    }
    chmod(socket_path, 0600);
    if (listen(fd, 8) != 0) {
        close(fd);
        unlink(socket_path);
        snprintf(err, err_sz, "listen(%s) failed: %s", socket_path, strerror(errno));
        return -1;
    }
    return fd;
}

bool send_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return true;
}

bool recv_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = recv(fd, p, len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += (size_t)n;
        len -= (size_t)n;
    }
    return true;
}

bool send_ndb2(int fd, uint16_t kind, uint16_t flags, uint32_t seq, const void *payload, uint32_t payload_len) {
    NdFrameHeader hdr = {
        .magic = ND_FRAME_MAGIC,
        .kind = kind,
        .flags = flags,
        .payload_len = payload_len,
        .seq = seq,
    };
    if (!send_all(fd, &hdr, sizeof(hdr))) return false;
    if (payload_len > 0 && payload) return send_all(fd, payload, payload_len);
    return true;
}

bool send_ndb2_pcm(int fd, uint16_t kind, uint32_t seq, const NdPcmHeader *ph, const void *pcm_bytes) {
    uint32_t total = (uint32_t)sizeof(NdPcmHeader) + (pcm_bytes ? ph->byte_len : 0);
    NdFrameHeader hdr = {
        .magic = ND_FRAME_MAGIC,
        .kind = kind,
        .flags = ND_FLAG_RAW_BINARY,
        .payload_len = total,
        .seq = seq,
    };
    if (!send_all(fd, &hdr, sizeof(hdr))) return false;
    if (!send_all(fd, ph, sizeof(*ph))) return false;
    if (pcm_bytes && ph->byte_len > 0) return send_all(fd, pcm_bytes, ph->byte_len);
    return true;
}
