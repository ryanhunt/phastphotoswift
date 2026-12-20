#include <os/log.h>
#include <DriverKit/DriverKit.h>
#include <USBDriverKit/USBDriverKit.h>

#include "PhastPhotoUSBDriver.h"
#include "PhastPhotoUSBProtocol.h"

// The FF-680W's bulk endpoints, used when the interface's descriptors don't name a bulk pair.
static constexpr uint8_t kBulkOut = 0x01;
static constexpr uint8_t kBulkIn = 0x82;

// The first bulk OUT and bulk IN endpoints in the interface's descriptors. The FF-680W's are 0x01 and 0x82; other
// ESC/I-2 models (matched by the second personality, untested) may use others. Leaves out and in unchanged unless
// both are found.
static void findEndpoints(IOUSBHostInterface *interface, uint8_t *out, uint8_t *in, bool *buttons)
{
    const IOUSBConfigurationDescriptor *configuration = interface->CopyConfigurationDescriptor();
    if (!configuration) return;
    const IOUSBInterfaceDescriptor *descriptor = interface->GetInterfaceDescriptor(configuration);
    uint8_t foundOut = 0, foundIn = 0;
    if (descriptor) {
        const IOUSBDescriptorHeader *current = reinterpret_cast<const IOUSBDescriptorHeader *>(descriptor);
        const IOUSBEndpointDescriptor *endpoint;
        while ((endpoint = IOUSBGetNextEndpointDescriptor(configuration, descriptor, current))) {
            current = reinterpret_cast<const IOUSBDescriptorHeader *>(endpoint);
            if (endpoint->bEndpointAddress == 0x83 && IOUSBGetEndpointType(endpoint) == kIOUSBEndpointTypeInterrupt
                && endpoint->wMaxPacketSize == 8) *buttons = true;
            if (IOUSBGetEndpointType(endpoint) != kIOUSBEndpointTypeBulk) continue;
            if (IOUSBGetEndpointDirection(endpoint) == kIOUSBEndpointDirectionIn) {
                if (!foundIn) foundIn = endpoint->bEndpointAddress;
            } else if (!foundOut) {
                foundOut = endpoint->bEndpointAddress;
            }
        }
    }
    IOUSBHostFreeDescriptor(configuration);
    if (foundOut && foundIn) {
        *out = foundOut;
        *in = foundIn;
    }
}

struct PhastPhotoUSBDriver_IVars {
    IOUSBHostInterface *interface = nullptr;
    IOUSBHostPipe *outPipe = nullptr;
    IOUSBHostPipe *inPipe = nullptr;
    // the write buffer from the interface (not bounced for DMA); shared, hence one user client at a time
    IOBufferMemoryDescriptor *outBuffer = nullptr;
    // ExternalMethod runs separately from Stop and USB completion. Never wait for I/O under this lock.
    IOLock *buttonLock = nullptr;
    IOUserClient *owner = nullptr; // identity only, cleared on client Stop
    IOUSBHostPipe *buttonPipe = nullptr;
    IOBufferMemoryDescriptor *report = nullptr;
    // Keep the local OSAction alive through completion. A returned proxy can have
    // no reference storage after release (GetReference asserted on iPadOS 27.3).
    OSAction *pending = nullptr;
    IOReturn result = kIOReturnSuccess;
    bool opened = false;
    // set by Stop, read by transfers running on the user client's queue
    bool stopping = false;
    // An app is connected. Only one at a time: the pipes and buffers are shared.
    bool clientOpen = false;
    // A transfer is using the pipes and buffers. It can outlive its client (the app closes or dies mid-
    // transfer), so a new client is refused until it has finished, not just until the old client is gone.
    bool inFlight = false;
};

/// Marks a transfer as running for the scope; refuses to start a second one.
class TransferGuard {
public:
    explicit TransferGuard(bool *flag) : flag_(flag), acquired_(!__atomic_exchange_n(flag, true, __ATOMIC_ACQ_REL)) {}
    ~TransferGuard() { if (acquired_) __atomic_store_n(flag_, false, __ATOMIC_RELEASE); }
    bool acquired() const { return acquired_; }
private:
    bool *flag_;
    bool acquired_;
};

