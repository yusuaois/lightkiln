#ifndef E4PIX_TRANSPORT_H
#define E4PIX_TRANSPORT_H

#include <stdint.h>

/* 删除的命令平时一条都不发。这一张只在相机的内存里、电脑上已经存好了，放它过去一次 */
void transport_allow_delete (uint32_t handle);

#endif
