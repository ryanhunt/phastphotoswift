#include "CIOUSBLib.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdlib.h>

typedef IOUSBInterfaceInterface300 **InterfaceRef;

struct probe_usb {
    InterfaceRef interface;
    /// Pipe references (1 to GetNumEndpoints), not endpoint addresses.
    UInt8 outPipe;
    UInt8 inPipe;
    UInt8 interruptPipe;
    probe_usb_endpoints endpoints;
};

static void find_pipes(probe_usb *usb) {
    InterfaceRef interface = usb->interface;
    UInt8 count = 0;
    (*interface)->GetNumEndpoints(interface, &count);
    for (UInt8 pipe = 1; pipe <= count; pipe++) {
        UInt8 direction = 0, number = 0, type = 0, interval = 0;
        UInt16 packetSize = 0;
        if ((*interface)->GetPipeProperties(interface, pipe, &direction, &number, &type, &packetSize, &interval)
            != kIOReturnSuccess) continue;
        if (type == kUSBBulk && direction == kUSBOut && usb->outPipe == 0) {
            usb->outPipe = pipe;
            usb->endpoints.bulkOut = number;
        } else if (type == kUSBBulk && direction == kUSBIn && usb->inPipe == 0) {
            usb->inPipe = pipe;
            usb->endpoints.bulkIn = 0x80 | number;
        } else if (type == kUSBInterrupt && direction == kUSBIn && usb->interruptPipe == 0) {
            usb->interruptPipe = pipe;
            usb->endpoints.interruptIn = 0x80 | number;
            usb->endpoints.interruptPacketSize = packetSize;
        }
    }
}

int32_t probe_usb_open(uint32_t service, probe_usb **result, probe_usb_step *failedStep) {
    *result = NULL;
    *failedStep = PROBE_USB_STEP_NONE;
    probe_usb *usb = calloc(1, sizeof(probe_usb));
    if (usb == NULL) return kIOReturnNoMemory;

    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    IOReturn code = IOCreatePlugInInterfaceForService(service, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID,
                                                      &plugIn, &score);
    if (code != kIOReturnSuccess || plugIn == NULL) {
        free(usb);
        *failedStep = PROBE_USB_STEP_PLUGIN;
        return code != kIOReturnSuccess ? code : kIOReturnError;
    }
    HRESULT queried = (*plugIn)->QueryInterface(plugIn, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300),
                                                (LPVOID *)&usb->interface);
    IODestroyPlugInInterface(plugIn);
    if (queried != S_OK || usb->interface == NULL) {
        free(usb);
        *failedStep = PROBE_USB_STEP_INTERFACE;
        return kIOReturnUnsupported;
    }

    code = (*usb->interface)->USBInterfaceOpen(usb->interface);
    if (code != kIOReturnSuccess) {
        (*usb->interface)->Release(usb->interface);
        free(usb);
        *failedStep = PROBE_USB_STEP_OPEN;
        return code;
    }
    find_pipes(usb);
    if (usb->outPipe == 0 || usb->inPipe == 0) {
        probe_usb_close(usb);
        *failedStep = PROBE_USB_STEP_ENDPOINTS;
        return kIOReturnNotFound;
    }
    *result = usb;
    return kIOReturnSuccess;
}

probe_usb_endpoints probe_usb_get_endpoints(const probe_usb *usb) { return usb->endpoints; }

int32_t probe_usb_write(probe_usb *usb, const void *bytes, uint32_t length, uint32_t timeoutMs) {
    // WritePipeTO takes a non-const buffer but only reads it.
    return (*usb->interface)->WritePipeTO(usb->interface, usb->outPipe, (void *)bytes, length, timeoutMs, timeoutMs);
}

int32_t probe_usb_read(probe_usb *usb, void *buffer, uint32_t capacity, uint32_t timeoutMs, uint32_t *received) {
    UInt32 size = capacity;
    IOReturn code = (*usb->interface)->ReadPipeTO(usb->interface, usb->inPipe, buffer, &size, timeoutMs, timeoutMs);
    *received = code == kIOReturnSuccess ? size : 0;
    return code;
}

int32_t probe_usb_clear_in_stall(probe_usb *usb) {
    return (*usb->interface)->ClearPipeStallBothEnds(usb->interface, usb->inPipe);
}

/// One interrupt read. On the heap: a read that is never completed may still write here.
typedef struct {
    bool completed;
    IOReturn code;
    UInt8 packet[1024];
} pending_read;

static void read_completed(void *context, IOReturn code, void *count) {
    (void)count;
    pending_read *read = context;
    read->code = code;
    read->completed = true;
}

static void run_until_completed(const pending_read *read, uint32_t limitMs) {
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + limitMs / 1000.0;
    while (!read->completed) {
        CFTimeInterval left = end - CFAbsoluteTimeGetCurrent();
        if (left <= 0) break;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, left, true);
    }
}

probe_usb_interrupt probe_usb_arm_and_cancel(probe_usb *usb, uint32_t waitMs, uint32_t cancelMs) {
    probe_usb_interrupt result = {0};
    // A report fills the endpoint's packet, so it doesn't end a longer read: ask for exactly one packet.
    UInt32 size = usb->endpoints.interruptPacketSize;
    if (usb->interruptPipe == 0 || size == 0 || size > sizeof(((pending_read *)0)->packet)) {
        result.armed = kIOReturnNotFound;
        return result;
    }
    CFRunLoopSourceRef source = NULL;
    result.armed = (*usb->interface)->CreateInterfaceAsyncEventSource(usb->interface, &source);
    if (result.armed != kIOReturnSuccess) return result;
    pending_read *read = calloc(1, sizeof(pending_read));
    if (read == NULL) {
        CFRelease(source);
        result.armed = kIOReturnNoMemory;
        return result;
    }
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
    // Asynchronous: IOUSBLib allows no timeout on an interrupt pipe, so a synchronous read couldn't be bounded.
    result.armed = (*usb->interface)->ReadPipeAsync(usb->interface, usb->interruptPipe, read->packet, size,
                                                    read_completed, read);
    if (result.armed == kIOReturnSuccess) {
        run_until_completed(read, waitMs);
        result.endedEarly = read->completed;
        if (!read->completed) {
            result.aborted = (*usb->interface)->AbortPipe(usb->interface, usb->interruptPipe);
            run_until_completed(read, cancelMs);
        }
        result.completed = read->completed;
        result.completion = read->code;
    }
    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);
    CFRelease(source);
    // A read that is still pending keeps its buffer.
    if (result.armed != kIOReturnSuccess || read->completed) free(read);
    return result;
}

int32_t probe_usb_close(probe_usb *usb) {
    IOReturn code = (*usb->interface)->USBInterfaceClose(usb->interface);
    (*usb->interface)->Release(usb->interface);
    free(usb);
    return code;
}
