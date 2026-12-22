#include "CPhastPhotoIOUSBLib.h"

#include <TargetConditionals.h>

#if TARGET_OS_OSX

#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdlib.h>

typedef IOUSBInterfaceInterface300 **InterfaceRef;
typedef IOUSBDeviceInterface300 **DeviceRef;

struct ppiousblib {
    InterfaceRef interface;
    /// Pipe references (1 to GetNumEndpoints), not endpoint addresses. 0 for none.
    UInt8 outPipe;
    UInt8 inPipe;
    UInt8 interruptPipe;
    UInt16 interruptPacketSize;
};

static void find_pipes(ppiousblib *usb) {
    InterfaceRef interface = usb->interface;
    UInt8 count = 0;
    (*interface)->GetNumEndpoints(interface, &count);
    for (int pipe = 1; pipe <= count; pipe++) {
        UInt8 direction = 0, number = 0, type = 0, interval = 0;
        UInt16 packetSize = 0;
        if ((*interface)->GetPipeProperties(interface, (UInt8)pipe, &direction, &number, &type, &packetSize, &interval)
            != kIOReturnSuccess) continue;
        if (type == kUSBBulk && direction == kUSBOut && usb->outPipe == 0) {
            usb->outPipe = (UInt8)pipe;
        } else if (type == kUSBBulk && direction == kUSBIn && usb->inPipe == 0) {
            usb->inPipe = (UInt8)pipe;
        } else if (type == kUSBInterrupt && direction == kUSBIn && usb->interruptPipe == 0) {
            usb->interruptPipe = (UInt8)pipe;
            usb->interruptPacketSize = packetSize;
        }
    }
}

/// The plug-in's interface `identifier` for `service`, or NULL.
static void *plug_in(uint32_t service, CFUUIDRef clientType, CFUUIDRef identifier, IOReturn *code, ppiousblib_step *step) {
    IOCFPlugInInterface **plugIn = NULL;
    SInt32 score = 0;
    *step = PPIOUSBLIB_STEP_PLUGIN;
    *code = IOCreatePlugInInterfaceForService(service, clientType, kIOCFPlugInInterfaceID, &plugIn, &score);
    if (*code == kIOReturnSuccess && plugIn == NULL) *code = kIOReturnError;
    if (*code != kIOReturnSuccess) return NULL;
    void *found = NULL;
    HRESULT queried = (*plugIn)->QueryInterface(plugIn, CFUUIDGetUUIDBytes(identifier), &found);
    IODestroyPlugInInterface(plugIn);
    if (queried == S_OK && found != NULL) return found;
    *step = PPIOUSBLIB_STEP_INTERFACE;
    *code = kIOReturnUnsupported;
    return NULL;
}

int32_t ppiousblib_open(uint32_t service, ppiousblib **result, ppiousblib_step *failedStep) {
    *result = NULL;
    IOReturn code = kIOReturnSuccess;
    InterfaceRef interface = plug_in(service, kIOUSBInterfaceUserClientTypeID, kIOUSBInterfaceInterfaceID300, &code, failedStep);
    if (interface == NULL) return code;
    code = (*interface)->USBInterfaceOpen(interface);
    if (code != kIOReturnSuccess) {
        (*interface)->Release(interface);
        *failedStep = PPIOUSBLIB_STEP_OPEN;
        return code;
    }
    ppiousblib *usb = calloc(1, sizeof(ppiousblib));
    if (usb == NULL) {
        (*interface)->USBInterfaceClose(interface);
        (*interface)->Release(interface);
        *failedStep = PPIOUSBLIB_STEP_NONE;
        return kIOReturnNoMemory;
    }
    usb->interface = interface;
    find_pipes(usb);
    if (usb->outPipe == 0 || usb->inPipe == 0) {
        ppiousblib_close(usb);
        *failedStep = PPIOUSBLIB_STEP_ENDPOINTS;
        return kIOReturnNotFound;
    }
    *failedStep = PPIOUSBLIB_STEP_NONE;
    *result = usb;
    return kIOReturnSuccess;
}

int32_t ppiousblib_write(ppiousblib *usb, const void *bytes, uint32_t length, uint32_t timeoutMs) {
    // WritePipeTO takes a non-const buffer but only reads it.
    return (*usb->interface)->WritePipeTO(usb->interface, usb->outPipe, (void *)bytes, length, timeoutMs, timeoutMs);
}

int32_t ppiousblib_read(ppiousblib *usb, void *buffer, uint32_t capacity, uint32_t timeoutMs, uint32_t *received) {
    UInt32 size = capacity;
    IOReturn code = (*usb->interface)->ReadPipeTO(usb->interface, usb->inPipe, buffer, &size, timeoutMs, timeoutMs);
    *received = code == kIOReturnSuccess ? size : 0;
    return code;
}

int32_t ppiousblib_clear_in_stall(ppiousblib *usb) {
    return (*usb->interface)->ClearPipeStallBothEnds(usb->interface, usb->inPipe);
}

uint32_t ppiousblib_interrupt_packet_size(const ppiousblib *usb) {
    return usb->interruptPipe == 0 ? 0 : usb->interruptPacketSize;
}

int32_t ppiousblib_create_event_source(ppiousblib *usb, CFRunLoopSourceRef *source) {
    *source = NULL;
    return (*usb->interface)->CreateInterfaceAsyncEventSource(usb->interface, source);
}

int32_t ppiousblib_read_interrupt(ppiousblib *usb, void *buffer, uint32_t length,
                                  void (*completion)(void *, int32_t, void *), void *context) {
    return (*usb->interface)->ReadPipeAsync(usb->interface, usb->interruptPipe, buffer, length, completion, context);
}

int32_t ppiousblib_abort_interrupt(ppiousblib *usb) {
    return (*usb->interface)->AbortPipe(usb->interface, usb->interruptPipe);
}

void ppiousblib_close(ppiousblib *usb) {
    (*usb->interface)->USBInterfaceClose(usb->interface);
    (*usb->interface)->Release(usb->interface);
    free(usb);
}

int32_t ppiousblib_reenumerate(uint32_t service) {
    IOReturn code = kIOReturnSuccess;
    ppiousblib_step step;
    DeviceRef device = plug_in(service, kIOUSBDeviceUserClientTypeID, kIOUSBDeviceInterfaceID300, &code, &step);
    if (device == NULL) return code;
    code = (*device)->USBDeviceOpen(device);
    if (code == kIOReturnSuccess) {
        code = (*device)->USBDeviceReEnumerate(device, 0);
        (*device)->USBDeviceClose(device);
    }
    (*device)->Release(device);
    return code;
}

#endif
