// macOS only: a scanner's USB interface through IOKit's IOUSBLib plug-in, which works in the App Sandbox, where IOUSBHost
// is refused. The plug-in is COM-style C that Swift cannot call cleanly. Adapted from scansnipswift's CScanSnipIOUSBLib;
// the interrupt read and the reset are new here. Codes are IOReturns.

#ifndef CPhastPhotoIOUSBLib_h
#define CPhastPhotoIOUSBLib_h

#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>

/// An open interface. Opaque.
typedef struct ppiousblib ppiousblib;

/// The call in `ppiousblib_open` that failed.
typedef enum {
    /// No call failed: memory ran out.
    PPIOUSBLIB_STEP_NONE = 0,
    /// IOCreatePlugInInterfaceForService with kIOUSBInterfaceUserClientTypeID.
    PPIOUSBLIB_STEP_PLUGIN,
    /// QueryInterface for IOUSBInterfaceInterface300.
    PPIOUSBLIB_STEP_INTERFACE,
    /// USBInterfaceOpen: kIOReturnExclusiveAccess if another program holds the interface.
    PPIOUSBLIB_STEP_OPEN,
    /// No bulk IN and bulk OUT pipe.
    PPIOUSBLIB_STEP_ENDPOINTS,
} ppiousblib_step;

/// Opens `service` (an IOUSBHostInterface; the caller keeps its own reference) and finds its first bulk OUT, bulk IN and
/// interrupt IN pipes. Sends nothing to the device and clears no stall: a scanner that is mid-scan takes only scan
/// commands. On failure `failedStep` says where, and nothing stays open.
int32_t ppiousblib_open(uint32_t service, ppiousblib **result, ppiousblib_step *failedStep);

/// One bulk OUT transfer. The timeout must not be 0, which means none.
int32_t ppiousblib_write(ppiousblib *usb, const void *bytes, uint32_t length, uint32_t timeoutMs);

/// One bulk IN transfer of up to `capacity` bytes. `received` is 0 on failure: IOUSBLib then doesn't say what came.
int32_t ppiousblib_read(ppiousblib *usb, void *buffer, uint32_t capacity, uint32_t timeoutMs, uint32_t *received);

/// Clears a stall on the bulk IN pipe, on the Mac and the device.
int32_t ppiousblib_clear_in_stall(ppiousblib *usb);

/// The interrupt IN endpoint's packet size, 0 if there is no such endpoint.
uint32_t ppiousblib_interrupt_packet_size(const ppiousblib *usb);

/// The run loop source that delivers the completions of `ppiousblib_read_interrupt`. The caller releases it.
int32_t ppiousblib_create_event_source(ppiousblib *usb, CFRunLoopSourceRef *source);

/// Queues one interrupt IN read and returns. `completion` gets `context`, the code and the byte count (as a pointer-sized
/// integer) on the run loop of the event source. `buffer` must stay valid until then. There is no timeout.
int32_t ppiousblib_read_interrupt(ppiousblib *usb, void *buffer, uint32_t length,
                                  void (*completion)(void *context, int32_t code, void *count), void *context);

/// Ends a pending interrupt read: it completes with kIOReturnAborted.
int32_t ppiousblib_abort_interrupt(ppiousblib *usb);

/// Closes the interface and frees `usb`. Call once.
void ppiousblib_close(ppiousblib *usb);

/// Resets `service` (an IOUSBHostDevice) as if it had been plugged in again. Its interfaces must be closed first. The
/// device comes back as a new registry entry.
int32_t ppiousblib_reenumerate(uint32_t service);

#endif
