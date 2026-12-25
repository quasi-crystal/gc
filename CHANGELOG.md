# Changelog

## 0.1.1 (2026-12-25)

- `GC.collect` returns free memory to the system at once (at most every 500 ms). Before, this took four calls.
- Experimental support for Windows, macOS, FreeBSD, NetBSD, OpenBSD and DragonFly. The tests and the specs of Crystal's standard library pass on Windows (x86_64), macOS and FreeBSD (x86_64), the others have never been run: see the [README](README.md#other-systems).
- Tested on aarch64 hardware for the first time (Linux).
- On aarch64, objects that only a vector register of the collecting thread refers to are no longer lost.
- A thread that is just starting runs no finalizers any more. They had no current fiber, and an exception in one ended the program.
- An allocation inside of the collector, for example by a handler for crashes, aborts the program instead of hanging it.
- Servers with many connections need much less memory: I/O buffers no longer get huge pages, which made memory resident that was never used.
- `@[ThreadLocal]` variables no longer keep objects alive. This didn't work on all systems, and doesn't work with the Boehm GC either. Programs that relied on it must store the object somewhere else too.
- Removed `GC_FREE_MODE`, `GC_LAZY_ROOTS` and `-Dgc_mark_stats`, which were only for measurements.

## 0.1.0 (2026-12-23)

First public release.

- A garbage collector for Crystal that replaces the Boehm GC when it is installed as the shard `gc`. Programs need no changes, and libgc is not linked.
- Mark-region collector (Immix family): conservative, does not move objects, stops all threads during a collection.
- Parallel marking and sweeping.
- Allocation and most calls of `GC.free` and `realloc` for small objects take no lock.
- Objects of 2 MiB and more grow in place, or by moving their pages, where the kernel allows it.
- Free memory is returned to the system.
- Memory outside the heap that objects with finalizers own counts too when the collector decides whether to run.
- The number of marker threads respects the CPU affinity, the cgroup's CPU quota and the size of the heap.
- Finalizers, `WeakRef`, fibers, execution contexts, `-Dpreview_mt` (which Crystal 1.23 removes) and `-Dwithout_mt` are supported.
- Works after `fork` and under `ulimit -v`.
- Linux on x86_64 and aarch64, with glibc or musl. Crystal 1.22.3 or later. aarch64 has not been tested on hardware yet.

The [README](README.md#limitations) lists the known limitations.
