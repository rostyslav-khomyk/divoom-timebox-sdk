#ifndef TIMEBOX_PROBE_H
#define TIMEBOX_PROBE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum { IMAGE_SIZE = 51596, PADDED = 51648, BLOCK = 4096, BASE = 0x800000 };
typedef struct {
    void *state;
    bool (*transfer)(void *state, const uint8_t cdb[16], bool input, uint8_t *buffer,
                     size_t length);
    bool (*wait_helper)(void *state);
} Link;
bool load_image(const char *path, uint8_t out[PADDED]);
bool identify(Link *link, uint8_t image[PADDED], uint8_t reply[8]);
int capacity(const uint8_t reply[8]);
bool usb_identify(uint8_t image[PADDED], uint8_t reply[8]);
#endif
