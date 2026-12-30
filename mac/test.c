// Fake only the USB library boundary. No libusb library linked and no macOS USB access.
#include "probe.h"
#include <assert.h>
#include <libusb.h>
#include <stdio.h>
#include <string.h>

enum Fault {
    OK,
    BUSY,
    WRONG,
    EXTRA,
    BAD_SIGNATURE,
    BAD_CSW,
    SHORT,
    BAD_TAIL,
    NO_RETURN,
    MOVED,
    UNSTABLE,
    NOT_READY,
    BAD_TAG,
    RESIDUE,
    STALE,
    CAP_FAIL, CLAIM_FAIL, WRONG_BUS, BAD_ACTIVE, HELPER_CLAIM_FAIL
};
static bool print_trace;
static struct {
    enum Fault fault;
    uint8_t ram[PADDED], tag[4], cmd[16], type, id[8];
    unsigned writes, reads, queries, starts, mode, size, offset, arrivals;
    bool data, helper, claimed, captured;
    unsigned captures, restores;
} model;
static uint8_t handle, device, context;
static struct libusb_endpoint_descriptor eps[3] = {{.bEndpointAddress = 3, .bmAttributes = 2},
                                                   {.bEndpointAddress = 0x82, .bmAttributes = 2},
                                                   {.bEndpointAddress = 0x81, .bmAttributes = 3}};
static struct libusb_interface_descriptor desc = {
    .bInterfaceClass = 8, .bInterfaceSubClass = 6, .bInterfaceProtocol = 0x50, .endpoint = eps};
static struct libusb_interface interface = {.altsetting = &desc, .num_altsetting = 1};
static struct libusb_config_descriptor cfg = {
    .bNumInterfaces = 1, .bConfigurationValue = 1, .interface = &interface};
