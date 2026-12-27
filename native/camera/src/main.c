/* Tethers a camera over USB. Command line and output follow gphoto2:
 *
 *   lightkiln_camera --auto-detect
 *   lightkiln_camera --port <port> --capture-tethered [--filename %f.%C] [--debug-logfile <file>]
 *
 * Saves photos in the current directory, named tmpfile… until complete. The copy on the card is not
 * touched. Photos that exist only in the memory of the camera are released there once saved.
 * A line "capture" on standard input takes a photo; "quit" or end of input shuts down. A photo that
 * is being received is then abandoned if it is on the card, and finished if it is only in memory.
 * When the camera disconnects, it waits for it to return and also fetches what was shot meanwhile,
 * but not photos from before the start.
 * Failures are lines "*** Error: …" on standard error. Its other lines are details for a log: what the
 * camera refused, and errors of the driver. */
#include "config.h"

#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

#include <gphoto2/gphoto2-camera.h>
#include <gphoto2/gphoto2-library.h>
#include <gphoto2/gphoto2-port-log.h>
#include <gphoto2/gphoto2-setting.h>
#include "gphoto2-port-info.h"

#undef ARRAYSIZE /* windows.h defines one too */
#include "ptp.h"
#include "ptp-private.h"

#include "channel.h"
#include "transport.h"

enum { EXIT_USAGE = 2, EXIT_NO_CHANNEL = 3, EXIT_NO_CAMERA = 4 };

#define IDLE_MS		200	/* how often to poll an idle camera, for brands without events */
#define RECONNECT_MS	500
#define MAX_FAILURES	5	/* disconnect and connect again after this many failures in a row */
#define BUSY_MS		3000	/* how long to retry the shutter while the camera is busy */
#define EXIT_MS		1500	/* longest time for shutting down */
#define MEMORY_MS	3500	/* longest time for finishing a photo that is only in camera memory */
#define REPEAT_MS	10000	/* an error that comes again within this time is printed once */
#define NAME_SIZE	128

static volatile int quitting;
static volatile int keeps_on; /* the driver may be fetching a photo that is only in camera memory: finish it before quitting */
static volatile long captures; /* photos requested but not taken yet */
static uint32_t chunk_size; /* 0: depends on the brand */

static void
say (FILE *stream, const char *format, ...)
{
	char line[1024];
	va_list args;

	va_start (args, format);
	vsnprintf (line, sizeof (line), format, args);
	va_end (args);
	fprintf (stream, "%s\n", line);
	fflush (stream);
	GP_LOG_D ("%s", line);
}

/* ---- Standard input ---- */

static void
sleep_and_exit (void)
{
	for (int waited = 0; keeps_on && waited < MEMORY_MS; waited += 50)
		usleep (50 * 1000);
	usleep (EXIT_MS * 1000);
	_exit (0);
}

static void
read_commands (void)
{
	char line[64];

	while (fgets (line, sizeof (line), stdin)) {
		line[strcspn (line, "\r\n")] = 0;
		if (!strcmp (line, "quit"))
			break;
		if (!strcmp (line, "capture"))
			__atomic_add_fetch (&captures, 1, __ATOMIC_SEQ_CST);
		channel_wake ();
	}
	quitting = 1;
	channel_wake ();
	sleep_and_exit ();
}

#ifdef _WIN32
static DWORD WINAPI command_thread (void *unused) { read_commands (); return 0; }
static void start_command_thread (void) { CloseHandle (CreateThread (NULL, 0, command_thread, NULL, 0, NULL)); }
#else
static void *command_thread (void *unused) { read_commands (); return NULL; }
static void start_command_thread (void) { pthread_t thread; pthread_create (&thread, NULL, command_thread, NULL); }
#endif

/* Error text of the driver. It sometimes recovers by itself, so keep the text and show it only when
 * the operation really fails. */

static char reason[256];

static void
on_error (GPContext *context, const char *text, void *data)
{
	snprintf (reason, sizeof (reason), "%s", text);
}

static int
cannot_save (void)
{
	snprintf (reason, sizeof (reason), "cannot save: %s", strerror (errno));
	return GP_ERROR_IO_WRITE;
}

static void
fail (const char *what, int result)
{
	say (stderr, "*** Error: %s: %s", what, reason[0] ? reason : gp_result_as_string (result));
	reason[0] = 0;
}

