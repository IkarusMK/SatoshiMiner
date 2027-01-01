#ifndef CPUSCAN_H
#define CPUSCAN_H

#include <stdbool.h>
#include <stdint.h>

/// Does this processor have SHA-256 instructions?
bool cpuscan_available(void);

/// Checks `count` nonces from `start` (counted like on the GPU).
/// `mid`: state after the first 64 bytes, `tail`: the three words before the nonce.
/// Writes at most `limit` hits to `found` and returns their number.
uint32_t cpuscan(const uint32_t mid[8], const uint32_t tail[3], uint32_t start,
                 uint32_t count, uint32_t top, uint32_t *found, uint32_t limit);

#endif
