/* Communication with the camera. One camera is open at a time, one command runs at a time, and all
 * calls come from the same thread. Only channel_wake may be called from another one.
 *
 * channel_wpd.cpp uses the camera channel of Windows, test/fake_camera.c is a fake camera that
 * answers according to the protocol. Return values are GP_OK or GP_ERROR_… */
#ifndef LIGHTKILN_CHANNEL_H
#define LIGHTKILN_CHANNEL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct channel_camera {
	char port[32];  /* usb:04da,2382. With several cameras of a model the second is usb:04da,2382,1 */
	char name[128]; /* name shown by the system, UTF-8 */
	int vendor, product;
};

enum channel_direction { CHANNEL_NO_DATA, CHANNEL_READ, CHANNEL_WRITE };

/* Commands, responses and events have the same form. */
struct channel_message {
	uint16_t code;
	int count;
	uint32_t params[5];
};

typedef void (*channel_sink) (void *context, const uint8_t *data, size_t size);

/* Fills cameras and returns how many there are. GP_ERROR_LIBRARY when the system has no camera
 * channel. */
int channel_list (struct channel_camera *cameras, int max);

int  channel_open (const char *port);
void channel_close (void);

/* Whether the camera is gone (unplugged or switched off). */
int channel_lost (void);

/* Sends a command and waits for the response. CHANNEL_READ passes data to sink in chunks,
 * CHANNEL_WRITE takes it from data. Also GP_OK when the camera refuses: the response code is in
 * reply. */
int channel_run (const struct channel_message *command, enum channel_direction direction,
		 const uint8_t *data, size_t size,
		 channel_sink sink, void *context,
		 struct channel_message *reply);

/* Takes the oldest event. Returns 0 when there is none. */
int channel_event (struct channel_message *event);

/* Returns whether the queue was full and dropped its oldest events, and resets that. A drop does not
 * count when nobody has taken an event since the previous one. */
int channel_dropped (void);

/* Waits for a new event, for the camera to go away, for channel_wake or for the timeout. Counts
 * what happened since the last wait, but not older events that nobody took. */
void channel_wait (int milliseconds);
void channel_wake (void);

#ifdef __cplusplus
}
#endif

#endif