/* Settings of the driver: store photos on the card and not only on the computer, and focus as usual
 * when the computer releases the shutter. */
static int
get_setting (char *id, char *key, char *value, void *data)
{
	const char *found = !strcmp (key, "capturetarget") ? "card" : !strcmp (key, "autofocus") ? "on" : NULL;

	strcpy (value, found ? found : "");
	return found ? GP_OK : GP_ERROR;
}

static int
set_setting (char *id, char *key, char *value, void *data)
{
	return GP_OK;
}

/* ---- Camera model ---- */

/* Looks the camera up in the model table of the driver. A new model that is not in it gets the entry
 * of the last model of the same brand with remote capture: the driver goes by the model and the
 * commands that the camera itself reports. */
static int
find_abilities (const struct channel_camera *camera, CameraAbilities *abilities)
{
	CameraAbilitiesList *list;
	CameraAbilities each;
	int exact = 0;

	memset (abilities, 0, sizeof (*abilities));
	gp_abilities_list_new (&list);
	camera_abilities (list);
	for (int i = 0; !exact && i < gp_abilities_list_count (list); i++) {
		gp_abilities_list_get_abilities (list, i, &each);
		if (each.usb_vendor != camera->vendor)
			continue;
		exact = each.usb_product == camera->product;
		if (exact || (each.operations & GP_OPERATION_CAPTURE_PREVIEW))
			*abilities = each;
	}
	gp_abilities_list_free (list);
	strcpy (abilities->library, "ptp2");
	return abilities->operations & GP_OPERATION_CAPTURE_IMAGE;
}

static int
auto_detect (void)
{
	struct channel_camera cameras[16];
	CameraAbilities abilities;
	int count = channel_list (cameras, 16);

	if (count < 0) {
		fail ("no camera channel", count);
		return EXIT_NO_CHANNEL;
	}
	say (stdout, "%-30s  %s", "Model", "Port");
	say (stdout, "----------------------------------------------------------");
	for (int i = 0; i < count && i < 16; i++)
		if (find_abilities (&cameras[i], &abilities))
			say (stdout, "%-30s  %s", cameras[i].name, cameras[i].port);
		else
			say (stderr, "not supported: %04x:%04x", cameras[i].vendor, cameras[i].product);
	return 0;
}

/* ---- Connect and disconnect ---- */

static int
find_camera (const char *port, struct channel_camera *camera, CameraAbilities *abilities)
{
	struct channel_camera cameras[16];
	int count = channel_list (cameras, 16);

	for (int i = 0; i < count && i < 16; i++) {
		if (strcmp (cameras[i].port, port) || !find_abilities (&cameras[i], abilities))
			continue;
		*camera = cameras[i];
		return GP_OK;
	}
	return count < 0 ? count : GP_ERROR_IO_USB_FIND;
}

/* Replaces the folder function of the driver, which queries every file in a folder and is slow with
 * many photos on the card. Only paths of new photos must be found, so the cards and folders already
 * seen are enough, and every level returns all names.
 * The cards also come from the info of the photos, because Panasonic returns an empty list.
 * There are no functions to write or delete files, so files on the camera cannot be changed. */
static int
list_folders (CameraFilesystem *fs, const char *folder, CameraList *list, void *data, GPContext *context)
{
	PTPParams *params = data;
	char name[32];

	for_each (PTPObject *, object, params->objects) {
		if (!(object->flags & PTPOBJECT_OBJECTINFO_LOADED))
			continue;
		snprintf (name, sizeof (name), "store_%08x", object->oi.StorageID);
		if (gp_list_find_by_name (list, NULL, name) != GP_OK)
			gp_list_append (list, name, NULL);
		if (object->oi.ObjectFormat == PTP_OFC_Association)
			gp_list_append (list, object->oi.Filename, NULL);
	}
	return GP_OK;
}

static int
list_files (CameraFilesystem *fs, const char *folder, CameraList *list, void *data, GPContext *context)
{
	return GP_OK;
}

static int
get_info (CameraFilesystem *fs, const char *folder, const char *name, CameraFileInfo *info, void *data, GPContext *context)
{
	return GP_ERROR_FILE_NOT_FOUND;
}

