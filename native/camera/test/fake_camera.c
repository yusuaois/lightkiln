/* 假相机：照协议回答，用来在没有相机的电脑上试收发以外的全部。
 *
 *   FAKE_BRAND   panasonic、canon、nikon、sony、fuji
 *   FAKE_DIR     相机「卡里」的文件写在 card/<卡槽>/，收到的命令记在 commands，
 *                从 control 这个文件接手里的动作，一行一个：
 *                press 按机身快门、unplug 拔线、plug 插回去、format 格式化、noise 一下子来 100 个别的事件
 *   FAKE_PRODUCT 换一个 USB 产品号
 *   FAKE_FILES   按一次快门存哪几个，如 RW2,JPG
 *   FAKE_OLD     一开始卡里就有几张
 *   FAKE_SLOTS   两张卡存一样的时写 2
 *   FAKE_MEMORY  写 1：照片只在相机的内存里，没有存进卡（card/ 里照样写一份，用来比内容）。富士联机时就是这样
 *   FAKE_ROOM    内存里放得下几个文件，满了按快门没有反应
 *   FAKE_REFUSE  每张照片第一次来要时答「不行」：写 1 是要信息时，写 2 是要内容时。
 *                写 3、4：头一次、头两次来列全部照片时答「不行」
 *   FAKE_SIZE    一个文件多大（字节）
 *   FAKE_SPEED   一毫秒传多少字节，不写就不等 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <gphoto2/gphoto2-port-result.h>

#include "channel.h"

enum { OK = 0x2001, NOT_SUPPORTED = 0x2005, BAD_HANDLE = 0x2009, BUSY = 0x2019 };
enum { MEMORY_OBJECT = 0xffffc001, MEMORY_STORAGE = 0x10000001 };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;

#ifdef _WIN32
#define make_folder(path) mkdir (path)
#else
#define make_folder(path) mkdir (path, 0777)
#endif

static int setting (const char *name, int otherwise) { const char *text = getenv (name); return text ? atoi (text) : otherwise; }

/* 打包 */

struct buffer {
	uint8_t data[1 << 16];
	size_t size;
};

static void put8 (struct buffer *b, uint8_t v) { b->data[b->size++] = v; }
static void put16 (struct buffer *b, uint16_t v) { put8 (b, v); put8 (b, v >> 8); }
static void put32 (struct buffer *b, uint32_t v) { put16 (b, v); put16 (b, v >> 16); }

static void
put_string (struct buffer *b, const char *text)
{
	if (!*text) {
		put8 (b, 0);
		return;
	}
	put8 (b, strlen (text) + 1);
	do
		put16 (b, *text);
	while (*text++);
}

static void
put_list (struct buffer *b, const uint16_t *list)
{
	int count = 0;

	while (list[count])
		count++;
	put32 (b, count);
	for (int i = 0; i < count; i++)
		put16 (b, list[i]);
}

/* 牌子 */

struct brand {
	const char *name, *model, *extension;
	int vendor, product, vendor_extension;
	uint16_t operations[48], properties[16];
	uint16_t hidden[8]; /* 认得、但是没有报出来的 */
};
#define COMMON 0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1006, 0x1007, 0x1008, 0x1009, 0x100b, 0x1014, 0x1015, 0x1016, 0x101b

static const struct brand brands[] = {
	{ "panasonic", "DC-S5", "", 0x04da, 0x2382, 0x1c, { COMMON, 0x9102, 0x9103, 0x9104 }, { 0x5001 }, { 0x9402, 0x9404 } },
	{ "canon", "Canon EOS R10", "", 0x04a9, 0x32f8, 0x0b,
	  { COMMON, 0x9101, 0x9102, 0x9108, 0x910f, 0x9110, 0x9114, 0x9115, 0x9116, 0x9117, 0x911a, 0x911d, 0x9127, 0x9128, 0x9129, 0x913d, 0x9160 },
	  { 0x5001 } },
	{ "nikon", "Z 6_2", "", 0x04b0, 0x044c, 0x0a,
	  { COMMON, 0x9201, 0x9202, 0x90c0, 0x90c1, 0x90c2, 0x90c3, 0x90c7, 0x90c8, 0x9207, 0x90cb }, { 0x5001 } },
	{ "sony", "ILCE-7M4", "", 0x054c, 0x0da7, 0x11, { COMMON, 0x9201, 0x9202, 0x9205, 0x9207, 0x9209 }, { 0x5001 } },
	{ "fuji", "X-T4", "", 0x04cb, 0x02dc, 0x0e, { COMMON, 0x100e }, { 0x5001, 0xd207, 0xd208, 0xd209, 0xd212, 0xd38c, 0xd20e } },
};
static const struct brand *brand;

