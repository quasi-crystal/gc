#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

/*
 * Emulates kernels and failures of mremap, as the kernel leaves things: past
 * the argument checks, the target of MREMAP_FIXED is unmapped before anything
 * else can fail.
 *
 *   KERNEL=5.6         rejects MREMAP_DONTUNMAP (EINVAL)
 *   KERNEL=6.16        rejects a source that spans several mappings (EFAULT)
 *   FAIL_MREMAP_AT=n   the nth move (call with MREMAP_FIXED) fails (ENOMEM)
 *
 * Prints the number of moves that worked and failed when the process exits.
 */
typedef void *(*mremap_fn)(void *, size_t, size_t, int, ...);

static unsigned long moved, failed;

static int mappings(unsigned long start, unsigned long end) {
  FILE *maps = fopen("/proc/self/maps", "r");
  char line[512];
  unsigned long from, to;
  int count = 0;
  if (!maps) abort();
  while (fgets(line, sizeof line, maps))
    if (sscanf(line, "%lx-%lx", &from, &to) == 2 && from < end && to > start) count++;
  fclose(maps);
  return count;
}

static unsigned long setting(const char *name) {
  const char *value = getenv(name);
  return value ? strtoul(value, NULL, 10) : 0;
}

void *mremap(void *old_address, size_t old_size, size_t new_size, int flags, ...) {
  va_list ap;
  va_start(ap, flags);
  void *new_address = va_arg(ap, void *);
  va_end(ap);

  const char *kernel = getenv("KERNEL");
  int old_kernel = kernel && kernel[0] == '5';
  int fixed = flags & MREMAP_FIXED;
  int error = 0;
  if (old_kernel && (flags & MREMAP_DONTUNMAP)) {
    error = EINVAL;
  } else if (fixed && moved + failed + 1 == setting("FAIL_MREMAP_AT")) {
    error = ENOMEM;
  } else if (fixed && kernel &&
             mappings((unsigned long)old_address, (unsigned long)old_address + old_size) > 1) {
    error = EFAULT;
  }
  if (error) {
    if (fixed) failed++;
    if (fixed && error != EINVAL) munmap(new_address, new_size);
    errno = error;
    return MAP_FAILED;
  }

  mremap_fn real = (mremap_fn)dlsym(RTLD_NEXT, "mremap");
  void *result = real(old_address, old_size, new_size, flags, new_address);
  if (fixed) result == MAP_FAILED ? failed++ : moved++;
  return result;
}

__attribute__((destructor)) static void report(void) {
  char line[64];
  int length = snprintf(line, sizeof line, "moves: %lu, failed: %lu\n", moved, failed);
  if (write(1, line, length) != length) abort();
}