static bool isStopping(PhastPhotoUSBDriver_IVars *ivars) {
    return __atomic_load_n(&ivars->stopping, __ATOMIC_ACQUIRE);
}

bool PhastPhotoUSBDriver::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(PhastPhotoUSBDriver_IVars, 1);
    if (!ivars) return false;
    ivars->buttonLock = IOLockAlloc();
    return ivars->buttonLock != nullptr;
}

// Resources are released here, not in Stop: a transfer on the user client's queue may still be finishing
// when Stop runs, and it must not find freed pipes or buffers.
void PhastPhotoUSBDriver::free()
{
    if (ivars) {
        if (ivars->buttonLock) IOLockFree(ivars->buttonLock);
        OSSafeReleaseNULL(ivars->pending);
        OSSafeReleaseNULL(ivars->report);
        OSSafeReleaseNULL(ivars->buttonPipe);
        OSSafeReleaseNULL(ivars->outBuffer);
        OSSafeReleaseNULL(ivars->inPipe);
        OSSafeReleaseNULL(ivars->outPipe);
        OSSafeReleaseNULL(ivars->interface);
    }
    IOSafeDeleteNULL(ivars, PhastPhotoUSBDriver_IVars, 1);
    super::free();
}

kern_return_t IMPL(PhastPhotoUSBDriver, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;

    ivars->interface = OSDynamicCast(IOUSBHostInterface, provider);
    if (!ivars->interface) return kIOReturnBadArgument;
    ivars->interface->retain();

    // exclusive: fails while another driver holds the interface
    ret = ivars->interface->Open(this, 0, nullptr);
    if (ret != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "PhastPhotoUSBDriver: Open failed 0x%x", ret);
        return ret;
    }
    ivars->opened = true;
    uint8_t bulkOut = kBulkOut, bulkIn = kBulkIn;
    bool buttons = false;
    findEndpoints(ivars->interface, &bulkOut, &bulkIn, &buttons);
    if (buttons) ivars->interface->CopyPipe(0x83, &ivars->buttonPipe);
    if ((ret = ivars->interface->CopyPipe(bulkOut, &ivars->outPipe)) != kIOReturnSuccess ||
        (ret = ivars->interface->CopyPipe(bulkIn, &ivars->inPipe)) != kIOReturnSuccess ||
        // InOut, not Out: the driver fills this buffer itself. On iPadOS an Out buffer is mapped read-only into
        // the driver, and the first copy into it crashed (SIGBUS, iPad Pro M1). Reads need no buffer here: the
        // controller writes into the caller's memory.
        (ret = ivars->interface->CreateIOBuffer(kIOMemoryDirectionInOut, PPUSB_MAX_TRANSFER, &ivars->outBuffer)) != kIOReturnSuccess) {
        os_log(OS_LOG_DEFAULT, "PhastPhotoUSBDriver: setup failed 0x%x", ret);
        ivars->interface->Close(this, 0);
        ivars->opened = false;
        return ret;
    }

    ret = RegisterService();  // makes the service visible to the app
    if (ret != kIOReturnSuccess) {
        ivars->interface->Close(this, 0);
        ivars->opened = false;
        return ret;
    }
    os_log(OS_LOG_DEFAULT, "PhastPhotoUSBDriver: started");
    return kIOReturnSuccess;
}

// The USB stack retains the submitted descriptor. Use a new buffer on each arm so that a
// late completion after a nonblocking abort can never write into its successor's report.
static kern_return_t cancelButton(PhastPhotoUSBDriver_IVars *state)
{
    OSSafeReleaseNULL(state->report);
    if (!state->pending) return kIOReturnSuccess;
    OSSafeReleaseNULL(state->pending);
    return state->buttonPipe->Abort(0, kIOReturnAborted, nullptr);
}

static void closeButtons(PhastPhotoUSBDriver_IVars *state)
{
    IOLockLock(state->buttonLock);
    state->owner = nullptr;
    cancelButton(state);
    IOLockUnlock(state->buttonLock);
}

