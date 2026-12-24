/* Compares the numbers in src/ with the headers of the target. check.sh compiles
 * this with -DGC_<name>=<value> for each constant of `LibGCImmix`. */
#include <stddef.h>

#define CHECK(name, value) _Static_assert((unsigned long)(GC_##name) == (unsigned long)(value), #name)
#define SIZE(type, size) _Static_assert(sizeof(type) == (size), #type)

#if defined(_WIN32)
#include <windows.h>
#include <psapi.h>
CHECK(PAGE_NOACCESS, PAGE_NOACCESS);
CHECK(PAGE_READWRITE, PAGE_READWRITE);
CHECK(PAGE_GUARD, PAGE_GUARD);
CHECK(PAGE_READABLE, PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY);
CHECK(ALL_PROCESSORS, ALL_PROCESSOR_GROUPS);
CHECK(FLS_OUT_OF_INDEXES, FLS_OUT_OF_INDEXES);
CHECK(THREAD_ACCESS, SYNCHRONIZE | THREAD_QUERY_INFORMATION | THREAD_GET_CONTEXT | THREAD_SUSPEND_RESUME);
_Static_assert((DWORD)GC_STD_ERROR_HANDLE == STD_ERROR_HANDLE, "STD_ERROR_HANDLE");
#if defined(__x86_64__)
CHECK(CONTEXT_ALL, CONTEXT_ALL);
CHECK(CONTEXT_XSTATE, CONTEXT_XSTATE);
CHECK(XSTATE_MASK, XSTATE_MASK_AVX | XSTATE_MASK_AVX512);
#endif
SIZE(MEMORYSTATUSEX, 64);
SIZE(PROCESS_MEMORY_COUNTERS, 72);
#else
#include <signal.h>
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <pthread.h>
#include <unistd.h>
#if defined(MAP_NORESERVE)
CHECK(MAP_NORESERVE, MAP_NORESERVE);
#else
CHECK(MAP_NORESERVE, 0);
#endif
CHECK(SIG_BLOCK, SIG_BLOCK);
CHECK(SIG_UNBLOCK, SIG_UNBLOCK);
CHECK(SC_PAGESIZE, _SC_PAGESIZE);
CHECK(SC_PHYS_PAGES, _SC_PHYS_PAGES);
CHECK(SC_NPROCESSORS_ONLN, _SC_NPROCESSORS_ONLN);

#if defined(__APPLE__)
#include <mach/mach.h>
#include <mach/thread_status.h>
CHECK(KERN_SUCCESS, KERN_SUCCESS);
CHECK(KERN_FAILURE, KERN_FAILURE);
CHECK(KERN_INVALID_ARGUMENT, KERN_INVALID_ARGUMENT);
CHECK(MACH_TASK_BASIC_INFO, MACH_TASK_BASIC_INFO);
SIZE(struct mach_task_basic_info, 48);
_Static_assert(offsetof(struct mach_task_basic_info, resident_size) == 8, "resident_size");
_Static_assert(sizeof(pthread_key_t) == 8, "pthread_key_t");
#if defined(__aarch64__)
CHECK(THREAD_STATE, ARM_THREAD_STATE64);
CHECK(THREAD_STATE_COUNT, ARM_THREAD_STATE64_COUNT);
CHECK(THREAD_STATE_SP, offsetof(arm_thread_state64_t, __sp) / 8);
CHECK(NEON_STATE, ARM_NEON_STATE64);
CHECK(NEON_STATE_COUNT, ARM_NEON_STATE64_COUNT);
#else
CHECK(THREAD_STATE, x86_THREAD_STATE64);
CHECK(THREAD_STATE_COUNT, x86_THREAD_STATE64_COUNT);
CHECK(THREAD_STATE_SP, offsetof(x86_thread_state64_t, __rsp) / 8);
CHECK(FLOAT_STATE, x86_FLOAT_STATE64);
CHECK(FLOAT_STATE_COUNT, x86_FLOAT_STATE64_COUNT);
CHECK(AVX_STATE, x86_AVX_STATE64);
CHECK(AVX_STATE_COUNT, x86_AVX_STATE64_COUNT);
CHECK(AVX512_STATE, x86_AVX512_STATE64);
CHECK(AVX512_STATE_COUNT, x86_AVX512_STATE64_COUNT);
CHECK(AVX_STATE_UPPER, offsetof(x86_avx_state64_t, __fpu_ymmh0));
CHECK(AVX_STATE_UPPER, offsetof(x86_avx512_state64_t, __fpu_ymmh0));
/* the same shift fits all parts of AVX-512 */
_Static_assert(offsetof(x86_avx512_state64_t, __fpu_k0) % 8 == 4, "k0");
_Static_assert(offsetof(x86_avx512_state64_t, __fpu_zmmh0) % 8 == 4, "zmmh0");
_Static_assert(offsetof(x86_avx512_state64_t, __fpu_zmm16) % 8 == 4, "zmm16");
#endif

#else /* ELF */
#include <elf.h>
#include <link.h>
#include <sys/sysctl.h>
CHECK(PT_LOAD, PT_LOAD);
CHECK(PF_W, PF_W);
CHECK(CTL_KERN, CTL_KERN);
CHECK(KERN_PROC_PID, KERN_PROC_PID);
#if defined(__OpenBSD__)
#include <sys/futex.h>
CHECK(FUTEX_WAIT, FUTEX_WAIT_PRIVATE);
CHECK(FUTEX_WAKE, FUTEX_WAKE_PRIVATE);
CHECK(KERN_PROC, KERN_PROC);
CHECK(KINFO_PROC_SIZE, sizeof(struct kinfo_proc));
CHECK(P_VM_RSSIZE, offsetof(struct kinfo_proc, p_vm_rssize));
CHECK(SIG_SUSPEND, SIGXFSZ);
#else
CHECK(RLIMIT_AS, RLIMIT_AS);
#endif
#if defined(__NetBSD__)
#include <sys/futex.h>
#include <sys/syscall.h>
CHECK(SYS_FUTEX, SYS___futex);
CHECK(FUTEX_WAIT, FUTEX_WAIT | FUTEX_PRIVATE_FLAG);
CHECK(FUTEX_WAKE, FUTEX_WAKE | FUTEX_PRIVATE_FLAG);
CHECK(KERN_PROC, KERN_PROC2);
CHECK(KINFO_PROC_SIZE, sizeof(struct kinfo_proc2));
CHECK(P_VM_RSSIZE, offsetof(struct kinfo_proc2, p_vm_rssize));
CHECK(SIG_SUSPEND, SIGXFSZ);
#elif defined(__FreeBSD__)
#include <sys/cpuset.h>
#include <sys/umtx.h>
#include <sys/user.h>
CHECK(UMTX_OP_WAIT_UINT_PRIVATE, UMTX_OP_WAIT_UINT_PRIVATE);
CHECK(UMTX_OP_WAKE_PRIVATE, UMTX_OP_WAKE_PRIVATE);
CHECK(KERN_PROC, KERN_PROC);
CHECK(KINFO_PROC_SIZE, sizeof(struct kinfo_proc));
CHECK(KI_SIZE, offsetof(struct kinfo_proc, ki_size));
CHECK(KI_RSSIZE, offsetof(struct kinfo_proc, ki_rssize));
SIZE(cpuset_t, 128);
CHECK(SIG_SUSPEND, 65 + 6); /* SIGRTMIN is a call */
#endif
#endif
#endif
