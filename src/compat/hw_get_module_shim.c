/*
 * Link-time shim for libhardware.
 *
 * Mesa's u_gralloc links against libhardware.so (hw_get_module) which is a
 * platform-private library: app processes cannot load it because it is not in
 * public.libraries.txt. Resolving it lazily via dlopen() keeps the driver
 * loadable inside app namespaces (Winlator, emulators, ...) while still using
 * the real gralloc HAL when running in the system/vendor namespace.
 *
 * SPDX-License-Identifier: MIT
 */
#include <dlfcn.h>
#include <errno.h>
#include <hardware/hardware.h>

typedef int (*hw_get_module_fn)(const char *id, const struct hw_module_t **module);

int
hw_get_module(const char *id, const struct hw_module_t **module)
{
   static hw_get_module_fn real;
   static int resolved;

   if (!resolved) {
      void *lib = dlopen("libhardware.so", RTLD_NOW | RTLD_LOCAL);
      if (lib)
         real = (hw_get_module_fn)dlsym(lib, "hw_get_module");
      resolved = 1;
   }

   if (!real)
      return -ENOENT;

   return real(id, module);
}