static int
is_listed (const uint16_t *list, uint16_t code)
{
	for (; *list; list++)
		if (*list == code)
			return 1;
	return 0;
}

/* 卡里的东西 */

enum { FOLDER = 0x3001, JPEG = 0x3801, RAW = 0x3800, MOVIE = 0x300d, CR3 = 0xb108 };

struct object {
	uint32_t handle, storage, parent, size;
	uint16_t format;
	char name[32], date[32];
	uint8_t *data;
	int fetched, refused;
};
static struct object objects[1024];
static int object_count, kept_objects; /* kept_objects：文件夹，格式化之后还在 */
static int photos; /* 编到第几号 */
static int presses;
static int lists_refused;

static int in_memory (void) { return setting ("FAKE_MEMORY", brand->vendor_extension == 0x0e); }
static int only_memory (void) { return in_memory () && brand->vendor_extension == 0x0e; } /* 卡都看不到 */

static struct object *
add_object (int slot, uint32_t parent, uint16_t format, const char *name, uint32_t size)
{
	struct object *object = &objects[object_count++];
	time_t now = time (NULL);

	*object = (struct object) { 0x1000000 * slot + 0x1000 + object_count, 0x10001 + 0x10000 * (slot - 1), parent, size, format };
	snprintf (object->name, sizeof (object->name), "%s", name);
	strftime (object->date, sizeof (object->date), "%Y%m%dT%H%M%S", localtime (&now));
	return object;
}

static void
add_photo (int is_old, void (*added) (const struct object *))
{
	char files[64], path[512], name[32], date[32] = "";
	const char *setting_files = getenv ("FAKE_FILES");
	uint32_t size = setting ("FAKE_SIZE", 300000);
	int slots = setting ("FAKE_SLOTS", 1);

	photos++;
	presses++;
	for (int slot = 1; slot <= slots; slot++) {
		snprintf (files, sizeof (files), "%s", setting_files ? setting_files : "JPG");
		for (char *kind = strtok (files, ","); kind; kind = strtok (NULL, ",")) {
			struct object *object;
			FILE *file;

			snprintf (name, sizeof (name), "P%07d.%s", photos, kind);
			object = add_object (slot, slot * 0x1000000 + 0x902, !strcmp (kind, "JPG") ? JPEG : !strcmp (kind, "MOV") ? MOVIE : RAW, name, size + photos * 7 + *kind);
			/* 一次快门存的几个文件是同一个时间 */
			if (!*date)
				memcpy (date, object->date, sizeof (date));
			memcpy (object->date, date, sizeof (date));
			if (in_memory ()) {
				object->storage = only_memory () ? MEMORY_STORAGE : 0;
				object->parent = 0;
			}
			object->data = malloc (object->size);
			for (uint32_t i = 0, x = presses * 1000 + *kind; i < object->size; i++, x = x * 1103515245 + 12345)
				object->data[i] = x >> 16;
			snprintf (path, sizeof (path), "%s/card/%d/%s", getenv ("FAKE_DIR"), slot, name);
			file = fopen (path, "wb");
			fwrite (object->data, 1, object->size, file);
			fclose (file);
			object->fetched = is_old || slot > 1; /* 索尼的内存里只有一份 */
			if (added)
				added (object);
		}
	}
}

static struct object *
find_object (uint32_t handle)
{
	for (int i = 0; i < object_count; i++)
		if (objects[i].handle == handle)
			return &objects[i];
	return NULL;
}

static uint16_t
free_memory (uint32_t handle)
{
	struct object *object = find_object (handle);

	if (!object || !object->data || !in_memory ())
		return BAD_HANDLE;
	free (object->data);
	object->data = NULL;
	object->handle = 0;
	return OK;
}

