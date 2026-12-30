// Fixed original TimeBox helper only. No selectable address, payload or flash operation.
#include "probe.h"
#include <CommonCrypto/CommonDigest.h>
#include <stdio.h>
#include <string.h>

static const uint8_t digest[32] = {0x16, 0xe8, 0xf8, 0x8e, 0x37, 0xf9, 0x3f, 0x3a, 0x06, 0x1e, 0x6f,
                                   0x32, 0x53, 0xe4, 0xb4, 0xea, 0x7f, 0x7e, 0x9b, 0x57, 0xde, 0x26,
                                   0xa9, 0x3b, 0x4e, 0x9b, 0x0b, 0x9a, 0xce, 0x1a, 0xfa, 0x78};

static bool pinned(const uint8_t *image) {
    uint8_t hash[32];
    CC_SHA256(image, IMAGE_SIZE, hash);
    for (size_t i = IMAGE_SIZE; i < PADDED; ++i)
        if (image[i] != 0xff)
            return false;
    return memcmp(hash, digest, sizeof hash) == 0;
}

bool load_image(const char *path, uint8_t out[PADDED]) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        return false;
    }
    memset(out, 0xff, PADDED);
    bool ok =
        fread(out, 1, IMAGE_SIZE, f) == IMAGE_SIZE && fgetc(f) == EOF && !ferror(f) && pinned(out);
    fclose(f);
    if (!ok)
        fputs("Refusing file. Expected the original 51,596-byte AK_10XXC helper.\n", stderr);
    return ok;
}

// Only the unambiguous exact three-byte IDs from the two reviewed tables.
// Accept one chip and a zero-extended ID, with no density-only inference.
int capacity(const uint8_t r[8]) {
    const uint8_t suffix[] = {0, 1, 0, 0, 0};
    if (memcmp(r + 3, suffix, sizeof suffix))
        return 0;
    switch ((uint32_t)r[0] << 16 | (uint32_t)r[1] << 8 | r[2]) {
    case 0xef4017:
    case 0xc84017:
    case 0xc22017:
        return 8;
    case 0xef4018:
    case 0xc84018:
        return 16;
    default:
        return 0;
    }
}

static void le32(uint8_t *p, unsigned value) {
    for (unsigned i = 0; i < 4; ++i)
        p[i] = (uint8_t)(value >> (i * 8));
}

bool identify(Link *link, uint8_t image[PADDED], uint8_t reply[8]) {
    if (!pinned(image))
        return false;
    uint8_t buf[BLOCK];
    for (unsigned pass = 0; pass < 2; ++pass) {
        for (unsigned pos = 0; pos < PADDED; pos += BLOCK) {
            unsigned len = PADDED - pos < BLOCK ? PADDED - pos : BLOCK;
            uint8_t cdb[16] = {0xf1, pass ? 0x7f : 0x3f};
            le32(cdb + 5, BASE + pos);
            le32(cdb + 9, len);
            cdb[13] = pass ? (pos ? 0 : 0x88) : 0x68;
            if (!pass)
                memcpy(buf, image + pos, len);
            else
                memset(buf, 0, len);
            if (!link->transfer(link->state, cdb, pass == 1, buf, len))
                return false;
            if (pass && memcmp(buf, image + pos, len))
                return false;
        }
    }
    // The DLL omits the last partial block during readback. Require it above.
    const uint8_t start[16] = {0xf1, 0x9f, 0, 0, 0, 0, 0, 0x80};
    if (!link->transfer(link->state, start, false, NULL, 0))
        return false;
    if (!link->wait_helper(link->state))
        return false;

    // Select SPI, with the erase flag and all unused fields clear.
    const uint8_t select_spi[16] = {0xf1, 0x83, 0, 0, 0, 1};
    const uint8_t query[16] = {0xf1, 0x84, 0, 0, 0, 0xfe, 0, 0, 0, 0xfe};
    if (!link->transfer(link->state, select_spi, false, NULL, 0))
        return false;
    uint8_t again[8] = {0};
    if (!link->transfer(link->state, query, true, reply, 8) ||
        !link->transfer(link->state, query, true, again, 8))
        return false;
    return !memcmp(reply, again, 8);
}