kern_return_t IMPL(PhastPhotoUSBDriver, Stop)
{
    __atomic_store_n(&ivars->stopping, true, __ATOMIC_RELEASE);
    closeButtons(ivars);
    // a transfer blocked in IO returns kIOReturnAborted
    if (ivars->outPipe) ivars->outPipe->Abort(kIOUSBAbortSynchronous, kIOReturnAborted, nullptr);
    if (ivars->inPipe) ivars->inPipe->Abort(kIOUSBAbortSynchronous, kIOReturnAborted, nullptr);
    if (ivars->opened) {
        ivars->interface->Close(this, 0);
        ivars->opened = false;
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t IMPL(PhastPhotoUSBDriver, NewUserClient)
{
    // one client at a time, and not while a closed client's transfer is still finishing
    if (__atomic_exchange_n(&ivars->clientOpen, true, __ATOMIC_ACQ_REL)) return kIOReturnExclusiveAccess;
    if (__atomic_load_n(&ivars->inFlight, __ATOMIC_ACQUIRE)) {
        __atomic_store_n(&ivars->clientOpen, false, __ATOMIC_RELEASE);
        return kIOReturnExclusiveAccess;
    }
    IOService *client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess) {
        __atomic_store_n(&ivars->clientOpen, false, __ATOMIC_RELEASE);
        return ret;
    }
    *userClient = OSDynamicCast(IOUserClient, client);
    if (!*userClient) {
        client->release();
        __atomic_store_n(&ivars->clientOpen, false, __ATOMIC_RELEASE);
        return kIOReturnError;
    }
    IOLockLock(ivars->buttonLock);
    ivars->owner = *userClient;
    IOLockUnlock(ivars->buttonLock);
    return kIOReturnSuccess;
}

// The app closed its connection (or died). A transfer it started may still be blocked in IO on the user
// client's queue: abort it so it returns now. Its TransferGuard keeps new clients out until it has.
void PhastPhotoUSBDriver::UserClientClosed()
{
    closeButtons(ivars);
    if (!isStopping(ivars)) {
        if (ivars->outPipe) ivars->outPipe->Abort(kIOUSBAbortSynchronous, kIOReturnAborted, nullptr);
        if (ivars->inPipe) ivars->inPipe->Abort(kIOUSBAbortSynchronous, kIOReturnAborted, nullptr);
    }
    __atomic_store_n(&ivars->clientOpen, false, __ATOMIC_RELEASE);
}

kern_return_t PhastPhotoUSBDriver::BulkWrite(const void *bytes, uint32_t length, uint32_t timeoutMs)
{
    if (isStopping(ivars) || !ivars->outPipe) return kIOReturnNotAttached;
    if (length == 0 || length > PPUSB_MAX_TRANSFER) return kIOReturnBadArgument;
    TransferGuard transfer(&ivars->inFlight);
    if (!transfer.acquired()) return kIOReturnBusy;
    IOAddressSegment segment = {};
    kern_return_t ret = ivars->outBuffer->GetAddressRange(&segment);
    if (ret != kIOReturnSuccess) return ret;
    memcpy(reinterpret_cast<void *>(segment.address), bytes, length);
    ivars->outBuffer->SetLength(length);
    uint32_t sent = 0;
    ret = ivars->outPipe->IO(ivars->outBuffer, length, &sent, timeoutMs);
    if (ret == kIOReturnSuccess && sent != length) ret = kIOReturnUnderrun;
    // any error but a timeout halts a bulk endpoint (IOUSBHostPipe.iig); an abort is ours, not a stall
    if (ret != kIOReturnSuccess && ret != kIOReturnTimeout && ret != kIOReturnAborted && !isStopping(ivars)) {
        ivars->outPipe->ClearStall(true);
    }
    return ret;
}

kern_return_t PhastPhotoUSBDriver::BulkRead(IOMemoryDescriptor *into, uint32_t maxLength, uint32_t timeoutMs,
                                            uint32_t *received)
{
    *received = 0;
    if (isStopping(ivars) || !ivars->inPipe) return kIOReturnNotAttached;
    if (!into || maxLength == 0 || maxLength > PPUSB_MAX_TRANSFER) return kIOReturnBadArgument;
    TransferGuard transfer(&ivars->inFlight);
    if (!transfer.acquired()) return kIOReturnBusy;
    // The controller writes straight into `into` (the caller's buffer, or the user client's small buffer).
    // Copying into a CPU mapping of the caller's buffer instead crashed: on iPadOS that mapping is read-only,
    // even through a kIOMemoryDirectionIn sub-descriptor (SIGBUS, iPad Pro M1, iPadOS 27).
    uint32_t got = 0;
    kern_return_t ret = ivars->inPipe->IO(into, maxLength, &got, timeoutMs);
    if (ret != kIOReturnSuccess) {
        if (ret != kIOReturnTimeout && ret != kIOReturnAborted && !isStopping(ivars)) ivars->inPipe->ClearStall(true);
        return ret;
    }
    *received = got > maxLength ? maxLength : got;
    return kIOReturnSuccess;
}

// Terminates the device and everything above it, this driver included; a new instance is started when the
// device comes back. The app must close its connection and open a new one.
kern_return_t PhastPhotoUSBDriver::ResetDevice()
{
    if (isStopping(ivars) || !ivars->interface) return kIOReturnNotAttached;
    IOUSBHostDevice *device = nullptr;
    kern_return_t ret = ivars->interface->CopyDevice(&device);
    if (ret != kIOReturnSuccess) return ret;
    ret = device->Reset();
    device->release();
    return ret;
}

void IMPL(PhastPhotoUSBDriver, ButtonComplete)
{
    IOLockLock(ivars->buttonLock);
    // Ignore a late callback for a cancelled read. Never dereference its action.
    if (ivars->pending && action == ivars->pending) {
        OSSafeReleaseNULL(ivars->pending);
        ivars->result = (status == kIOReturnSuccess && actualByteCount != 8) ? kIOReturnUnderrun : status;
    }
    IOLockUnlock(ivars->buttonLock);
}

kern_return_t PhastPhotoUSBDriver::Button(IOUserClient *client, uint64_t selector, uint64_t *output)
{
    IOLockLock(ivars->buttonLock);
    kern_return_t ret = kIOReturnSuccess;
    if (isStopping(ivars) || ivars->owner != client) {
        ret = kIOReturnNotAttached;
    } else if (!ivars->buttonPipe) {
        ret = kIOReturnUnsupported;
    } else if (selector == kPPUSBSelectorButtonCancel) {
        ret = cancelButton(ivars);
    } else if (selector == kPPUSBSelectorButtonStart) {
        if (ivars->report) {
            ret = kIOReturnBusy;
        } else {
            OSAction *action = nullptr;
            ret = CreateActionButtonComplete(0, &action);
            if (ret == kIOReturnSuccess) {
                ret = ivars->interface->CreateIOBuffer(kIOMemoryDirectionInOut, 8, &ivars->report);
                if (ret == kIOReturnSuccess) ret = ivars->report->SetLength(8);
                if (ret == kIOReturnSuccess) ret = ivars->buttonPipe->AsyncIO(ivars->report, 8, action, 0);
                if (ret == kIOReturnSuccess) {
                    ivars->pending = action;
                } else {
                    OSSafeReleaseNULL(ivars->report);
                    action->release();
                }
            }
        }
    } else if (selector == kPPUSBSelectorButtonPoll && output) {
        output[0] = output[1] = 0;
        if (!ivars->report) {
            ret = kIOReturnNotReady;
        } else if (!ivars->pending) {
            IOAddressSegment segment = {};
            ret = ivars->result;
            if (ret == kIOReturnSuccess) ret = ivars->report->GetAddressRange(&segment);
            if (ret == kIOReturnSuccess) {
                memcpy(&output[1], reinterpret_cast<const void *>(segment.address), 8);
                output[0] = 1;
            }
            OSSafeReleaseNULL(ivars->report);
        }
    } else {
        ret = kIOReturnBadArgument;
    }
    IOLockUnlock(ivars->buttonLock);
    return ret;
}