/* 索尼：没有取走的第一张 */
static struct object *
memory_object (int *count)
{
	struct object *first = NULL;

	*count = 0;
	for (int i = 0; i < object_count; i++)
		if (objects[i].data && !objects[i].fetched && ++*count == 1)
			first = &objects[i];
	return first;
}

/* 事件 */

static int plugged = 1, opened, news;
static struct channel_message events[1024];
static int event_first, event_last, events_taken, events_dropped;
static struct buffer pending; /* 佳能、尼康：等着来问的 */
static int pending_count;
static int control_mode, remote_mode, event_mode, half_pressed;

static void
push_event (uint16_t code, uint32_t param)
{
	if (event_last - event_first == 1024) {
		event_first++;
		events_dropped |= events_taken;
		events_taken = 0;
	}
	events[event_last++ % 1024] = (struct channel_message) { code, 1, { param } };
	news = 1;
	pthread_cond_broadcast (&changed);
}

static void
canon_property (uint16_t property, uint32_t value)
{
	put32 (&pending, 16);
	put32 (&pending, 0xc189);
	put32 (&pending, property);
	put32 (&pending, value);
}

static void
photo_added (const struct object *object)
{
	if (in_memory () && brand->vendor_extension == 0x0b) {
		put32 (&pending, 0x1c + 16);
		put32 (&pending, 0xc186);
		put32 (&pending, object->handle);
		put32 (&pending, object->format == RAW ? CR3 : object->format);
		put32 (&pending, 0);
		put32 (&pending, object->size);
		put32 (&pending, 0);
		for (int i = 0; i < 16; i++)
			put8 (&pending, object->name[i]);
		return;
	}
	switch (brand->vendor_extension) {
	case 0x1c:
		push_event (0xc101, 0x2000010);
		push_event (0xc108, object->handle);
		break;
	case 0x0b:
		put32 (&pending, 0x2c + 16);
		put32 (&pending, 0xc1a7);
		put32 (&pending, object->handle);
		put32 (&pending, object->storage);
		put32 (&pending, object->format);
		put32 (&pending, 0);
		put32 (&pending, 0);
		put32 (&pending, object->size);
		put32 (&pending, 0);
		put32 (&pending, object->parent);
		put32 (&pending, object->handle);
		for (int i = 0; i < 16; i++)
			put8 (&pending, object->name[i]);
		break;
	case 0x0a:
		put16 (&pending, in_memory () ? 0xc101 : 0x4002);
		put32 (&pending, object->handle);
		pending_count++;
		push_event (in_memory () ? 0xc101 : 0x4002, object->handle);
		break;
	}
}

static void
press (void)
{
	int used = 0;

	for (int i = 0; i < object_count; i++)
		used += objects[i].data != NULL;
	if (in_memory () && used >= setting ("FAKE_ROOM", 1000))
		return;
	add_photo (0, photo_added);
	if (brand->vendor_extension == 0x1c)
		push_event (0xc107, 0x12000020);
}

/* 命令。回答的数据放进 out，返回回应码 */

