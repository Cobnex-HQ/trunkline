#ifndef TRUNKLINE_ANNEX_B_H
#define TRUNKLINE_ANNEX_B_H

#include <stdint.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// Find the final byte of a 00 00 01 delimiter. Both prefix lengths share
// this suffix. Callers supply two readable bytes immediately before cursor.
static inline const uint8_t *TrunklineAnnexBOne(const uint8_t *cursor, const uint8_t *end) {
#if defined(__aarch64__)
    const uint8x16_t zero = vdupq_n_u8(0);
    const uint8x16_t one = vdupq_n_u8(1);
    while (end - cursor >= 16) {
        uint8x16_t preceding = vorrq_u8(vld1q_u8(cursor - 2), vld1q_u8(cursor - 1));
        uint8x16_t match = vandq_u8(vceqq_u8(preceding, zero), vceqq_u8(vld1q_u8(cursor), one));
        if (vmaxvq_u8(match)) break;
        cursor += 16;
    }
#endif
    // Also handles short tails and architectures without NEON.
    while (cursor < end) {
        const uint8_t *found = memchr(cursor, 1, (size_t)(end - cursor));
        if (!found || (!found[-1] && !found[-2])) return found;
        cursor = found + 1;
    }
    return NULL;
}
#endif
