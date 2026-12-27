/* libgphoto2 loads drivers at run time with libltdl. Here the single driver and port type are
 * linked in, so looking them up by name is enough. */
#ifndef LIGHTKILN_LTDL_H
#define LIGHTKILN_LTDL_H

typedef void *lt_dlhandle, *lt_ptr;

void *lt_dlsym (lt_dlhandle handle, const char *symbol);

static inline lt_dlhandle lt_dlopenext (const char *name) { (void) name; return (lt_dlhandle) "built in"; }
static inline int lt_dlclose (lt_dlhandle handle) { (void) handle; return 0; }
static inline int lt_dlinit (void) { return 0; }
static inline int lt_dlexit (void) { return 0; }
static inline int lt_dladdsearchdir (const char *dir) { (void) dir; return 0; }
static inline const char *lt_dlerror (void) { return "not built in"; }
static inline int lt_dlforeachfile (const char *path, int (*func) (const char *name, void *data), void *data)
{ (void) path; (void) func; (void) data; return 0; }

#endif