static uint16_t
answer (const struct channel_message *command, const uint8_t *in, size_t in_size, struct buffer *out,
	const uint8_t **body, size_t *body_size)
{
	const uint32_t *p = command->params;
	struct object *object;
	uint16_t properties[16];
	int count;

	switch (command->code) {
	case 0x1001:
		put16 (out, 100);
		put32 (out, brand->vendor_extension);
		put16 (out, 100);
		put_string (out, brand->extension);
		put16 (out, 0);
		put_list (out, brand->operations);
		put_list (out, (uint16_t[]) { 0x4002, 0 });
		memcpy (properties, brand->properties, sizeof (properties));
		for (count = 0; properties[count]; count++)
			if (properties[count] == 0xd20e && !in_memory ())
				properties[count] = 0;
		put_list (out, properties);
		put_list (out, (uint16_t[]) { JPEG, 0 });
		put_list (out, (uint16_t[]) { JPEG, FOLDER, 0 });
		put_string (out, brand->name);
		put_string (out, brand->model);
		put_string (out, "1.0");
		put_string (out, "0123456789");
		return OK;
	case 0x1004:
	case 0x9101:
		if (only_memory ()) {
			put32 (out, 1);
			put32 (out, MEMORY_STORAGE);
			return OK;
		}
		/* 松下答的是空的 */
		count = brand->vendor_extension == 0x1c ? 0 : setting ("FAKE_SLOTS", 1);
		put32 (out, count);
		for (int i = 0; i < count; i++)
			put32 (out, 0x10001 + 0x10000 * i);
		return OK;
	case 0x9102:
		put32 (out, 0);
		return OK;
	case 0x1007:
		if (!p[2] && lists_refused++ < setting ("FAKE_REFUSE", 0) - 2)
			return BUSY;
		put32 (out, 0);
		for (int i = 0; i < object_count; i++)
			if (objects[i].handle && (p[0] == 0xffffffff || p[0] == objects[i].storage) &&
			    (p[2] == 0 || p[2] == objects[i].parent || (p[2] == 0xffffffff && !objects[i].parent))) {
				put32 (out, objects[i].handle);
				out->data[0]++;
				out->data[1] += !out->data[0];
			}
		return OK;
	case 0x1008:
		object = p[0] == MEMORY_OBJECT ? memory_object (&count) : find_object (p[0]);
		if (!object)
			return BAD_HANDLE;
		if (object->format != FOLDER && setting ("FAKE_REFUSE", 0) == 1 && !object->refused++)
			return 0x2002;
		put32 (out, object->storage);
		put16 (out, object->format);
		put16 (out, 0);
		put32 (out, object->size);
		put16 (out, JPEG);
		for (int i = 0; i < 6; i++)
			put32 (out, 0);
		put32 (out, object->parent);
		put16 (out, object->format == FOLDER);
		put32 (out, 0);
		put32 (out, 0);
		put_string (out, object->name);
		put_string (out, object->date);
		put_string (out, object->date);
		put_string (out, "");
		return OK;
	case 0x1009:
	case 0x101b:
		object = p[0] == MEMORY_OBJECT ? memory_object (&count) : find_object (p[0]);
		if (!object || !object->data)
			return BAD_HANDLE;
		if (setting ("FAKE_REFUSE", 0) == 2 && !object->refused++)
			return 0x2002;
		*body = object->data;
		*body_size = object->size;
		if (command->code == 0x101b) {
			if (p[1] >= object->size)
				return 0x201d;
			*body += p[1];
			*body_size = p[2] < object->size - p[1] ? p[2] : object->size - p[1];
		}
		object->fetched |= p[0] == MEMORY_OBJECT;
		return OK;

	/* 松下 */
	case 0x9404:
		if (p[0] != 0x3000011)
			return 0x201d;
		press ();
		return OK;

	/* 佳能 */
	case 0x9114:
		remote_mode = p[0];
		return OK;
	case 0x9115:
		event_mode = p[0];
		if (event_mode) {
			canon_property (0xd11c, 2);
			canon_property (0xd11b, 500);
			canon_property (0xd1b0, 0);
			canon_property (0xd108, 3);
		}
		return OK;
	case 0x9116:
		memcpy (out, &pending, sizeof (pending));
		put32 (out, 8);
		put32 (out, 0);
		pending.size = 0;
		return OK;
	case 0x9108:
		for (int i = 0; i < 4; i++)
			put32 (out, 0);
		return OK;
	case 0x9128:
		if (!remote_mode)
			return BUSY;
		half_pressed |= p[0] & 1;
		if (p[0] & 2) {
			if (!half_pressed)
				return BUSY;
			press ();
		} else {
			canon_property (0xd108, 3);
		}
		return OK;
	case 0x9129:
		if (p[0] & 1)
			half_pressed = 0;
		return OK;
	case 0x9110:
	case 0x911a:
	case 0x911d:
	case 0x9127:
	case 0x913d:
	case 0x9160:
		return OK;
	case 0x9117:
		return free_memory (p[0]);

	/* 尼康 */
	case 0x9202:
		if (brand->vendor_extension == 0x0a)
			return OK;
		break;
	case 0x90c2:
		control_mode = p[0];
		return OK;
	case 0x90c7:
		put16 (out, pending_count);
		memcpy (out->data + 2, pending.data, pending.size);
		out->size += pending.size;
		pending.size = pending_count = 0;
		return OK;
	case 0x90c8:
		return OK;
	case 0x90c3:
		return free_memory (p[0]);

	/* 富士：没有事件，自己去列 */
	case 0x100e:
		return OK;
	case 0x100b:
		return free_memory (p[0]);
	case 0x1015:
		put16 (out, p[0] == 0xd209 ? 2 : 1);
		return OK;
	case 0x1016:
		if (p[0] == 0xd208 && in[1] == 3)
			press ();
		return OK;
	}

	switch (brand->vendor_extension << 16 | command->code) {
	case 0x0a9207:
		if (!control_mode || p[1] != 0)
			return 0xa004;
		press ();
		return OK;
	case 0x119201:
		return OK;
	case 0x119202:
		put16 (out, 300);
		put_list (out, (uint16_t[]) { 0xd215, 0xd213, 0xc201, 0 });
		put_list (out, (uint16_t[]) { 0xd2c1, 0xd2c2, 0 });
		return OK;
	case 0x119205:
		return OK;
	case 0x119207:
		if (p[0] == 0xd2c2 && in[0] == 2)
			press ();
		return OK;
	case 0x119209:
		memory_object (&count);
		put32 (out, 3);
		put32 (out, 0);
		for (int i = 0; i < 3; i++) {
			static const uint16_t codes[] = { 0xd215, 0xd213, 0x500a };
			uint16_t value = i == 0 ? (count ? 0x8000 + count : 0) : i == 1 ? 2 : 1;

			put16 (out, codes[i]);
			put16 (out, 4);
			put8 (out, 0);
			put8 (out, 1);
			put16 (out, value);
			put16 (out, value);
			put8 (out, 0);
		}
		return OK;
	}
	return NOT_SUPPORTED;
}

