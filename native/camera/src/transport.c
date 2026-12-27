/* Transport of the ptp2 driver, replacing camlibs/ptp2/usb.c of libgphoto2: the same functions on
 * top of channel.h.
 *
 * ptp2 sends the command first and then reads data, writes data or waits for the response. The
 * channel of the system needs the command and the direction of the data in one call, so
 * ptp_usb_sendreq only stores the command, and the function called next sends it. */
#include "config.h"

#include <stdlib.h>
#include <string.h>

#include <gphoto2/gphoto2-library.h>
#include <gphoto2/gphoto2-port-library.h>
#include <gphoto2/gphoto2-port-locking.h>
#include <gphoto2/gphoto2-port-log.h>
#include <gphoto2/gphoto2-result.h>

#include <ltdl.h>

#undef ARRAYSIZE /* windows.h defines one too */
#include "ptp.h"
#include "ptp-private.h"

#include "channel.h"
#include "transport.h"

static struct channel_message command, reply;
static int replied;
static uint32_t deletable;

void transport_allow_delete (uint32_t handle) { deletable = handle; }

/* Commands that are never sent: those that delete photos, change the card, format, power off, reset
 * or update the firmware. */
static int
is_forbidden (const PTPParams *params, const PTPContainer *req)
{
	switch (req->Code) {
	case PTP_OC_DeleteObject:
		if (deletable && req->Param1 == deletable) {
			deletable = 0;
			return 0;
		}
	case PTP_OC_SendObjectInfo:
	case PTP_OC_SendObject:
	case PTP_OC_FormatStore:
	case PTP_OC_ResetDevice:
	case PTP_OC_SetObjectProtection:
	case PTP_OC_PowerDown:
	case PTP_OC_ResetDevicePropValue:
	case PTP_OC_MoveObject:
	case PTP_OC_CopyObject:
		return 1;
	}
	if (params->deviceinfo.VendorExtensionID != PTP_VENDOR_PANASONIC)
		return 0;
	switch (req->Code) {
	case PTP_OC_PANASONIC_9406: /* format, clean the sensor, update the firmware */
	case PTP_OC_PANASONIC_PowerControl:
	case PTP_OC_PANASONIC_SendDataInfo:
	case PTP_OC_PANASONIC_StartSendData:
		return 1;
	}
	return 0;
}

static uint16_t
run (enum channel_direction direction, const uint8_t *data, size_t size, channel_sink sink, void *context)
{
	struct timeval start = time_now ();
	int result = channel_run (&command, direction, data, size, sink, context, &reply);

	replied = result == GP_OK;
	gp_log (result == GP_OK ? GP_LOG_DEBUG : GP_LOG_ERROR, "camera",
		"%04x(%d: %x %x %x %x) -> %04x, %d ms%s%s", command.code, command.count,
		command.params[0], command.params[1], command.params[2], command.params[3],
		replied ? reply.code : 0, time_since (start),
		result == GP_OK ? "" : ", ", result == GP_OK ? "" : gp_port_result_as_string (result));
	if (result == GP_OK)
		return PTP_RC_OK;
	return result == GP_ERROR_IO_USB_FIND ? PTP_ERROR_NODEVICE : PTP_ERROR_IO;
}

uint16_t
ptp_usb_sendreq (PTPParams *params, PTPContainer *req, int dataphase)
{
	if (is_forbidden (params, req)) {
		GP_LOG_E ("%04x is not allowed", req->Code);
		return PTP_RC_OperationNotSupported;
	}
	command = (struct channel_message) {
		req->Code, req->Nparam, { req->Param1, req->Param2, req->Param3, req->Param4, req->Param5 },
	};
	replied = 0;
	/* The driver of the system keeps the session open. */
	if (req->Code == PTP_OC_OpenSession || req->Code == PTP_OC_CloseSession) {
		reply = (struct channel_message) { .code = PTP_RC_OK };
		replied = 1;
	}
	return PTP_RC_OK;
}

uint16_t
ptp_usb_senddata (PTPParams *params, PTPContainer *ptp, uint64_t size, PTPDataHandler *handler)
{
	unsigned long got = 0;
	unsigned char *data = malloc (size + 1);
	uint16_t ret;

	if (!data)
		return PTP_RC_GeneralError;
	ret = handler->getfunc (params, handler->priv, size, data, &got);
	if (ret == PTP_RC_OK)
		ret = got == size ? run (CHANNEL_WRITE, data, size, NULL, NULL) : PTP_RC_GeneralError;
	free (data);
	return ret;
}

struct sink {
	PTPParams *params;
	PTPDataHandler *handler;
	uint16_t ret;
};

static void
put (void *context, const uint8_t *data, size_t size)
{
	struct sink *sink = context;

	if (sink->ret == PTP_RC_OK)
		sink->ret = sink->handler->putfunc (sink->params, sink->handler->priv, size, (unsigned char *) data);
}

