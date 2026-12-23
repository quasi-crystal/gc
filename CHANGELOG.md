# Changelog

## Unreleased

- `GC.collect` returns free memory to the system at once (at most every 500 ms). Before, this took four calls.
- Servers with many connections need much less memory: I/O buffers no longer get huge pages, which made memory resident that was never used.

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
