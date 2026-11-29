#ifndef HID_H
#define HID_H

typedef struct {
    char name[64];
    double value;
} HIDSample;

/* Returns an opaque IOHIDEventSystemClient with its service list cached, or NULL. */
void *hid_open(void);

/* Fills out[] with every temperature service, returns the count (0 on failure). */
int hid_temps(HIDSample *out, int max);

#endif
