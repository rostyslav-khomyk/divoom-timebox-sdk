// The default build never requests capture. Only the dedicated Mac build may do so.
#include "probe.h"
#include <libusb.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    libusb_context *ctx;
    libusb_device_handle *dev;
    uint8_t in, out, bus, ports[8];
    int depth;
    uint32_t tag;
#ifdef TIMEBOX_CAPTURE
    bool captured;
#endif
} USB;

#ifdef TIMEBOX_CAPTURE
static void restore(USB *u, libusb_device_handle *dev) {
    if (!u->captured)
        return;
    int rc = libusb_attach_kernel_driver(dev, 0);
    u->captured = false;
    fprintf(stderr, "Return USB to macOS: %s\n", libusb_error_name(rc));
}
#endif

static void release(USB *u) {
    if (u->dev) {
        libusb_release_interface(u->dev, 0);
#ifdef TIMEBOX_CAPTURE
        restore(u, u->dev);
#endif
        libusb_close(u->dev);
        u->dev = NULL;
    }
}

static bool exact(USB *u, uint8_t ep, uint8_t *buf, int n) {
    int done = 0;
    int rc = libusb_bulk_transfer(u->dev, ep, buf, n, &done, 3000);
    if (rc || done != n) {
        fprintf(stderr, "USB transfer stopped (%s, %d/%d bytes).\n", libusb_error_name(rc), done,
                n);
        return false;
    }
    return true;
}

static bool transaction(USB *u, const uint8_t *cdb, uint8_t cdb_len, bool input, uint8_t *buffer,
                        uint32_t n) {
    uint8_t cbw[31] = {'U', 'S', 'B', 'C'}, csw[13];
    uint32_t tag = ++u->tag;
    for (unsigned i = 0; i < 4; ++i) {
        cbw[4 + i] = (uint8_t)(tag >> (8 * i));
        cbw[8 + i] = (uint8_t)(n >> (8 * i));
    }
    cbw[12] = input ? 0x80 : 0;
    cbw[14] = cdb_len;
    memcpy(cbw + 15, cdb, cdb_len);
    if (!exact(u, u->out, cbw, 31))
        return false;
    if (n && !exact(u, input ? u->in : u->out, buffer, (int)n))
        return false;
    if (!exact(u, u->in, csw, 13))
        return false;
    return !memcmp(csw, "USBS", 4) && !memcmp(csw + 4, cbw + 4, 4) &&
           !memcmp(csw + 8, (uint8_t[5]){0}, 5);
}

static bool transfer(void *ctx, const uint8_t cdb[16], bool input, uint8_t *buffer, size_t n) {
    if (n > BLOCK)
        return false;
    return transaction(ctx, cdb, 16, input, buffer, (uint32_t)n);
}

static bool layout(USB *u, libusb_device *dev, bool helper) {
    struct libusb_config_descriptor *cfg = NULL;
    if (libusb_get_active_config_descriptor(dev, &cfg))
        return false;
    u->in = u->out = 0;
    bool ok = false;
    if (cfg->bConfigurationValue != 1 || cfg->bNumInterfaces != 1 ||
        cfg->interface[0].num_altsetting != 1)
        goto done;
    const struct libusb_interface_descriptor *it = cfg->interface[0].altsetting;
    if (it->bInterfaceNumber || it->bAlternateSetting || it->bInterfaceClass != 8 ||
        it->bInterfaceSubClass != 6 || it->bInterfaceProtocol != 0x50 ||
        it->bNumEndpoints != (helper ? 2 : 3))
        goto done;
    for (int i = 0; i < it->bNumEndpoints; ++i) {
        const struct libusb_endpoint_descriptor *e = &it->endpoint[i];
        if ((e->bmAttributes & 3) != LIBUSB_TRANSFER_TYPE_BULK)
            continue;
        uint8_t *address = (e->bEndpointAddress & 0x80) ? &u->in : &u->out;
        if (*address)
            goto done;
        *address = e->bEndpointAddress;
    }
    ok = u->in && u->out && (!helper || (u->in == 0x82 && u->out == 3));
done:
    libusb_free_config_descriptor(cfg);
    return ok;
}

