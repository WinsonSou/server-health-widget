/* IOHID temperature reader. The event-system entry points are private, so they are
   resolved with dlsym instead of linked from public headers. */

#include "hid.h"

#include <dlfcn.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>

typedef void *(*CreateFn)(void *, int, void *);
typedef CFArrayRef (*CopyServicesFn)(void *);
typedef CFTypeRef (*CopyPropertyFn)(void *, void *);
typedef void *(*CopyEventFn)(void *, int, int, int);
typedef double (*GetFloatFn)(void *, int);

static CreateFn pCreate;
static CopyServicesFn pCopyServices;
static CopyPropertyFn pCopyProperty;
static CopyEventFn pCopyEvent;
static GetFloatFn pGetFloat;

static CFArrayRef gServices;

/* kIOHIDEventTypeTemperature and the temperature field of its payload. */
enum { kEventTypeTemperature = 15, kFieldTemperature = 15 << 16 };

void *hid_open(void)
{
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!handle)
        return NULL;

    pCreate = (CreateFn)dlsym(handle, "IOHIDEventSystemClientCreateWithType");
    pCopyServices = (CopyServicesFn)dlsym(handle, "IOHIDEventSystemClientCopyServices");
    pCopyProperty = (CopyPropertyFn)dlsym(handle, "IOHIDServiceClientCopyProperty");
    pCopyEvent = (CopyEventFn)dlsym(handle, "IOHIDServiceClientCopyEvent");
    pGetFloat = (GetFloatFn)dlsym(handle, "IOHIDEventGetFloatValue");
    if (!pCreate || !pCopyServices || !pCopyProperty || !pCopyEvent || !pGetFloat)
        return NULL;

    /* Three arguments: (allocator, type = 1, options). Two arguments segfaults. */
    void *client = pCreate(NULL, 1, NULL);
    if (!client)
        return NULL;

    gServices = pCopyServices(client);
    return client;
}

int hid_temps(HIDSample *out, int max)
{
    if (!gServices || !out || max <= 0)
        return 0;

    CFStringRef key = CFSTR("Product");
    CFIndex count = CFArrayGetCount(gServices);
    int written = 0;

    for (CFIndex i = 0; i < count && written < max; i++) {
        void *service = (void *)CFArrayGetValueAtIndex(gServices, i);
        if (!service)
            continue;

        void *event = pCopyEvent(service, kEventTypeTemperature, 0, 0);
        if (!event)
            continue;

        CFTypeRef product = pCopyProperty(service, (void *)key);
        if (!product || CFGetTypeID(product) != CFStringGetTypeID()) {
            CFRelease(event);
            if (product)
                CFRelease(product);
            continue;
        }

        HIDSample *sample = &out[written];
        if (CFStringGetCString((CFStringRef)product, sample->name, sizeof(sample->name),
                               kCFStringEncodingUTF8)) {
            sample->value = pGetFloat(event, kFieldTemperature);
            written++;
        }
        CFRelease(product);
        CFRelease(event);
    }
    return written;
}
