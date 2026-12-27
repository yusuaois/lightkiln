#ifndef LIGHTKILN_TRANSPORT_H
#define LIGHTKILN_TRANSPORT_H

#include <stdint.h>

/* Delete commands are normally never sent. Lets one through for this photo, which exists only in the
 * memory of the camera and is saved on the computer. */
void transport_allow_delete (uint32_t handle);

#endif