static int
get_file (CameraFilesystem *fs, const char *folder, const char *name, CameraFileType type, CameraFile *file, void *data, GPContext *context)
{
	return GP_ERROR_FILE_NOT_FOUND;
}

static int
open_camera (const char *port, const CameraAbilities *abilities, GPContext *context, Camera **camera)
{
	static CameraFilesystemFuncs files = {
		.folder_list_func = list_folders,
		.file_list_func = list_files,
		.get_info_func = get_info,
		.get_file_func = get_file,
	};
	GPPortInfo info;
	int result = gp_camera_new (camera);

	if (result != GP_OK)
		return result;
	gp_camera_set_abilities (*camera, *abilities);
	gp_port_info_new (&info);
	gp_port_info_set_type (info, GP_PORT_USB);
	gp_port_info_set_name (info, "");
	gp_port_info_set_path (info, port);
	info->library_filename = strdup ("built in");
	result = gp_camera_set_port_info (*camera, info);
	if (result == GP_OK)
		result = gp_camera_init (*camera, context);
	if (result == GP_OK)
		result = gp_filesystem_set_funcs ((*camera)->fs, &files, &(*camera)->pl->params);
	if (result != GP_OK) {
		gp_camera_unref (*camera);
		*camera = NULL;
	}
	return result;
}

/* Photos shot while disconnected are known only by handle: the first listing gives those already
 * present, and handles added in a later one are new. */

static PTPObjectHandles known;
static int has_list; /* a listing has succeeded */

static int
has_handle (const PTPObjectHandles *handles, uint32_t handle)
{
	for_each (uint32_t *, each, *handles)
		if (*each == handle)
			return 1;
	return 0;
}

static int
add_event (PTPParams *params, uint32_t handle)
{
	if (params->deviceinfo.VendorExtensionID == PTP_VENDOR_CANON &&
	    ptp_operation_issupported (params, PTP_OC_CANON_EOS_GetEvent)) {
		PTPCanonEOSEvent event = { .type = PTP_EOSEvent_ObjectAdded };
		event.u.object.Handle = handle;
		array_push_back (&params->eos_events, event);
	} else {
		PTPContainer event = { .Code = PTP_EC_ObjectAdded, .Nparam = 1, .Param1 = handle };
		ptp_add_event (params, &event);
	}
	return GP_OK;
}

static uint32_t
le32 (const unsigned char *bytes)
{
	return bytes[0] | bytes[1] << 8 | bytes[2] << 16 | (uint32_t) bytes[3] << 24;
}

/* Lists all objects in the camera. Unlike the library function, it reports a refusal instead of
 * returning an empty list. */
static uint16_t
list_all (PTPParams *params, PTPObjectHandles *handles)
{
	PTPContainer ptp = { .Code = PTP_OC_GetObjectHandles, .Nparam = 3, .Param1 = PTP_HANDLER_SPECIAL };
	unsigned char *data = NULL;
	unsigned int size = 0;
	uint16_t result = ptp_transaction (params, &ptp, PTP_DP_GETDATA, 0, &data, &size);

	/* A count, followed by 4 bytes per handle. */
	if (result == PTP_RC_OK && size >= 4)
		for (uint32_t i = 0; i < le32 (data) && i < (size - 4) / 4; i++)
			array_push_back (handles, le32 (data + 4 + 4 * i));
	free (data);
	return result;
}

/* Whether the listed photos are all in camera memory. A tethered Fujifilm hides its card, and only
 * when tethered does it report the free memory. */
static int
fuji_in_memory (PTPParams *params)
{
	return params->deviceinfo.VendorExtensionID == PTP_VENDOR_FUJI &&
	       ptp_property_issupported (params, PTP_DPC_FUJI_FreeSDRAMImages);
}

