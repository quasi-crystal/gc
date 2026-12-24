# Gangue GC

A garbage collector for Crystal, written in Crystal. It replaces the Boehm GC of the standard library.

Gangue is a conservative mark-region collector, based on Immix. It doesn't move objects. All threads stop during a collection, and several threads do the marking and sweeping.

## Requirements

- Crystal 1.22.3 or later
- Linux 5.15 or later on x86_64 or aarch64, with glibc or musl (static linking works)

Windows, macOS and the BSDs are [experimental](#other-systems).

## Installation

Add this to your `shard.yml` and run `shards install`:

```yaml
dependencies:
  gc:
    gitlab: quasicrystal/gc
```

Your code doesn't have to change. The dependency must be called `gc`: every Crystal program starts with `require "gc"`, and the compiler searches `lib` before the standard library.

**Build from the directory that contains `lib`.** Otherwise the program uses the Boehm GC, without any warning. To check which one you got:

```crystal
{% if GC.has_constant?(:Immix) %}
  puts "Gangue #{GC::Immix::VERSION}"
{% else %}
  puts "Boehm GC"
{% end %}
```

You can also try Gangue without installing it. Clone this repository and put its `src` first in `CRYSTAL_PATH`:

```sh
CRYSTAL_PATH="/path/to/gc/src:$(crystal env CRYSTAL_PATH)" crystal run program.cr
```

## Performance

Median time and peak memory of 5 runs, on a Ryzen 9 5900X with Crystal 1.22.3 and `--release`:

| benchmark | Boehm | Gangue |
|---|---:|---:|
| binary_trees | 0.25 s, 16 MB | 0.14 s, 25 MB |
| fibers | 0.41 s, 63 MB | 0.17 s, 22 MB |
| http_server | 1.73 s, 54 MB | 1.59 s, 57 MB |
| json | 0.30 s, 4 MB | 0.21 s, 5 MB |
| large_churn | 1.78 s, 1639 MB | 0.98 s, 1728 MB |
| live_heap | 0.96 s, 62 MB | 0.64 s, 68 MB |

`bench/run.sh` runs these and nine more.

The Crystal compiler needs 20.3 s and 4.1 GB to build itself (without `--release`) with Gangue, and 30.3 s and 4.7 GB with Boehm.

### Pauses

All threads stop while the collector works. This table shows how long, in milliseconds (medians of 7 runs, on the same machine):

| benchmark | Boehm: typical | longest | Gangue: typical | longest |
|---|---:|---:|---:|---:|
| binary_trees | 0.39 | 0.55 | 0.63 | 1.10 |
| fibers | 1.78 | 2.49 | 0.28 | 0.41 |
| json | 0.09 | 0.20 | 0.06 | 0.12 |
| large_churn | 0.59 | 1.43 | 0.39 | 0.97 |
| live_heap | 4.39 | 15.02 | 2.82 | 3.20 |

Pauses get longer with more live memory, and when other programs keep the CPUs busy.

### A web server

A [Kemal](https://kemalcr.com) server with 4 threads answers 1000 connections with small JSON documents (medians of 4 runs):

| | Boehm | Gangue |
|---|---:|---:|
| requests per second | 117,000 | 213,000 |
| median latency | 6.1 ms | 4.5 ms |
| 99th percentile | 19.1 ms | 10.7 ms |
| longest pause | 8.5 ms | 1.1 ms |
| memory under load | 108 MB | 102 MB |
| memory after `GC.collect` | 108 MB | 41 MB |

## Configuration

Gangue reads these environment variables when the program starts. Sizes are in bytes, or have a suffix: `k`, `m` or `g`.

| variable | default | meaning |
|---|---|---|
| `GC_HEAP_GROWTH` | `50` | How much a program may allocate before the next collection, in percent of the memory that the last one scanned. Small heaps may allocate more. Lower values save memory and cost time. |
| `GC_ATOMIC_WEIGHT` | `50` | How much memory without pointers (strings, `Bytes`) counts for `GC_HEAP_GROWTH`, in percent. Objects above 8 KiB count half as much. |
| `GC_INITIAL_HEAP_SIZE` | `2m` | A program can always allocate this much between two collections, and more with several threads. |
| `GC_MAXIMUM_HEAP_SIZE` | none | A program that needs a bigger heap exits with `Out of memory`. |
| `GC_MARKERS` | number of CPUs, at most 8 | Threads for marking and sweeping (1 to 32). By default, small heaps use fewer. |
| `GC_PARALLEL_MARK_MIN` | `1m` | Smaller heaps are marked by one thread. |
| `GC_HUGE_PAGES` | `1` | `0` turns off transparent huge pages. Try it if the program spends a lot of time in the kernel. |
| `GC_SPACE_SIZE` | physical memory, at least `32g` | Address space for objects up to 8 KiB, and the same again for larger ones. |
| `GC_HUGE_SPACE_SIZE` | `4096g` | Address space for objects of 2 MiB and more. |

The last two only reserve address space, which uses no memory. This is why `top` shows more than 4 TiB of virtual memory.

[DEVELOPMENT.md](DEVELOPMENT.md) lists the variables for debugging.

## Good to know

- **Signals:** Gangue stops threads with `SIGPWR`, as Boehm does. Don't change its handler, and don't block it in a thread that waits for a long time, for example in `sigwait`: collections would wait for that thread. In gdb, use `handle SIGPWR nostop noprint pass`.
- **Returning memory:** free memory goes back to the system during collections, once it has been unused for a while. `GC.collect` returns it at once, at most every 500 ms. An idle program doesn't collect, so call `GC.collect` after a peak if you need the memory elsewhere. `GC.stats.heap_size` still includes most of what was returned.
- **`ulimit -v`:** Gangue reserves less address space under a limit, and splits it between small and large objects. A program can run out of memory when one half is full: with 4 GiB, each has about 1.4 GiB. Threads also need address space for `malloc`, so set `MALLOC_ARENA_MAX=1` if the limit is low. To limit memory, `GC_MAXIMUM_HEAP_SIZE` or a cgroup work better.
- **`fork`:** the child can go on using the collector. If the parent had other threads (default builds always do), objects from before the `fork` are never finalized in the child. The child can hang if another thread was loading a shared library during the `fork`. `Process.run` and `exec` have neither problem.
- **Finalizers** run on the threads that allocate, several at once if there are many. This is the same with Boehm.

## Limitations

- `crystal i` doesn't work in a project with this shard.
- Other bindings to libgc (`lib LibGC`) don't compile.
- Loading or unloading a shared library while another thread allocates or collects can crash.
- `@[ThreadLocal]` variables don't keep objects alive, as with Boehm. Store the object somewhere else too, for example in a class variable, or it can be freed while the variable still points to it.
- Crystal code in a shared library works, but allocates more slowly. A collection could deadlock if the process later loads another library with thread-local variables. We haven't seen this happen.
- A pointer just past the end of an object only keeps it alive in registers and on the stacks of running threads, not in the heap or on the stack of a suspended fiber.
- `GC.realloc(pointer, 0)` keeps the object. Boehm frees it.
- Blocks passed to `GC.before_collect` must not allocate.
- In `GC.stats`, `unmapped_bytes` is always 0. So are `bytes_reclaimed_since_gc` and `reclaimed_bytes_before_gc` in `GC.prof_stats`.
- `CRYSTAL_TRACE=gc` prints nothing.

## Other systems

Don't use these in production.

| system | architectures | tested |
|---|---|---|
| Windows 10 or later | x86_64 | in CI, on Windows Server 2025 |
| macOS | aarch64, x86_64 | in CI, on macOS 26 |
| FreeBSD 13 or later | x86_64 | in CI, on FreeBSD 15.1 |
| Windows 10 or later | aarch64 | never run |
| NetBSD 10 or later, OpenBSD, DragonFly | x86_64 | never run |

CI runs Gangue's tests and the specs of Crystal's standard library. The systems that were never run only compile. If you try one, please tell us how it went.

There are a few differences from Linux:

- Growing objects of 2 MiB and more are copied more often.
- FreeBSD uses the signal `SIGRTMIN + 6`, and the other BSDs `SIGXFSZ`. Windows and macOS need none.
- On Windows, Gangue doesn't notice the CPU limit of a container or job object. It can then use more threads than the limit has room for, which makes pauses longer. `GC_MARKERS` sets the number of threads.
- On OpenBSD, `ulimit -d` limits the heap.
- On DragonFly, memory outside the heap doesn't count when the collector decides whether to run.

## Contributing

Merge requests are welcome at <https://gitlab.com/quasicrystal/gc>. [DEVELOPMENT.md](DEVELOPMENT.md) explains how to run the tests and benchmarks.

## Contributors

- David Keller - creator and maintainer

## License

MIT, see [LICENSE](LICENSE). Parts of `src/gc.cr` and `src/gc/runtime.cr` come from Crystal's standard library and are licensed under Apache 2.0 with a runtime library exception, see [NOTICE.md](NOTICE.md).
