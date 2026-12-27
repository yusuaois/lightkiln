/* 和相机之间的收发：一次只开一台，一次只发一条命令，都在同一个线程上叫。
 *
 * channel_wpd.cpp 走 Windows 自带的相机通道，test/fake_camera.c 是照协议回答的假相机。
 * 只有 channel_wake 可以从别的线程叫。返回值是 GP_OK 或者 GP_ERROR_…。 */
#ifndef E4PIX_CHANNEL_H
#define E4PIX_CHANNEL_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct channel_camera {
	char port[32];  /* usb:04da,2382；同一个型号接了几台时，第二台起是 usb:04da,2382,1 */
	char name[128]; /* 系统里显示的名字，UTF-8 */
	int vendor, product;
};

enum channel_direction { CHANNEL_NO_DATA, CHANNEL_READ, CHANNEL_WRITE };

/* 命令、回应、事件是同一个样子 */
struct channel_message {
	uint16_t code;
	int count;
	uint32_t params[5];
};

typedef void (*channel_sink) (void *context, const uint8_t *data, size_t size);

/* 装进 cameras，返回一共有几台；系统没有相机通道时是 GP_ERROR_LIBRARY */
int channel_list (struct channel_camera *cameras, int max);

int  channel_open (const char *port);
void channel_close (void);

/* 相机已经不在了（拔线、关机） */
int channel_lost (void);

/* 发一条命令，等到回应。CHANNEL_READ 的数据一块一块交给 sink，CHANNEL_WRITE 的从 data 拿。
 * 相机答了「不行」也是 GP_OK，回应码在 reply 里 */
int channel_run (const struct channel_message *command, enum channel_direction direction,
		 const uint8_t *data, size_t size,
		 channel_sink sink, void *context,
		 struct channel_message *reply);

/* 拿走最早的一个事件，没有时返回 0 */
int channel_event (struct channel_message *event);

/* 事件放不下、丢过最早的：问一次清一次。上一次丢了之后没有人拿过事件的，不算 */
int channel_dropped (void);

/* 等到来了新的事件、相机不在了、有人叫 channel_wake，或者过了这么久。
 * 上一次等过之后已经有过的也算；一直没有人拿走的事件不算 */
void channel_wait (int milliseconds);
void channel_wake (void);

#ifdef __cplusplus
}
#endif

#endif