static void
find_missed (Camera *camera)
{
	PTPParams *params = &camera->pl->params;
	PTPObjectHandles now = {0};
	uint32_t gone = 0;
	/* Not on the computer yet, so none of them count as already present. */
	int all_new = fuji_in_memory (params);

	/* Sony cannot list while tethered. The photos stay in its memory and arrive after connecting. */
	if (params->deviceinfo.VendorExtensionID == PTP_VENDOR_SONY || LOG_ON_PTP_E (list_all (params, &now)) != PTP_RC_OK)
		return;
	for_each (uint32_t *, handle, known)
		gone += !has_handle (&now, *handle);
	if (!all_new && (!has_list || gone * 2 > known.len)) {
		/* Most of the old ones are gone: another card, or the camera has numbered its files again. The new
 * ones cannot be told apart. */
		free_array (&known);
		known = now;
	} else {
		for_each (uint32_t *, handle, now)
			if (!has_handle (&known, *handle))
				add_event (params, *handle);
		free_array (&now);
	}
	has_list = 1;
	/* Fujifilm does not report new photos. The driver treats those missing in its cache as new. */
	if (params->deviceinfo.VendorExtensionID == PTP_VENDOR_FUJI)
		for_each (uint32_t *, handle, known) {
			PTPObject *object;
			ptp_find_or_insert_object_in_cache (params, *handle, &object);
		}
}

static int
remember_handle (uint32_t handle)
{
	if (!has_handle (&known, handle))
		array_push_back (&known, handle);
	return GP_OK;
}

/* ---- Receive photos ---- */

/* Photos already received. One can arrive twice: with two cards that store the same, or when both the
 * system and the camera report it. */
typedef struct {
	uint32_t handle, storage;
	char name[NAME_SIZE];
	uint64_t size;
	time_t time;
} Photo;
static ARRAY_OF(Photo) received;

static int
is_received (const Photo *photo)
{
	for_each (Photo *, each, received)
		if (each->size == photo->size && each->time == photo->time && !strcmp (each->name, photo->name) &&
		    (each->handle == photo->handle || each->storage != photo->storage))
			return 1;
	return 0;
}

static int
add_received (const Photo *photo)
{
	array_push_back (&received, *photo);
	return GP_OK;
}

/* Releases a photo that is only in the memory of the camera and not on a card, or the memory fills
 * up. Returns whether it was released. */
static int
release_memory (Camera *camera, uint32_t handle)
{
	PTPParams *params = &camera->pl->params;
	uint32_t in_memory = camera->pl->in_memory;

	switch (params->deviceinfo.VendorExtensionID) {
	case PTP_VENDOR_CANON:
		return in_memory && LOG_ON_PTP_E (ptp_canon_eos_transfercomplete (params, in_memory)) == PTP_RC_OK;
	case PTP_VENDOR_NIKON:
		return in_memory && ptp_operation_issupported (params, PTP_OC_NIKON_DelImageSDRAM) &&
		       LOG_ON_PTP_E (ptp_nikon_delete_sdram_image (params, in_memory)) == PTP_RC_OK;
	case PTP_VENDOR_FUJI:
		if (!handle || !fuji_in_memory (params))
			return 0;
		transport_allow_delete (handle);
		return LOG_ON_PTP_E (ptp_deleteobject (params, handle, 0)) == PTP_RC_OK;
	}
	return 0;
}

/* The photo is saved on the computer. */
static int
finish_photo (Camera *camera, uint32_t handle)
{
	return release_memory (camera, handle) ? GP_OK : remember_handle (handle);
}

static const char *temporary = "tmpfile";

/* Renames the complete file to its final name. Does not overwrite an existing one. */
static int
finish_file (const char *camera_name)
{
	char name[NAME_SIZE], target[NAME_SIZE + 16];
	const char *extension;

	/* The driver puts capt_ in front of the names of photos in the memory of Sony cameras. */
	snprintf (name, sizeof (name), "%.*s", NAME_SIZE - 1, strncmp (camera_name, "capt_", 5) ? camera_name : camera_name + 5);
	for (char *c = name; *c; c++)
		if ((unsigned char) *c < ' ' || strchr ("<>:\"/\\|?*", *c))
			*c = '_';
	extension = strrchr (name, '.');
	if (!extension)
		extension = name + strlen (name);
	snprintf (target, sizeof (target), "%s", name);
	for (int i = 1; !access (target, F_OK); i++)
		snprintf (target, sizeof (target), "%.*s_%d%s", (int) (extension - name), name, i, extension);
	if (rename (temporary, target))
		return cannot_save ();
	say (stdout, "Saving file as %s", target);
	return GP_OK;
}

