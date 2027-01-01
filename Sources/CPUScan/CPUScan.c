#include "CPUScan.h"

#if defined(__ARM_FEATURE_SHA2)
#include <arm_neon.h>

// Four interleaved nonces keep the SHA units busy.
#define LANES 4
#define EACH for (int j = 0; j < LANES; j++)
#define UNROLL _Pragma("clang loop unroll(full)")

static const uint32_t K[64] = {
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
static const uint32_t INITIAL[8] = {
0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};

__attribute__((always_inline)) static inline void
compress(uint32x4_t abcd[LANES], uint32x4_t efgh[LANES], uint32x4_t w[LANES][4]) {
    uint32x4_t a[LANES], e[LANES];
    EACH { a[j] = abcd[j]; e[j] = efgh[j]; }
    UNROLL for (int i = 0; i < 16; i++) {
        const uint32x4_t k = vld1q_u32(K + 4 * i);
        UNROLL EACH {
            const uint32x4_t input = vaddq_u32(w[j][i & 3], k), before = a[j];
            if (i < 12)
                w[j][i & 3] = vsha256su1q_u32(vsha256su0q_u32(w[j][i & 3], w[j][(i + 1) & 3]),
                                              w[j][(i + 2) & 3], w[j][(i + 3) & 3]);
            a[j] = vsha256hq_u32(before, e[j], input);
            e[j] = vsha256h2q_u32(e[j], before, input);
        }
    }
    EACH { abcd[j] = vaddq_u32(abcd[j], a[j]); efgh[j] = vaddq_u32(efgh[j], e[j]); }
}

bool cpuscan_available(void) { return true; }

uint32_t cpuscan(const uint32_t mid[8], const uint32_t tail[3], uint32_t start,
                 uint32_t count, uint32_t top, uint32_t *found, uint32_t limit) {
    const uint32x4_t mid0 = vld1q_u32(mid), mid1 = vld1q_u32(mid + 4);
    const uint32x4_t init0 = vld1q_u32(INITIAL), init1 = vld1q_u32(INITIAL + 4);
    const uint32x4_t head = {tail[0], tail[1], tail[2], 0};
    const uint32x4_t padding = {0x80000000, 0, 0, 0}, zero = {0, 0, 0, 0};
    const uint32x4_t length80 = {0, 0, 0, 640}, length32 = {0, 0, 0, 256};
    uint32_t hits = 0;
    for (uint32_t i = 0; i < count; i += LANES) {
        uint32x4_t w[LANES][4], a[LANES], e[LANES];
        EACH {
            w[j][0] = vsetq_lane_u32(start + i + (uint32_t)j, head, 3);
            w[j][1] = padding; w[j][2] = zero; w[j][3] = length80;
            a[j] = mid0; e[j] = mid1;
        }
        compress(a, e, w);
        EACH {
            w[j][0] = a[j]; w[j][1] = e[j]; w[j][2] = padding; w[j][3] = length32;
            a[j] = init0; e[j] = init1;
        }
        compress(a, e, w);
        EACH {
            const uint32_t lane = i + (uint32_t)j;
            if (__builtin_bswap32(vgetq_lane_u32(e[j], 3)) <= top && lane < count && hits < limit)
                found[hits++] = start + lane;
        }
    }
    return hits;
}

#else

bool cpuscan_available(void) { return false; }
uint32_t cpuscan(const uint32_t mid[8], const uint32_t tail[3], uint32_t start,
                 uint32_t count, uint32_t top, uint32_t *found, uint32_t limit) { return 0; }

#endif