// 0 absent, 1 open, -1 ambiguous, inaccessible or unexpected.
static int connect_one(USB *u, bool helper) {
    libusb_device **devices = NULL, *found = NULL;
    ssize_t count = libusb_get_device_list(u->ctx, &devices);
    if (count < 0)
        return -1;
    int rc = 0;
    for (ssize_t i = 0; i < count; ++i) {
        libusb_device *d = devices[i];
        struct libusb_device_descriptor desc;
        if (libusb_get_device_descriptor(d, &desc) || desc.idVendor != 0x04d6 ||
            (desc.idProduct != 0x038e && desc.idProduct != 0xe101))
            continue;
        if (helper && desc.idProduct == 0x038e) {
            // The old instance can stay visible briefly after starting the helper.
            rc = 0;
            goto done;
        }
        if (found || desc.idProduct != (helper ? 0xe101 : 0x038e) || desc.bcdDevice != 0x0100 ||
            desc.bNumConfigurations != 1 || desc.bDeviceClass || desc.bDeviceSubClass ||
            desc.bDeviceProtocol || desc.bcdUSB != (helper ? 0x0200 : 0x0110) ||
            desc.bMaxPacketSize0 != 64) {
            rc = -1;
            goto done;
        }
        uint8_t route[8] = {0};
        int depth = libusb_get_port_numbers(d, route, sizeof route);
        uint8_t bus = libusb_get_bus_number(d);
#ifdef TIMEBOX_CAPTURE
        if (depth != 1 || bus != 2 || route[0] != 1) {
            fprintf(stderr, "Refusing unexpected route: bus %u depth %d port %u.\n",
                    bus, depth, route[0]);
            rc = -1;
            goto done;
        }
#endif
        if (depth <= 0 || (helper && (depth != u->depth || bus != u->bus ||
                                      memcmp(route, u->ports, (size_t)depth)))) {
            rc = -1;
            goto done;
        }
        if (!helper) {
            u->depth = depth;
            u->bus = bus;
            memcpy(u->ports, route, sizeof route);
        }
        found = d;
    }
    if (!found)
        goto done;
    rc = -1;
    if (!layout(u, found, helper))
        goto done;
    libusb_device_handle *h = NULL;
    int err = libusb_open(found, &h);
    if (err)
        goto done;
#ifdef TIMEBOX_CAPTURE
    int active = libusb_kernel_driver_active(h, 0);
    if (active < 0) {
        fprintf(stderr, "Driver check failed: %s\n", libusb_error_name(active));
        libusb_close(h);
        goto done;
    }
    if (active == 1) {
        err = libusb_detach_kernel_driver(h, 0);
        fprintf(stderr, "Temporary USB capture (%s): %s\n", helper ? "RAM" : "boot",
                libusb_error_name(err));
        if (err) {
            libusb_close(h);
            goto done;
        }
        u->captured = true;
        // The previous storage interface can take time to terminate.
        usleep(1200000);
    }
    if (!layout(u, found, helper) || (err = libusb_claim_interface(h, 0)) != 0) {
        fprintf(stderr, "Interface check or claim failed: %s\n", libusb_error_name(err));
        restore(u, h);
        libusb_close(h);
        goto done;
    }
#else
    if (libusb_kernel_driver_active(h, 0) == 1 || (err = libusb_claim_interface(h, 0)) != 0) {
        fputs("USB interface unavailable or owned by macOS. No driver was detached.\n", stderr);
        libusb_close(h);
        goto done;
    }
#endif
    u->dev = h;
    rc = 1;
done:
    libusb_free_device_list(devices, 1);
    return rc;
}

static bool wait_helper(void *ctx) {
    USB *u = ctx;
#ifdef TIMEBOX_CAPTURE
    fputs("Verified RAM and sent start. Waiting for the new identity.\n", stderr);
    // Let the original identity disconnect before releasing its interface.
    usleep(750000);
#endif
    release(u);
    // Wait for the expected new USB identity on the original physical path.
    for (int i = 0; i < 80; i++) {
        usleep(200000);
        int rc = connect_one(u, true);
        if (rc)
            return rc == 1;
    }
    return false;
}

bool usb_identify(uint8_t image[PADDED], uint8_t reply[8]) {
    USB u = {0};
    if (libusb_init_context(&u.ctx, NULL, 0))
        return false;
    Link link = {&u, transfer, wait_helper};
    const uint8_t inquiry[6] = {0x12, 0, 0, 0, 36, 0};
    uint8_t info[36] = {0};
    bool ok = false;
    if (connect_one(&u, false) != 1) {
        fputs("Expected exactly one accessible original TimeBox in USB boot mode.\n", stderr);
    } else if (!transaction(&u, inquiry, 6, true, info, 36) ||
               memcmp(info + 8, "FDISK   UNIVERSAL       6168", 28)) {
        fputs("Boot inquiry signature mismatch. No helper sent.\n", stderr);
    } else {
        fputs("Boot inquiry verified. Starting RAM transfer.\n", stderr);
        ok = identify(&link, image, reply);
    }
    release(&u);
    libusb_exit(u.ctx);
    return ok;
}