/* While it takes a photo, a Panasonic refuses the next one with an error that says nothing about it. */
static int
is_busy (Camera *camera, int result)
{
	return result == GP_ERROR_CAMERA_BUSY ||
	       (result == GP_ERROR && camera->pl->params.deviceinfo.VendorExtensionID == PTP_VENDOR_PANASONIC);
}

static void
capture (Camera *camera, GPContext *context)
{
	struct timeval start = time_now ();
	int result;

	__atomic_sub_fetch (&captures, 1, __ATOMIC_SEQ_CST);
	reason[0] = 0;
	while (is_busy (camera, result = gp_camera_trigger_capture (camera, context)) &&
	       time_since (start) < BUSY_MS && !quitting && !channel_lost ())
		usleep (100 * 1000);
	if (result == GP_OK)
		say (stdout, "Capturing");
	else if (!channel_lost ())
		fail ("capture failed", result);
}

/* The event has only the path. The driver has just read the info of the photo, so it is in the
 * cache. */
static PTPObject *
find_object (PTPParams *params, const CameraFilePath *path)
{
	unsigned long storage;

	if (sscanf (path->folder, "/store_%8lx", &storage) != 1)
		return NULL;
	for_each (PTPObject *, object, params->objects) {
		PTPObject *parent;

		if (!(object->flags & PTPOBJECT_OBJECTINFO_LOADED) || object->oi.StorageID != storage ||
		    strcmp (object->oi.Filename, path->name))
			continue;
		if (!object->oi.ParentObject ||
		    (ptp_find_object_in_cache (params, object->oi.ParentObject, &parent) == PTP_RC_OK &&
		     parent->oi.Filename && !strcmp (parent->oi.Filename, strrchr (path->folder, '/') + 1)))
			return object;
	}
	return NULL;
}

static uint16_t
write_data (PTPParams *params, void *file, unsigned long size, unsigned char *data)
{
	return fwrite (data, 1, size, file) == size ? PTP_RC_OK : PTP_RC_GeneralError;
}

/* Reads in chunks, so that the shutter can be released in between. Fujifilm does not know the
 * command for a part of a file. */
static uint16_t
read_object (Camera *camera, GPContext *context, uint32_t handle, uint64_t size, FILE *file)
{
	PTPParams *params = &camera->pl->params;
	PTPDataHandler handler = { .putfunc = write_data, .priv = file };
	/* Larger chunks are faster but delay the shutter. The Canon EOS R accepts at most 1 MB. */
	uint32_t chunk = chunk_size ? chunk_size : params->deviceinfo.VendorExtensionID == PTP_VENDOR_PANASONIC ? 4 << 20 : 1 << 20;

	if (!ptp_operation_issupported (params, PTP_OC_GetPartialObject) ||
	    params->deviceinfo.VendorExtensionID == PTP_VENDOR_FUJI)
		return ptp_getobject_to_handler (params, handle, &handler);
	for (uint64_t offset = 0; offset < size;) {
		uint32_t length = size - offset < chunk ? size - offset : chunk;
		unsigned char *data = NULL;
		uint16_t ret;

		if (quitting && !keeps_on)
			return PTP_ERROR_CANCEL;
		if (captures)
			capture (camera, context);
		ret = ptp_getpartialobject (params, handle, offset, length, &data, &length);
		if (ret == PTP_RC_OK)
			ret = length ? write_data (params, file, length, data) : PTP_ERROR_IO;
		free (data);
		if (ret != PTP_RC_OK)
			return ret;
		offset += length;
	}
	return PTP_RC_OK;
}

