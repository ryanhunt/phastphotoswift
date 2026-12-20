#include "CPhastPhotoDriverKit.h"
#include <string.h>

#include <TargetConditionals.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

/// IOUserService entries whose IOUserClass is the driver's class (and IOUserServerName, when given).
/// A driver extension's service is registered as an IOUserService carrying its personality's properties.
static CFMutableDictionaryRef matching(const char *serverName) {
    CFMutableDictionaryRef dict = IOServiceMatching("IOUserService");
    if (!dict) return NULL;
    CFMutableDictionaryRef properties = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks,
                                                                  &kCFTypeDictionaryValueCallBacks);
    if (!properties) { CFRelease(dict); return NULL; }
    CFStringRef userClass = CFStringCreateWithCString(kCFAllocatorDefault, PPUSB_DRIVER_CLASS, kCFStringEncodingUTF8);
    CFDictionarySetValue(properties, CFSTR("IOUserClass"), userClass);
    CFRelease(userClass);
    if (serverName) {
        CFStringRef server = CFStringCreateWithCString(kCFAllocatorDefault, serverName, kCFStringEncodingUTF8);
        if (!server) { CFRelease(properties); CFRelease(dict); return NULL; }
        CFDictionarySetValue(properties, CFSTR("IOUserServerName"), server);
        CFRelease(server);
    }
    CFDictionarySetValue(dict, CFSTR(kIOPropertyMatchKey), properties);
    CFRelease(properties);
    return dict;
}

static io_service_t find_service(const char *serverName) {
    CFMutableDictionaryRef dict = matching(serverName);
    if (!dict) return IO_OBJECT_NULL;
    return IOServiceGetMatchingService(kIOMainPortDefault, dict);  // consumes dict
}

bool ppusb_driver_present(const char *serverName) {
    io_service_t service = find_service(serverName);
    if (service == IO_OBJECT_NULL) return false;
    IOObjectRelease(service);
    return true;
}

static uint16_t personality_id(io_service_t service, CFStringRef key) {
    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    int result = 0;
    if (value) {
        if (CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &result);
        CFRelease(value);
    }
    return result > 0 && result <= UINT16_MAX ? (uint16_t)result : 0;
}

// idProductArray matches multiple products. Check the immediate USB provider and
// its device only. Walking further could pick up the hub's own product ID.
static uint16_t product_id(io_service_t service) {
    uint16_t product = personality_id(service, CFSTR("idProduct"));
    io_registry_entry_t interface, device;
    if (!product && IORegistryEntryGetParentEntry(service, kIOServicePlane, &interface) == KERN_SUCCESS) {
        if (IOObjectConformsTo(interface, "IOUSBHostInterface")) {
            product = personality_id(interface, CFSTR("idProduct"));
            if (!product && IORegistryEntryGetParentEntry(interface, kIOServicePlane, &device) == KERN_SUCCESS) {
                if (IOObjectConformsTo(device, "IOUSBHostDevice")) product = personality_id(device, CFSTR("idProduct"));
                IOObjectRelease(device);
            }
        }
        IOObjectRelease(interface);
    }
    return product;
}

// iPadOS can hide the personality properties from direct reads while still
// allowing the kernel to match them. Match both IDs under the original scope.
static bool add_id(CFMutableDictionaryRef properties, CFStringRef key, int value) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &value);
    if (!number) return false;
    CFDictionarySetValue(properties, key, number);
    CFRelease(number);
    return true;
}

// Keep the selected object until IOServiceOpen. Never look it up again by position or model.
static kern_return_t services(const char *serverName, uint64_t wanted, ppusb_visitor_t visit,
                              uint16_t matchVendor, uint16_t matchProduct,
                              io_connect_t *connection) {
    if (connection) *connection = 0;
    CFMutableDictionaryRef dict = matching(serverName);
    if (!dict) return kIOReturnBadArgument;
    if (matchVendor && matchProduct) {
        CFMutableDictionaryRef props = (CFMutableDictionaryRef)CFDictionaryGetValue(dict, CFSTR(kIOPropertyMatchKey));
        if (!add_id(props, CFSTR("idVendor"), matchVendor) || !add_id(props, CFSTR("idProduct"), matchProduct)) {
            CFRelease(dict);
            return kIOReturnNoMemory;
        }
    }
    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, dict, &iterator);
    if (kr != KERN_SUCCESS) return kr;
    // An empty match can return success without an iterator.
    if (!iterator) return visit ? KERN_SUCCESS : kIOReturnNotFound;
    io_service_t selected = IO_OBJECT_NULL, service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        uint64_t entry = 0;
        kr = IORegistryEntryGetRegistryEntryID(service, &entry);
        if (kr != KERN_SUCCESS || !entry) {
            IOObjectRelease(service);
            kr = kIOReturnNoDevice;
            break;
        }
        if (visit) {
            visit(entry, personality_id(service, CFSTR("idVendor")), product_id(service));
        } else if (!wanted || wanted == entry) {
            if (selected) {
                IOObjectRelease(service);
                kr = kIOReturnBadArgument;
                break;
            }
            selected = service;
            continue;
        }
        IOObjectRelease(service);
    }
    if (!IOIteratorIsValid(iterator)) kr = kIOReturnNoDevice;
    IOObjectRelease(iterator);
    if (!visit && kr == KERN_SUCCESS) {
        if (!selected) return kIOReturnNotFound;
        io_connect_t opened = IO_OBJECT_NULL;
        kr = IOServiceOpen(selected, mach_task_self(), 0, &opened);
        if (kr == KERN_SUCCESS) *connection = opened;
    }
    if (selected) IOObjectRelease(selected);
    return kr;
}

