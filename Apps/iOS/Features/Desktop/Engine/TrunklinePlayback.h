#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// One Opus producer and one SDL consumer. Power-of-two storage keeps wrap
// correct even when the monotonic unsigned byte counters overflow.
enum { TLStorage = 65536 };
typedef struct {
    _Atomic uint32_t written, read;
    uint32_t limit;
    unsigned char bytes[TLStorage];
} TLPCM;

static inline void TLReset(TLPCM *q, uint32_t limit) {
    atomic_init(&q->read, 0);
    atomic_init(&q->written, 0);
    q->limit = limit < TLStorage ? limit : TLStorage;
}

static inline bool TLWrite(TLPCM *q, const void *pcm, uint32_t n) {
    uint32_t w = atomic_load_explicit(&q->written, memory_order_relaxed);
    uint32_t used = w - atomic_load_explicit(&q->read, memory_order_acquire);
    if (n > q->limit - used) return false;
    uint32_t at = w % TLStorage, first = TLStorage - at;
    if (first > n) first = n;
    memcpy(q->bytes + at, pcm, first);
    memcpy(q->bytes, (const unsigned char *)pcm + first, n - first);
    atomic_store_explicit(&q->written, w + n, memory_order_release);
    return true;
}

static inline uint32_t TLRead(TLPCM *q, unsigned char *out, uint32_t n) {
    uint32_t r = atomic_load_explicit(&q->read, memory_order_relaxed);
    uint32_t available = atomic_load_explicit(&q->written, memory_order_acquire) - r;
    uint32_t take = available < n ? available : n;
    uint32_t at = r % TLStorage, first = TLStorage - at;
    if (first > take) first = take;
    memcpy(out, q->bytes + at, first);
    memcpy(out + first, q->bytes, take - first);
    memset(out + take, 0, n - take);
    atomic_store_explicit(&q->read, r + take, memory_order_release);
    return take;
}

// A gap followed by a burst benefits from one frame of jitter protection.
// Let it expire on stable links and drain immediately on slow displays.
static inline int TLFrameBudget(int depth, bool paced, double interval, int fps, int *protection) {
    if (!paced || fps <= 0 || interval <= 0 || interval * fps > 1.11) {
        *protection = 0;
    } else if (depth == 0) {
        *protection = fps / 2;
    } else if (*protection > 0) {
        --*protection;
    }
    if (depth > 1 && *protection > 0) --depth;
    return depth > 4 ? 4 : depth;
}

void *TLFrameAllocate(size_t length);