static int
receive (Camera *camera, GPContext *context, const CameraFilePath *path)
{
	PTPParams *params = &camera->pl->params;
	Photo photo = {0};
	CameraFileInfo info;
	CameraFile *memory = NULL;
	PTPObject *object = find_object (params, path);
	uint32_t handle = 0;
	FILE *file;
	int result, is_full;

	snprintf (photo.name, sizeof (photo.name), "%s", path->name);
	if (object) {
		/* It is on the card: do not finish it when quitting. */
		if (!camera->pl->in_memory && !fuji_in_memory (params))
			keeps_on = 0;
		handle = photo.handle = object->oid;
		photo.storage = object->oi.StorageID;
		photo.size = object->oi.ObjectSize;
		photo.time = object->oi.CaptureDate;
		if (is_received (&photo))
			return finish_photo (camera, handle);
	}
	if (gp_camera_file_get_info (camera, path->folder, path->name, &info, context) == GP_OK &&
	    (info.file.fields & GP_FILE_INFO_TYPE) && !strncmp (info.file.type, "video/", 6)) {
		say (stdout, "Skipping %s", path->name);
		return remember_handle (handle);
	}

	file = fopen (temporary, "wb");
	if (!file)
		return cannot_save ();
	if (object) {
		result = translate_ptp_result (read_object (camera, context, handle, photo.size, file));
		if (result == GP_OK && ftell (file) < photo.size)
			result = GP_ERROR_CORRUPTED_DATA;
	} else {
		/* Photos not on the card: the driver has already fetched them into memory. */
		const char *data;
		unsigned long size;

		gp_file_new (&memory);
		result = gp_camera_file_get (camera, path->folder, path->name, GP_FILE_TYPE_NORMAL, memory, context);
		if (result == GP_OK)
			result = gp_file_get_data_and_size (memory, &data, &size);
		if (result == GP_OK)
			write_data (params, file, size, (unsigned char *) data);
		gp_file_unref (memory);
	}
	is_full = ferror (file);
	if (fclose (file) || is_full)
		result = cannot_save ();
	if (result == GP_OK)
		result = finish_file (path->name);
	else
		unlink (temporary);
	if (result != GP_OK)
		return result;
	if (object)
		add_received (&photo);
	return finish_photo (camera, handle);
}

/* After every photo drop the path tree and the photo info: formatting the card starts handles and
 * names from the beginning. */
static void
forget_photos (Camera *camera)
{
	gp_filesystem_reset (camera->fs);
	for_each (PTPObject *, object, camera->pl->params.objects)
		if (object->oi.ObjectFormat != PTP_OFC_Association)
			object->flags = 0;
}

/* Tethers until the camera is gone or the program should quit. */
static void
tether (Camera *camera, GPContext *context)
{
	/* If the listing failed on connecting, lists again when idle. */
	enum { NONE_MISSED, MISSED, LOOKED_AGAIN } missed = has_list ? NONE_MISSED : MISSED;
	int failures = 0;

	while (!quitting && !channel_lost ()) {
		CameraEventType type = GP_EVENT_TIMEOUT;
		void *data = NULL;
		int result;

		if (captures)
			capture (camera, context);
		/* Events were dropped, and new photos may be among them. */
		if (missed == NONE_MISSED && channel_dropped ())
			missed = MISSED;
		keeps_on = 1;
		result = gp_camera_wait_for_event (camera, 0, &type, &data, context);
		keeps_on = result == GP_OK && type == GP_EVENT_FILE_ADDED;
		if (result != GP_OK) {
			if (quitting || channel_lost ())
				break;
			if (++failures == MAX_FAILURES || missed == LOOKED_AGAIN)
				fail ("camera does not answer", result);
			if (failures == MAX_FAILURES)
				break;
			if (missed == NONE_MISSED)
				missed = MISSED;
			channel_wait (RECONNECT_MS);
			continue;
		}
		failures = 0;
		if (type == GP_EVENT_FILE_ADDED) {
			CameraFilePath path = *(CameraFilePath *) data;
			int is_told = 0;

			reason[0] = 0;
			while ((result = receive (camera, context, &path)) != GP_OK && !quitting && !channel_lost ()) {
				if (!is_told++)
					fail (path.name, result);
				if (result != GP_ERROR_IO_WRITE)
					break;
				/* The disk is full: try again later, the camera still has its copy. */
				channel_wait (RECONNECT_MS);
				if (captures)
					capture (camera, context);
			}
			if (result != GP_OK && missed == NONE_MISSED)
				missed = MISSED;
			camera->pl->in_memory = 0;
			keeps_on = 0;
			forget_photos (camera);
		} else if (type == GP_EVENT_TIMEOUT && missed == MISSED) {
			/* Everything at hand is received: look again for photos that were missed or incomplete. */
			find_missed (camera);
			missed = LOOKED_AGAIN;
		} else if (type == GP_EVENT_TIMEOUT) {
			missed = NONE_MISSED;
			channel_wait (IDLE_MS);
		}
		free (data);
	}
}