int mock_sleep(unsigned int us) {
    assert(us > 0);
    return 0;
}
int libusb_init_context(libusb_context **c, const struct libusb_init_option *o, int n) {
    assert(!o && n == 0);
    *c = (void *)&context;
    return 0;
}
void libusb_exit(libusb_context *c) {
    assert(c == (void *)&context && !model.claimed && !model.captured);
    assert(model.captures == model.restores);
}
ssize_t libusb_get_device_list(libusb_context *c, libusb_device ***out) {
    (void)c;
    static libusb_device *list[3] = {(void *)&device, (void *)&device, NULL};
    *out = list;
    if (model.starts) {
        model.arrivals++;
        if (model.fault == NO_RETURN)
            return 0;
        model.helper = model.fault != STALE || model.arrivals > 2;
    }
    return model.fault == EXTRA ? 2 : 1;
}
void libusb_free_device_list(libusb_device **d, int unref) {
    (void)d;
    assert(unref);
}
int libusb_get_device_descriptor(libusb_device *d, struct libusb_device_descriptor *out) {
    (void)d;
    *out = (struct libusb_device_descriptor){.idVendor = 0x04d6,
                                             .idProduct = model.helper ? 0xe101 : 0x038e,
                                             .bcdDevice = model.fault == WRONG ? 0x0200 : 0x0100,
                                             .bcdUSB = model.helper ? 0x0200 : 0x0110,
                                             .bNumConfigurations = 1,
                                             .bMaxPacketSize0 = 64};
    return 0;
}
int libusb_get_port_numbers(libusb_device *d, uint8_t *ports, int n) {
    (void)d;
    assert(n > 0);
    ports[0] = (model.fault == MOVED && model.helper) ? 2 : 1;
    return 1;
}
uint8_t libusb_get_bus_number(libusb_device *d) {
    (void)d;
    return model.fault == WRONG_BUS ? 1 : 2;
}
int libusb_get_active_config_descriptor(libusb_device *d, struct libusb_config_descriptor **out) {
    (void)d;
    desc.bNumEndpoints = model.helper ? 2 : 3;
    *out = &cfg;
    return 0;
}
void libusb_free_config_descriptor(struct libusb_config_descriptor *d) { assert(d == &cfg); }
int libusb_open(libusb_device *d, libusb_device_handle **h) {
    assert(d == (void *)&device);
    *h = (void *)&handle;
    return 0;
}
void libusb_close(libusb_device_handle *h) { assert(h == (void *)&handle); }
int libusb_kernel_driver_active(libusb_device_handle *h, int n) {
    (void)h;
    assert(!n);
#ifdef TIMEBOX_CAPTURE
    return model.fault == BAD_ACTIVE ? LIBUSB_ERROR_OTHER : 1;
#else
    return model.fault == BUSY;
#endif
}
#ifdef TIMEBOX_CAPTURE
int libusb_detach_kernel_driver(libusb_device_handle *h, int n) {
    assert(h == (void *)&handle && !n && !model.captured && !model.claimed);
    assert(model.fault != WRONG_BUS && model.fault != WRONG && model.fault != EXTRA);
    if (model.fault == CAP_FAIL)
        return LIBUSB_ERROR_ACCESS;
    model.captured = true;
    ++model.captures;
    return 0;
}
int libusb_attach_kernel_driver(libusb_device_handle *h, int n) {
    assert(h == (void *)&handle && !n && model.captured && !model.claimed);
    model.captured = false;
    ++model.restores;
    return 0;
}
#endif
int libusb_claim_interface(libusb_device_handle *h, int n) {
    (void)h;
    assert(!n && !model.claimed);
#ifdef TIMEBOX_CAPTURE
    assert(model.captured);
    if (model.fault == BUSY || model.fault == CLAIM_FAIL ||
        (model.helper && model.fault == HELPER_CLAIM_FAIL))
        return LIBUSB_ERROR_BUSY;
#endif
    model.claimed = true;
    return 0;
}
int libusb_release_interface(libusb_device_handle *h, int n) {
    (void)h;
    assert(!n && model.claimed);
    model.claimed = false;
    return 0;
}
const char *libusb_error_name(int code) {
    (void)code;
    return "mock";
}
static unsigned get(const uint8_t *p) {
    return p[0] | p[1] << 8 | p[2] << 16 | (unsigned)p[3] << 24;
}
int libusb_bulk_transfer(libusb_device_handle *h, uint8_t ep, uint8_t *p, int n, int *done,
                         unsigned int timeout) {
    assert(h == (void *)&handle && model.claimed && timeout);
    *done = n;
    if (!model.type) {
        assert(ep == 3 && n == 31 && !memcmp(p, "USBC", 4) && !p[13]);
        memcpy(model.tag, p + 4, 4);
        model.size = get(p + 8);
        model.data = model.size != 0;
        const uint8_t *c = p + 15;
        if (c[0] == 0x12) {
            assert(!model.helper && !model.writes && p[14] == 6 && model.size == 36 &&
                   p[12] == 128);
            model.type = 0x12;
            return 0;
        }
        assert(p[14] == 16 && c[0] == 0xf1);
        model.type = c[1];
        if (print_trace && model.fault == OK) {
            printf("mock-cdb ");
            for (int i = 0; i < 16; ++i)
                printf("%02x", c[i]);
            putchar('\n');
        }
        if (!model.helper) {
            model.offset = get(c + 5) - BASE;
            assert(model.offset <= PADDED && model.size <= PADDED - model.offset);
            assert(get(c + 9) == model.size);
            if (model.type == 0x3f) {
                assert(!model.reads && model.offset == model.writes * BLOCK && !p[12] &&
                       c[13] == 0x68);
                model.writes++;
            } else if (model.type == 0x7f) {
                assert(model.writes == 13 && model.offset == model.reads * BLOCK && p[12] == 128);
                assert(c[13] == (model.reads ? 0 : 0x88));
                model.reads++;
            } else {
                assert(model.type == 0x9f && !model.size && !model.offset && model.reads == 13);
                model.starts++;
            }
        } else if (model.type == 0x83) {
            assert(!model.mode && !model.size && get(c + 5) == 1 && get(c + 9) == 0);
            model.mode++;
        } else {
            assert(model.type == 0x84 && model.mode == 1 && model.size == 8 && p[12] == 128);
            assert(get(c + 5) == 254 && get(c + 9) == 254);
        }
    } else if (model.data) {
        assert((unsigned)n == model.size);
        if (model.type == 0x12) {
            memset(p, 0, 36);
            if (model.fault != BAD_SIGNATURE)
                memcpy(p + 8, "FDISK   UNIVERSAL       6168", 28);
        } else if (model.type == 0x3f) {
            assert(ep == 3 && n == (model.writes == 13 ? 2496 : BLOCK));
            memcpy(model.ram + model.offset, p, n);
            if (model.fault == SHORT)
                --*done;
        } else if (model.type == 0x7f) {
            assert(ep == 0x82 && n == (model.reads == 13 ? 2496 : BLOCK));
            memcpy(p, model.ram + model.offset, n);
            if (model.fault == BAD_TAIL && model.reads == 13)
                p[2443] ^= 1;
        } else {
            assert(ep == 0x82 && model.type == 0x84 && ++model.queries <= 2);
            memcpy(p, model.id, 8);
            if (model.fault == UNSTABLE && model.queries == 2)
                p[2] ^= 1;
        }
        model.data = false;
    } else {
        assert(ep == 0x82 && n == 13);
        memcpy(p, "USBS", 4);
        memcpy(p + 4, model.tag, 4);
        memset(p + 8, 0, 5);
        if (model.fault == BAD_TAG)
            p[4] ^= 1;
        if (model.fault == BAD_CSW)
            p[0] = 0;
        if (model.fault == RESIDUE)
            p[8] = 1;
        if (model.fault == NOT_READY)
            p[12] = 1;
        model.type = 0;
    }
    return 0;
}

