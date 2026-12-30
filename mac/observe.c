// Passive macOS USB registry observer. No USB device handles or transfers.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static void print_property(io_service_t service, const char *name) {
    CFStringRef key = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    if (!key) return;
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, NULL, 0);
    CFRelease(key);
    if (!value) return;
    int64_t number;
    if (CFGetTypeID(value) == CFNumberGetTypeID() &&
        CFNumberGetValue(value, kCFNumberSInt64Type, &number)) {
        printf(" %s=%04x", name, (unsigned)number);
    }
    CFRelease(value);
}

static void event(void *tag, io_iterator_t iterator) {
    static const char *names[] = {
        "locationID", "idVendor", "idProduct", "bcdUSB", "bcdDevice",
        "bDeviceClass", "bDeviceSubClass", "bDeviceProtocol", "bNumConfigurations",
        "bInterfaceNumber", "bInterfaceClass", "bInterfaceSubClass",
        "bInterfaceProtocol", "bNumEndpoints", NULL
    };
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        time_t now = time(NULL);
        char timestamp[40] = {0};
        strftime(timestamp, sizeof(timestamp), "%H:%M:%S %Z", localtime(&now));
        io_name_t type = {0};
        IOObjectGetClass(service, type);
        uint64_t id = 0;
        IORegistryEntryGetRegistryEntryID(service, &id);
        printf("%s %s %s 0x%llx", timestamp, (char *)tag, type, (unsigned long long)id);
        for (int i = 0; names[i]; ++i) print_property(service, names[i]);
        putchar('\n');
        fflush(stdout);
        IOObjectRelease(service);
    }
}

int main(int argc, char **argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 120;
    if (seconds < 1) return 1;
    IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
    if (!port) return 1;
    CFRunLoopAddSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(port),
                       kCFRunLoopDefaultMode);
    const char *classes[] = {"IOUSBHostDevice", "IOUSBHostInterface"};
    const char *notifications[] = {kIOFirstMatchNotification, kIOTerminatedNotification};
    char *tags[] = {"attached", "removed"};
    io_iterator_t iterators[4] = {0};
    int status = 0;
    for (int i = 0; i < 4; ++i) {
        kern_return_t result = IOServiceAddMatchingNotification(
            port, notifications[i % 2], IOServiceMatching(classes[i / 2]),
            event, tags[i % 2], &iterators[i]);
        if (result != KERN_SUCCESS) {
            fprintf(stderr, "Cannot register USB observer (%x)\n", result);
            status = 2;
            break;
        }
        // Draining the initial set arms subsequent notifications.
        event("baseline", iterators[i]);
    }
    if (!status) {
        puts("MONITOR READY");
        fflush(stdout);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
    }
    for (int i = 0; i < 4; ++i) {
        if (iterators[i]) IOObjectRelease(iterators[i]);
    }
    IONotificationPortDestroy(port);
    return status;
}