static int
capture_tethered (const char *port, GPContext *context)
{
	int connected_before = 0;

	start_command_thread ();
	while (!quitting) {
		struct channel_camera found;
		CameraAbilities abilities;
		Camera *camera = NULL;
		int result = find_camera (port, &found, &abilities);

		if (result == GP_OK)
			result = open_camera (port, &abilities, context, &camera);
		if (result != GP_OK) {
			if (!connected_before) {
				fail ("cannot connect", result);
				return result == GP_ERROR_LIBRARY ? EXIT_NO_CHANNEL : EXIT_NO_CAMERA;
			}
			if (__atomic_exchange_n (&captures, 0, __ATOMIC_SEQ_CST))
				fail ("capture failed", result);
			channel_wait (RECONNECT_MS);
			continue;
		}
		find_missed (camera);
		connected_before = 1;
		say (stdout, "Connected to %s", found.name);
		say (stdout, "Model %s, firmware %s, used as %s", camera->pl->params.deviceinfo.Model,
		     camera->pl->params.deviceinfo.DeviceVersion, abilities.model);
		tether (camera, context);
		if (!quitting)
			say (stdout, "Disconnected");
		gp_camera_exit (camera, context);
		gp_camera_unref (camera);
	}
	return 0;
}

/* ---- Log ---- */

static struct timeval log_start;

static void
write_log (GPLogLevel level, const char *domain, const char *text, void *file)
{
	fprintf (file, "%9.3f %s(%s): %s\n", time_since (log_start) / 1000.0,
		 level == GP_LOG_ERROR ? "ERROR " : "", domain, text);
	fflush (file);
}

static void
print_error (GPLogLevel level, const char *domain, const char *text, void *data)
{
	static struct { char line[256]; struct timeval at; } printed[8];
	static int next;
	char line[256];

	/* It has the text of the error before it. */
	if (!strcmp (domain, "gp_context_error"))
		return;
	snprintf (line, sizeof (line), "%s: %s", domain, text);
	for (int i = 0; i < 8; i++)
		if (!strcmp (printed[i].line, line) && time_since (printed[i].at) < REPEAT_MS)
			return;
	strcpy (printed[next].line, line);
	printed[next].at = time_now ();
	next = (next + 1) % 8;
	fprintf (stderr, "%s\n", line);
	fflush (stderr);
}

static int
usage (void)
{
	fprintf (stderr, "lightkiln_camera --auto-detect\n"
		 "lightkiln_camera --port <port> --capture-tethered [--filename %%f.%%C] [--debug-logfile <file>]\n");
	return EXIT_USAGE;
}

int
main (int argc, char **argv)
{
	const char *port = NULL;
	GPContext *context = gp_context_new ();
	int detect = 0, tethered = 0;

	for (int i = 1; i < argc; i++) {
		const char *value = i + 1 < argc ? argv[i + 1] : NULL;

		if (!strcmp (argv[i], "--auto-detect")) {
			detect = 1;
			continue;
		}
		if (!strcmp (argv[i], "--capture-tethered")) {
			tethered = 1;
			continue;
		}
		if (!value)
			return usage ();
		i++;
		if (!strcmp (argv[i - 1], "--port")) {
			port = value;
		} else if (!strcmp (argv[i - 1], "--filename")) {
			if (strcmp (value, "%f.%C"))
				return usage ();
		} else if (!strcmp (argv[i - 1], "--chunk-size")) {
			chunk_size = atoi (value);
		} else if (!strcmp (argv[i - 1], "--debug-logfile")) {
			FILE *file = fopen (value, "w");
			if (!file) {
				say (stderr, "*** Error: cannot write %s: %s", value, strerror (errno));
				return 1;
			}
			log_start = time_now ();
			gp_log_add_func (GP_LOG_DEBUG, write_log, file);
		} else {
			return usage ();
		}
	}
	gp_log_add_func (GP_LOG_ERROR, print_error, NULL);
	gp_context_set_error_func (context, on_error, NULL);
	gp_setting_set_get_func (get_setting, NULL);
	gp_setting_set_set_func (set_setting, NULL);
	if (detect)
		return auto_detect ();
	if (tethered && port)
		_exit (capture_tethered (port, context)); /* The thread that reads standard input still holds it, and exit would wait. */
	return usage ();
}