/* 手里的动作 */

static void *
control (void *unused)
{
	char path[512], line[64];
	long done = 0;

	snprintf (path, sizeof (path), "%s/control", getenv ("FAKE_DIR"));
	for (;; usleep (10000)) {
		FILE *file = fopen (path, "rb");

		if (!file)
			continue;
		fseek (file, done, SEEK_SET);
		while (fgets (line, sizeof (line), file)) {
			pthread_mutex_lock (&lock);
			if (!strncmp (line, "press", 5))
				press ();
			for (int i = 0; i < 100 && !strncmp (line, "noise", 5); i++)
				push_event (0x400d, 0);
			if (!strncmp (line, "format", 6)) {
				object_count = kept_objects;
				photos = 0;
			}
			if (!strncmp (line, "unplug", 6))
				plugged = opened = 0;
			else if (!strncmp (line, "plug", 4))
				plugged = 1;
			news = 1;
			pthread_cond_broadcast (&changed);
			pthread_mutex_unlock (&lock);
		}
		done = ftell (file);
		fclose (file);
	}
	return NULL;
}

static void
start (void)
{
	const char *name = getenv ("FAKE_BRAND");
	pthread_t thread;
	char path[512];

	if (brand)
		return;
	for (size_t i = 0; i < sizeof (brands) / sizeof (brands[0]); i++)
		if (!strcmp (brands[i].name, name))
			brand = &brands[i];
	snprintf (path, sizeof (path), "%s/card", getenv ("FAKE_DIR"));
	make_folder (path);
	for (int slot = 1; slot <= setting ("FAKE_SLOTS", 1); slot++) {
		snprintf (path, sizeof (path), "%s/card/%d", getenv ("FAKE_DIR"), slot);
		make_folder (path);
		if (only_memory ())
			continue;
		add_object (slot, 0, FOLDER, "DCIM", 0)->handle = slot * 0x1000000 + 0x901;
		add_object (slot, slot * 0x1000000 + 0x901, FOLDER, "100TEST", 0)->handle = slot * 0x1000000 + 0x902;
	}
	kept_objects = object_count;
	for (int i = setting ("FAKE_OLD", 0); i > 0; i--)
		add_photo (1, NULL);
	pthread_create (&thread, NULL, control, NULL);
}

