// The scanner's USB interface through IOKit's IOUSBLib plug-in (IOUSBInterfaceInterface300), which is COM-style C that
// Swift cannot call cleanly. Adapted from scansnipswift's CScanSnipIOUSBLib, which opened ScanSnap scanners this way in
// the App Sandbox (macOS 27.2). The interrupt read is new here. Every call blocks: make them one at a time.

#ifndef CIOUSBLib_h
#define CIOUSBLib_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// An open interface. Opaque.
typedef struct probe_usb probe_usb;

/// The call in `probe_usb_open` that failed.
typedef enum {
    PROBE_USB_STEP_NONE = 0,
    /// IOCreatePlugInInterfaceForService with kIOUSBInterfaceUserClientTypeID.
    PROBE_USB_STEP_PLUGIN,
    /// QueryInterface for IOUSBInterfaceInterface300.
    PROBE_USB_STEP_INTERFACE,
    /// USBInterfaceOpen.
    PROBE_USB_STEP_OPEN,
    /// No bulk IN and bulk OUT pipe.
    PROBE_USB_STEP_ENDPOINTS,
} probe_usb_step;

/// Endpoint addresses (bit 7 set for IN). 0 if the interface has none of that kind.
typedef struct {
    uint8_t bulkOut;
    uint8_t bulkIn;
    uint8_t interruptIn;
    uint16_t interruptPacketSize;
} probe_usb_endpoints;

/// What happened to one interrupt read. The codes are IOReturns.
typedef struct {
    /// Creating the event source and queueing the read. Nothing below means anything unless this is 0.
    int32_t armed;
    /// The read ended before the cancel: the scanner sent a report, or the read failed.
    bool endedEarly;
    /// AbortPipe's own result.
    int32_t aborted;
    /// The completion callback ran. Without it the read may still be pending.
    bool completed;
    /// The code the callback got: kIOReturnAborted for a cancelled read.
    int32_t completion;
} probe_usb_interrupt;

/// Opens `service` (an IOUSBHostInterface; the caller keeps its own reference) and finds its pipes. Sends nothing to the
/// device: no stall is cleared, because a scanner that is mid-scan may take nothing but scan commands. On failure
/// `failedStep` says where, and nothing stays open.
int32_t probe_usb_open(uint32_t service, probe_usb **result, probe_usb_step *failedStep);

probe_usb_endpoints probe_usb_get_endpoints(const probe_usb *usb);

/// One bulk OUT transfer.
int32_t probe_usb_write(probe_usb *usb, const void *bytes, uint32_t length, uint32_t timeoutMs);

/// One bulk IN transfer of up to `capacity` bytes. `received` is 0 on failure: IOUSBLib then doesn't say what came.
int32_t probe_usb_read(probe_usb *usb, void *buffer, uint32_t capacity, uint32_t timeoutMs, uint32_t *received);

/// Clears a stall on the bulk IN pipe, on the Mac and the device. Only after an overrun.
int32_t probe_usb_clear_in_stall(probe_usb *usb);

/// Queues one interrupt IN read of a full packet, leaves it pending for `waitMs`, cancels it with AbortPipe and waits up
/// to `cancelMs` for its callback. The callback runs on this thread, inside this call.
probe_usb_interrupt probe_usb_arm_and_cancel(probe_usb *usb, uint32_t waitMs, uint32_t cancelMs);

/// Closes the interface and frees `usb`. Call once. Returns USBInterfaceClose's result.
int32_t probe_usb_close(probe_usb *usb);

#endif