ppusb_return_t ppusb_enumerate(const char *serverName, ppusb_visitor_t visit) {
    if (!visit) return kIOReturnBadArgument;
    return services(serverName, 0, visit, 0, 0, NULL);
}

ppusb_return_t ppusb_enumerate_model(const char *serverName, uint16_t vendor, uint16_t product, ppusb_visitor_t visit) {
    if (!visit || !vendor || !product) return kIOReturnBadArgument;
    return services(serverName, 0, visit, vendor, product, NULL);
}

ppusb_return_t ppusb_open_entry(const char *serverName, uint64_t entry, ppusb_connection_t *connection) {
    *connection = 0;
    if (!entry) return kIOReturnBadArgument;
    return services(serverName, entry, NULL, 0, 0, connection);
}

ppusb_return_t ppusb_open(const char *serverName, ppusb_connection_t *connection) {
    return services(serverName, 0, NULL, 0, 0, connection);
}

ppusb_return_t ppusb_write(ppusb_connection_t connection, const void *bytes, size_t length, uint32_t timeoutMs) {
    if (length == 0 || length > PPUSB_MAX_TRANSFER) return kIOReturnBadArgument;
    uint64_t input[1] = {timeoutMs};
    return IOConnectCallMethod(connection, kPPUSBSelectorWrite, input, 1, bytes, length, NULL, NULL, NULL, NULL);
}

ppusb_return_t ppusb_read(ppusb_connection_t connection, void *buffer, size_t capacity, uint32_t timeoutMs,
                          size_t *received) {
    *received = 0;
    if (capacity == 0 || capacity > PPUSB_MAX_TRANSFER) return kIOReturnBadArgument;
    uint64_t input[2] = {capacity, timeoutMs};
    uint64_t output[1] = {0};
    uint32_t outputCount = 1;
    size_t structSize = capacity;
    kern_return_t kr = IOConnectCallMethod(connection, kPPUSBSelectorRead, input, 2, NULL, 0, output, &outputCount,
                                           buffer, &structSize);
    if (kr == KERN_SUCCESS) {
        // the scalar is the count (see kPPUSBSelectorRead); never trust it past the buffer
        *received = output[0] > capacity ? capacity : (size_t)output[0];
    }
    return kr;
}

ppusb_return_t ppusb_reset(ppusb_connection_t connection) {
    return IOConnectCallMethod(connection, kPPUSBSelectorReset, NULL, 0, NULL, 0, NULL, NULL, NULL, NULL);
}

void ppusb_close(ppusb_connection_t connection) {
    if (connection != IO_OBJECT_NULL) IOServiceClose(connection);
}

ppusb_return_t ppusb_button_start(ppusb_connection_t connection) {
    return IOConnectCallScalarMethod(connection, kPPUSBSelectorButtonStart, NULL, 0, NULL, NULL);
}

ppusb_return_t ppusb_button_poll(ppusb_connection_t connection, uint8_t *eightBytes, size_t *received) {
    if (!eightBytes || !received) return kIOReturnBadArgument;
    *received = 0;
    uint64_t output[2] = {0};
    uint32_t count = 2;
    kern_return_t kr = IOConnectCallScalarMethod(connection, kPPUSBSelectorButtonPoll, NULL, 0, output, &count);
    if (kr != KERN_SUCCESS) return kr;
    if (count != 2 || output[0] > 1) return kIOReturnError;
    if (output[0]) {
        memcpy(eightBytes, &output[1], 8);
        *received = 8;
    }
    return kr;
}

ppusb_return_t ppusb_button_cancel(ppusb_connection_t connection) {
    return IOConnectCallScalarMethod(connection, kPPUSBSelectorButtonCancel, NULL, 0, NULL, NULL);
}