uint16_t
ptp_usb_getdata (PTPParams *params, PTPContainer *ptp, PTPDataHandler *handler)
{
	struct sink sink = { params, handler, PTP_RC_OK };
	uint16_t ret = run (CHANNEL_READ, NULL, 0, put, &sink);

	return ret == PTP_RC_OK ? sink.ret : ret;
}

uint16_t
ptp_usb_getresp (PTPParams *params, PTPContainer *resp)
{
	if (!replied) {
		uint16_t ret = run (CHANNEL_NO_DATA, NULL, 0, NULL, NULL);
		if (ret != PTP_RC_OK)
			return ret;
	}
	replied = 0;
	if (reply.code != PTP_RC_OK) {
		const char *name = ptp_get_opcode_name (params, command.code);
		const char *why = ptp_strerror (reply.code, params->deviceinfo.VendorExtensionID);

		if (!strncmp (name, "Unknown", 7))
			name = "command";
		gp_log (GP_LOG_ERROR, "camera", "refused %s %04x (%x %x %x): %s %04x", name, command.code,
			command.params[0], command.params[1], command.params[2], why ? why : "answer", reply.code);
	}
	resp->Code = reply.code;
	resp->SessionID = params->session_id;
	resp->Transaction_ID = params->transaction_id - 1;
	resp->Nparam = reply.count;
	resp->Param1 = reply.params[0];
	resp->Param2 = reply.params[1];
	resp->Param3 = reply.params[2];
	resp->Param4 = reply.params[3];
	resp->Param5 = reply.params[4];
	return reply.code;
}

static uint16_t
next_event (PTPParams *params, PTPContainer *event, int wait)
{
	struct channel_message message;

	if (!channel_event (&message)) {
		if (channel_lost ())
			return PTP_ERROR_NODEVICE;
		if (wait <= 0)
			return PTP_ERROR_TIMEOUT;
		channel_wait (wait);
		if (!channel_event (&message))
			return channel_lost () ? PTP_ERROR_NODEVICE : PTP_ERROR_TIMEOUT;
	}
	memset (event, 0, sizeof (*event));
	event->Code = message.code;
	event->SessionID = params->session_id;
	event->Nparam = message.count;
	event->Param1 = message.params[0];
	event->Param2 = message.params[1];
	event->Param3 = message.params[2];
	return PTP_RC_OK;
}

uint16_t
ptp_usb_event_wait (PTPParams *params, PTPContainer *event)
{
	int timeout = 0;

	gp_port_get_timeout (((PTPData *) params->data)->camera->port, &timeout);
	return next_event (params, event, timeout);
}

uint16_t
ptp_usb_event_check (PTPParams *params, PTPContainer *event)
{
	return next_event (params, event, 50);
}

uint16_t
ptp_usb_event_check_queue (PTPParams *params, PTPContainer *event)
{
	return next_event (params, event, 0);
}

/* USB control requests, which the channel of the system does not offer. */
uint16_t ptp_usb_control_get_extended_event_data (PTPParams *params, char *buffer, int *size) { return PTP_ERROR_IO; }
uint16_t ptp_usb_control_get_device_status (PTPParams *params, char *buffer, int *size) { return PTP_ERROR_IO; }
uint16_t ptp_usb_control_device_reset_request (PTPParams *params) { return PTP_RC_OK; }
uint16_t ptp_usb_control_cancel_request (PTPParams *params, uint32_t transaction) { return PTP_RC_OK; }

/* Port: its path is the one for channel_open. */
static int
port_open (GPPort *port)
{
	GPPortInfo info;
	char *path;
	int result = gp_port_get_info (port, &info);

	if (result == GP_OK)
		result = gp_port_info_get_path (info, &path);
	return result == GP_OK ? channel_open (path) : result;
}

static int
port_close (GPPort *port)
{
	channel_close ();
	return GP_OK;
}

static int port_ok (GPPort *port) { return GP_OK; }
static int port_find (GPPort *port, int vendor, int product) { return GP_OK; }

static GPPortOperations *
port_operations (void)
{
	/* freed when the port is closed */
	GPPortOperations *operations = calloc (1, sizeof (*operations));

	if (operations)
		*operations = (GPPortOperations) {
			.init = port_ok,
			.exit = port_ok,
			.open = port_open,
			.close = port_close,
			.update = port_ok,
			.find_device = port_find,
		};
	return operations;
}

void *
lt_dlsym (lt_dlhandle handle, const char *symbol)
{
	if (!strcmp (symbol, "camera_init"))
		return camera_init;
	if (!strcmp (symbol, "gp_port_library_operations"))
		return port_operations;
	return NULL;
}

void gpi_libltdl_lock (void) {}
void gpi_libltdl_unlock (void) {}