/* channel.h */

int
channel_list (struct channel_camera *cameras, int max)
{
	start ();
	if (!plugged)
		return 0;
	snprintf (cameras[0].name, sizeof (cameras[0].name), "%s", brand->model);
	cameras[0].vendor = brand->vendor;
	cameras[0].product = setting ("FAKE_PRODUCT", brand->product);
	snprintf (cameras[0].port, sizeof (cameras[0].port), "usb:%04x,%04x", cameras[0].vendor, cameras[0].product);
	return 1;
}

int
channel_open (const char *port)
{
	start ();
	pthread_mutex_lock (&lock);
	opened = plugged;
	event_first = event_last;
	pending.size = pending_count = 0;
	pthread_mutex_unlock (&lock);
	return opened ? GP_OK : GP_ERROR_IO_USB_FIND;
}

void channel_close (void) {}
int channel_lost (void) { return !opened; }

int
channel_run (const struct channel_message *command, enum channel_direction direction,
	     const uint8_t *data, size_t size,
	     channel_sink sink, void *context,
	     struct channel_message *reply)
{
	static pthread_t thread;
	static struct buffer out;
	const uint8_t *body = NULL;
	size_t body_size = 0;
	char path[512];
	FILE *log;
	int speed = setting ("FAKE_SPEED", 0);

	if (thread && !pthread_equal (thread, pthread_self ()))
		abort ();
	thread = pthread_self ();
	if (!opened)
		return GP_ERROR_IO_USB_FIND;
	pthread_mutex_lock (&lock);
	out.size = 0;
	memset (reply, 0, sizeof (*reply));
	reply->code = NOT_SUPPORTED;
	if (is_listed (brand->operations, command->code) || is_listed (brand->hidden, command->code))
		reply->code = answer (command, data, size, &out, &body, &body_size);
	pthread_mutex_unlock (&lock);

	snprintf (path, sizeof (path), "%s/commands", getenv ("FAKE_DIR"));
	log = fopen (path, "a");
	fprintf (log, "%04x", command->code);
	for (int i = 0; i < command->count; i++)
		fprintf (log, " %x", command->params[i]);
	if (direction == CHANNEL_WRITE)
		for (size_t i = 0; i < size && i < 16; i++)
			fprintf (log, "%s%02x", i ? "" : " <", data[i]);
	fprintf (log, "%s\n", reply->code == OK ? "" : " refused");
	fclose (log);

	if (direction != CHANNEL_READ)
		return GP_OK;
	if (!body) {
		body = out.data;
		body_size = out.size;
	}
	for (size_t done = 0; done < body_size;) {
		size_t block = body_size - done < 1 << 18 ? body_size - done : 1 << 18;

		if (speed)
			usleep (block * 1000 / speed);
		if (!opened)
			return GP_ERROR_IO_USB_FIND;
		sink (context, body + done, block);
		done += block;
	}
	return GP_OK;
}

int
channel_event (struct channel_message *event)
{
	int found;

	pthread_mutex_lock (&lock);
	events_taken = 1;
	found = event_first != event_last;
	if (found)
		*event = events[event_first++ % 1024];
	pthread_mutex_unlock (&lock);
	return found;
}

int
channel_dropped (void)
{
	int dropped;

	pthread_mutex_lock (&lock);
	dropped = events_dropped;
	events_dropped = 0;
	pthread_mutex_unlock (&lock);
	return dropped;
}

void
channel_wait (int milliseconds)
{
	struct timespec until;

	clock_gettime (CLOCK_REALTIME, &until);
	until.tv_nsec += milliseconds * 1000000L;
	until.tv_sec += until.tv_nsec / 1000000000;
	until.tv_nsec %= 1000000000;
	pthread_mutex_lock (&lock);
	if (!news)
		pthread_cond_timedwait (&changed, &lock, &until);
	news = 0;
	pthread_mutex_unlock (&lock);
}

void
channel_wake (void)
{
	pthread_mutex_lock (&lock);
	news = 1;
	pthread_cond_broadcast (&changed);
	pthread_mutex_unlock (&lock);
}
