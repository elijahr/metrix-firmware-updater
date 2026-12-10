#ifndef METRIX_SPP_FRAG_H
#define METRIX_SPP_FRAG_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef void (*spp_emit_pkt_fn)(const uint8_t *pkt, size_t len, void *ctx);

/**
 * Encode an outgoing ABF2 message per ESP32 firmware rule (design §6.2):
 *   - If len <= mtu - 3: emit single unfragmented packet.
 *   - Else: split into payload chunks <= mtu - 7, prefixed by
 *     ['#', '#', total_count, 1-based_index].
 */
static inline int spp_fragment_encode(const uint8_t *msg, size_t len,
                                      uint16_t mtu, spp_emit_pkt_fn emit, void *ctx) {
    if (len == 0 || !emit) {
        return 0;
    }
    if (mtu < 23) {
        mtu = 23;
    }
    size_t single_max = (size_t)mtu - 3U;
    if (len <= single_max) {
        emit(msg, len, ctx);
        return 1;
    }
    uint8_t pkt[520];
    size_t chunk_max = (size_t)mtu - 7U;
    if (chunk_max > sizeof(pkt) - 4U) {
        chunk_max = sizeof(pkt) - 4U;
    }
    size_t total = (len + chunk_max - 1U) / chunk_max;
    if (total > 255U) {
        return -1;
    }
    size_t off = 0;
    uint8_t idx = 1;
    while (off < len) {
        size_t take = len - off;
        if (take > chunk_max) {
            take = chunk_max;
        }
        pkt[0] = 0x23U; /* '#' */
        pkt[1] = 0x23U; /* '#' */
        pkt[2] = (uint8_t)total;
        pkt[3] = idx;
        memcpy(pkt + 4, msg + off, take);
        emit(pkt, take + 4U, ctx);
        off += take;
        idx++;
    }
    return (int)total;
}

#endif /* METRIX_SPP_FRAG_H */
