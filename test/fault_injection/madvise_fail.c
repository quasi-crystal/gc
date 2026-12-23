#define _GNU_SOURCE
#include <sys/mman.h>
#include <errno.h>

/* Fail only MADV_DONTNEED; all other advice remains a successful no-op. */
int madvise(void *addr, size_t length, int advice) {
  (void)addr; (void)length;
  if (advice == MADV_DONTNEED) {
    errno = EAGAIN;
    return -1;
  }
  return 0;
}
