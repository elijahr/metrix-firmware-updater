/* Host-side fragmentation test harness (compiled with host cc, no ESP-IDF). */
#include "main/spp_frag.h"

#include <stdio.h>
#include <string.h>

static void print_hex_pkt(const uint8_t *pkt, size_t len, void *ctx) {
    const char *label = (const char *)ctx;
    printf("%s:", label);
    for (size_t i = 0; i < len; i++) {
        printf("%02x", pkt[i]);
    }
    printf("\n");
}

int main(void) {
    const char *v1 = "{\"v\":\"2.2.0\"}*Received firmware file size 196608 bytes.*";
    const char *v2 = "ACK04*";
    const char *v3 = "abcdefghijklmnopqrstuvwxyz*";

    if (spp_fragment_encode((const uint8_t *)v1, strlen(v1), 23, print_hex_pkt, "V1") <= 1) {
        fprintf(stderr, "FAIL: V1 expected multi-fragment at MTU=23\n");
        return 1;
    }
    if (spp_fragment_encode((const uint8_t *)v2, strlen(v2), 23, print_hex_pkt, "V2") != 1) {
        fprintf(stderr, "FAIL: V2 expected single packet at MTU=23\n");
        return 1;
    }
    if (spp_fragment_encode((const uint8_t *)v3, strlen(v3), 23, print_hex_pkt, "V3") != 2) {
        fprintf(stderr, "FAIL: V3 expected 2 fragments at MTU=23\n");
        return 1;
    }
    return 0;
}
