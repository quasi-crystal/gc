#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

/* Imitates a kernel with bigger pages (EMULATED_PAGE_SIZE, a power of two) on
 * one with 4 KiB pages: addresses must be aligned to the page size, lengths
 * are rounded up to it (so a discard that ends inside a page also zeroes the
 * rest of that page), and new mappings are aligned.
 *
 * Misaligned calls are reported on stderr besides failing: callers may hide
 * a failed `madvise`. Calls from inside libc and faults aren't covered. */

static uintptr_t page_size(void) {
  static uintptr_t size;
  if (size == 0) {
    const char *setting = getenv("EMULATED_PAGE_SIZE");
    size = setting ? strtoul(setting, NULL, 10) : 4096;
  }
  return size;
}

static uintptr_t round_up(uintptr_t value) {
  return (value + page_size() - 1) & ~(page_size() - 1);
}

static int misaligned(const char *function, const void *address, size_t length) {
  if (((uintptr_t)address & (page_size() - 1)) == 0) return 0;
  char message[128];
  int size = snprintf(message, sizeof message, "misaligned %s(%p, %zu)\n", function, address, length);
  if (write(2, message, size) < 0) { /* nothing to do about it */ }
  errno = EINVAL;
  return 1;
}

void *mmap(void *address, size_t length, int prot, int flags, int fd, off_t offset) {
  length = round_up(length);
  if (offset & (page_size() - 1)) {
    errno = EINVAL;
    return MAP_FAILED;
  }
  if (flags & (MAP_FIXED | MAP_FIXED_NOREPLACE)) {
    if (misaligned("mmap", address, length)) return MAP_FAILED;
    return (void *)syscall(SYS_mmap, address, length, prot, flags, fd, offset);
  }
  /* find an aligned range, trim the rest, and map over it */
  size_t size = length + page_size();
  long found = syscall(SYS_mmap, NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
  if (found == -1) return MAP_FAILED;
  uintptr_t start = round_up(found), stop = start + length;
  if (start > (uintptr_t)found) syscall(SYS_munmap, found, start - found);
  if (stop < found + size) syscall(SYS_munmap, stop, found + size - stop);
  void *mapped = (void *)syscall(SYS_mmap, start, length, prot, flags | MAP_FIXED, fd, offset);
  if (mapped == MAP_FAILED) {
    int error = errno;
    syscall(SYS_munmap, start, length);
    errno = error;
  }
  return mapped;
}

void *mmap64(void *address, size_t length, int prot, int flags, int fd, off_t offset) {
  return mmap(address, length, prot, flags, fd, offset);
}

int munmap(void *address, size_t length) {
  if (misaligned("munmap", address, length)) return -1;
  return syscall(SYS_munmap, address, round_up(length));
}

int mprotect(void *address, size_t length, int prot) {
  if (misaligned("mprotect", address, length)) return -1;
  return syscall(SYS_mprotect, address, round_up(length), prot);
}

int madvise(void *address, size_t length, int advice) {
  if (misaligned("madvise", address, length)) return -1;
  return syscall(SYS_madvise, address, round_up(length), advice);
}

void *mremap(void *old_address, size_t old_size, size_t new_size, int flags, ...) {
  va_list ap;
  va_start(ap, flags);
  void *new_address = va_arg(ap, void *);
  va_end(ap);
  if (misaligned("mremap", old_address, old_size)) return MAP_FAILED;
  if ((flags & MREMAP_FIXED) && misaligned("mremap", new_address, new_size)) return MAP_FAILED;
  return (void *)syscall(SYS_mremap, old_address, round_up(old_size), round_up(new_size), flags, new_address);
}

int getpagesize(void) {
  return page_size();
}

long sysconf(int name) {
  static long (*real)(int);
  if (!real) real = (long (*)(int))dlsym(RTLD_NEXT, "sysconf");
  switch (name) {
  case _SC_PAGESIZE: return page_size();
  case _SC_PHYS_PAGES:
  case _SC_AVPHYS_PAGES: return real(name) / (long)(page_size() / 4096);
  default: return real(name);
  }
}

unsigned long getauxval(unsigned long type) {
  static unsigned long (*real)(unsigned long);
  if (type == AT_PAGESZ) return page_size();
  if (!real) real = (unsigned long (*)(unsigned long))dlsym(RTLD_NEXT, "getauxval");
  return real(type);
}