int main(int argc, char **argv) {
    uint8_t image[PADDED], reply[8];
    assert((argc == 2 || argc == 3) && load_image(argv[1], image));
    print_trace = argc == 3 && !strcmp(argv[2], "--trace");
#ifdef TIMEBOX_CAPTURE
    int last = HELPER_CLAIM_FAIL;
#else
    int last = STALE;
#endif
    for (int i = OK; i <= last; i++) {
        memset(&model, 0, sizeof model);
        model.fault = i;
        memcpy(model.id, (uint8_t[]){0xef, 0x40, i == OK ? 0x17 : 0x18, 0, 1, 0, 0, 0}, 8);
        bool success = usb_identify(image, reply);
        if (i >= CAP_FAIL && i < HELPER_CLAIM_FAIL)
            assert(!model.writes && !model.starts);
        if (i == HELPER_CLAIM_FAIL)
            assert(!model.mode && model.restores == 2);
        assert(success == (i == OK || i == STALE));
        if (success) {
            assert(model.queries == 2 && model.starts == 1 && !memcmp(model.ram, image, PADDED));
            assert(capacity(reply) == (i == OK ? 8 : 16));
        }
        if (i >= BUSY && i <= BAD_TAIL)
            assert(!model.starts);
        if (i >= BUSY && i <= BAD_CSW)
            assert(!model.writes);
        if (i == NO_RETURN || i == MOVED)
            assert(!model.mode);
    }
    assert(capacity((uint8_t[8]){0xef, 0x40, 0x18, 0, 2}) == 0);
    assert(capacity((uint8_t[8]){0xff, 0xff, 0xff, 0, 1}) == 0);
    assert(capacity((uint8_t[8]){0xef, 0x60, 0x18, 0, 1}) == 0);
    image[0] ^= 1;
    Link none = {0};
    assert(!identify(&none, image, reply));
    printf("PASS simulated USB, two capacities, %d failure cases, ID and helper validation.\n", last-1);
}
