/* 代替 configure 生成的那一份。只编给小端的电脑，和相机传的次序一样，照原样搬。 */
#ifndef E4PIX_ENDIAN_H
#define E4PIX_ENDIAN_H

#include <stdint.h>
#include <string.h>

#undef htole16
#undef htole32
#undef htole64
#undef le16toh
#undef le32toh
#undef le64toh

#define LITTLE_ENDIAN_ORDER(N) \
static inline uint##N##_t htole##N (uint##N##_t v) { return v; } \
static inline uint##N##_t le##N##toh (uint##N##_t v) { return v; } \
static inline void htole##N##a (void *to, uint##N##_t v) { memcpy (to, &v, sizeof (v)); } \
static inline uint##N##_t le##N##atoh (const void *from) { uint##N##_t v; memcpy (&v, from, sizeof (v)); return v; }

LITTLE_ENDIAN_ORDER (16)
LITTLE_ENDIAN_ORDER (32)
LITTLE_ENDIAN_ORDER (64)
#undef LITTLE_ENDIAN_ORDER

#endif
