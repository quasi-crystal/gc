# Gangue GC

A garbage collector for Crystal, written in Crystal. It replaces the Boehm GC of the standard library.

Gangue is a mark-region collector of the Immix family. It is conservative, does not move objects, and stops all threads during a collection. Marking and sweeping run on several threads.

## Requirements

- Linux on x86_64 or aarch64, 64-bit only.
- glibc or musl. With musl, static linking works too.
- Crystal 1.22.3 or later.
- Linux 5.15 or later for default builds. Crystal 1.22 programs with execution contexts fail to start on Linux 5.4 and 5.10, with the Boehm GC too.

Development and tests happen on x86_64 with 4 KiB pages. The aarch64 code has not been run on aarch64 hardware yet. Kernels with 16 KiB and 64 KiB pages are supported, but only tested by emulating them on x86_64.

Before Linux 5.7, a large buffer that outgrows its reserved address space is copied. Later kernels move its pages instead.

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     gc:
       gitlab: quasicrystal/gc
   ```

2. Run `shards install`.

3. Build as usual, from the directory that contains `lib`:

   ```sh
   shards build
   ```

No code changes are needed. libgc is not linked.

The dependency must be called `gc`. Every Crystal program starts with `require "gc"`, and the compiler looks in `lib` before it looks in the standard library. So it finds `lib/gc/src/gc.cr` first.

`lib` is relative to the current directory. **If you build from another directory, the program silently uses the Boehm GC.** This program prints which one it uses:

```crystal
{% if GC.has_constant?(:Immix) %}
  puts "Gangue #{GC::Immix::VERSION}"
{% else %}
  puts "Boehm GC"
{% end %}
```

To try Gangue without a shard, clone this repository and put its `src` first in `CRYSTAL_PATH`:

```sh
CRYSTAL_PATH="/path/to/gc/src:$(crystal env CRYSTAL_PATH)" crystal run program.cr
```

## Configuration

The environment variables are read once, when the program starts. Sizes are in bytes and accept the suffixes `k`, `m` and `g`. A value that is not a number with an optional suffix is ignored.

| variable | default | meaning |
|---|---|---|
| `GC_INITIAL_HEAP_SIZE` | `2m` | The program allocates at least this much between two collections, and 1 MiB more for each further thread that allocates as much as the busiest. |
| `GC_HEAP_GROWTH` | `50` | How much the program may allocate before the next collection, in percent of the memory the last one had to scan: what survived it, and the stacks of fibers and threads. Small heaps may allocate more: about twice as much at 36 MiB, four times at 4 MiB. Lower values save memory and cost time. |
| `GC_ATOMIC_WEIGHT` | `50` | How much pointer-free memory (strings, `Bytes`) counts for `GC_HEAP_GROWTH`, in percent. At most 100. Objects above 8 KiB count half as much. |
| `GC_MAXIMUM_HEAP_SIZE` | none | Limit of the heap. A program that needs more exits with status 1 and `Out of memory`. The collector's own tables are not included. |
| `GC_MARKERS` | number of CPUs, at most 8 | Threads that mark and sweep, including the one that started the collection. 1 disables the helper threads. At most 32. The default respects the CPU affinity and the CPU quota of the cgroup (v2), and uses only 4 threads for less than 40 MiB of live memory, up to 8 for 64 MiB. If you set a number, every parallel collection uses that many. |
| `GC_PARALLEL_MARK_MIN` | `1m` | Use the helper threads only if at least this much memory survived the last collection. |
| `GC_HUGE_PAGES` | `1` | 1 asks the kernel for transparent huge pages, except for the start of the heap and around objects from 8 to 128 KiB (often I/O buffers that are hardly used). 0 does not: try it if a program spends much time in the kernel while memory is fragmented. Has no effect with 16 KiB and 64 KiB pages. |
| `GC_SPACE_SIZE` | physical memory, at least `32g` | Address space for objects up to 8 KiB, and the same again for larger ones. It limits how much of each kind can exist. |
| `GC_HUGE_SPACE_SIZE` | `4096g` | Address space for objects of 2 MiB and more. |

Reserved address space uses no memory, but tools like `top` show it as virtual size (more than 4 TiB by default). The last two defaults are lower under `ulimit -v`, see below.

### Debugging

These variables help to find bugs in the collector, or to measure it. Don't set them in production.

| variable | meaning |
|---|---|
| `GC_DEBUG_STATS` | If set, to any value: print statistics after every collection and at exit, on stderr. |
| `GC_STRESS` | Collect on every Nth slow path of the allocator. |
| `GC_DEBUG_NO_FREE` | If set, to any value: ignore explicit frees. |
| `GC_DEBUG_VERIFY` | If set, to any value: check after marking that marked objects only refer to marked objects. Needs `-Dgc_debug`. Very slow. |
| `GC_FREE_MODE` | How explicit frees work: 0 only with the lock, 1 adds the fast path for the last allocation, 2 (default) adds free lists. |
| `GC_LAZY_ROOTS` | Which stacks are scanned in parallel: 0 none, 1 those of suspended fibers, 2 also those of other threads, 3 (default) like 2 with a faster scanner. |

Compiler flags: `-Dgc_debug` enables assertions, checks the heap after every collection and overwrites freed memory. `-Dgc_free_trace` records recent frees and prints those of a pointer that `realloc` rejects. `-Dgc_mark_stats` adds counters to `GC_DEBUG_STATS`.

## Behavior

### Signals

Gangue stops threads with `SIGPWR`, like the Boehm GC on Linux.

- Don't change the handler of this signal.
- A thread that has allocated may block `SIGPWR` for a while: it is unblocked when the thread has to wait for the collector. But if the thread then neither allocates nor switches fibers, for example in `sigwait` with all signals blocked, every collection waits for it. Leave `SIGPWR` unblocked there.
- `SIGPWR` doesn't end the program when it comes from elsewhere.
- In gdb, use `handle SIGPWR nostop noprint pass`.

### Memory outside the heap

Objects with finalizers may own memory that the collector doesn't manage, like the ones that wrap LLVM or OpenSSL. While a program makes such objects, the growth of the whole process counts too, so that it collects before that memory piles up. Free such memory explicitly where you can.

### Memory returned to the system

Free memory goes back to the system during collections only. In automatic collections, it must have stayed unused for two more collections, at least 500 ms apart. `GC.collect` returns it at once, but at most every 500 ms: a program that calls it in a loop would otherwise need the same memory again and again. An idle program does not collect, so it keeps its memory.

This covers areas of at least 32 KiB (64 KiB for objects above 8 KiB) without any live object. Among objects up to 8 KiB, whole pages between live objects are returned too (one automatic collection later), where at least half of a 32 KiB area is free. Smaller gaps are reused, but not returned.

To return memory after a peak, call `GC.collect` once. What finalizers release, and objects that only become garbage when these have run, need another call at least 500 ms later.

`GC.stats.heap_size` still includes most of the returned memory, and `unmapped_bytes` is always 0. Look at the resident size of the process instead.

### Limited address space (`ulimit -v`)

Under a limit, Gangue reserves less address space and uses fewer helper threads if the limit is low. The heap is then split into a part for objects up to 8 KiB and an equal part for larger ones. A program runs out of memory when one part is full, even if the other is empty. The Boehm GC has no such split, so it can use more of the limit.

| `ulimit -v` | each part, about |
|---|---:|
| 1 GiB | 160 MiB |
| 4 GiB | 1.4 GiB |
| 16 GiB | 5.4 GiB |

`GC_SPACE_SIZE` overrides the size of the parts. If the reservation then fails, the program aborts at startup.

glibc reserves up to 64 MiB of address space per thread for `malloc`. Under a low limit, set `MALLOC_ARENA_MAX=1` for programs with several threads. Without it they can fail to start, or hang, with either collector.

To limit memory rather than address space, use a cgroup or `GC_MAXIMUM_HEAP_SIZE`.

### `fork`

The child of a `fork` can go on using the collector, also if the parent had several threads. `Process.run` and `exec` are not affected by the following.

- Only the thread that called `fork` exists in the child. If there were others, objects from before the `fork` are never finalized in the child. Default builds always have more than one thread.
- If another thread was loading a shared library during the `fork`, or was inside `dl_iterate_phdr`, the child can hang in its next collection. glibc does not reset the lock of its loader in the child.
- If the collector was disabled with `GC.disable`, by any thread, it is also disabled in the child.

## Limitations

- **Interpreter:** `crystal i` does not work in a project with this shard.
- **Other bindings to libgc:** code that declares `lib LibGC` does not compile. Gangue defines a module of that name, with `size` and `base` only.
- **Loading shared libraries:** loading or unloading one (`dlopen`, `dlclose`) while another thread allocates or collects can crash.
- **Thread-local variables of shared libraries** keep objects alive only on the thread that runs the collection.
- **Crystal code as a shared library** works, but allocation is slower there. If the process later loads another library with thread-local variables, a collection could deadlock. This has not been observed.
- **Pointers just past the end of an object** keep it alive only in running code (registers and the stacks of threads). They don't in the heap or on the stack of a suspended fiber.
- **Finalizers** run on the threads that allocate, several at once if there are many, as with the Boehm GC. They must not make an object reachable that is itself waiting for its finalizer. The Boehm GC has the same limitation.
- **Double frees** with `GC.free` are not detected. The Boehm GC doesn't detect them either.
- **`GC.realloc(pointer, 0)`** keeps the object. The Boehm GC frees it and returns a null pointer.
- **`GC.before_collect`** blocks must not allocate.
- **`GC.prof_stats`:** `bytes_reclaimed_since_gc` and `reclaimed_bytes_before_gc` are always 0.
- **Tracing:** with `-Dtracing`, `CRYSTAL_TRACE=gc` prints nothing.

## Performance

`bench/run.sh` builds every `bench/*.cr` against both GCs (`--release`, checksums compared) and reports median wall time, peak RSS and collection counts. Example results of one session with `BENCH_RUNS=5`, on x86_64 Linux (Ryzen 9 5900X) with Crystal 1.22.3. The machine was otherwise idle. `parallel` and `phases` are not in the table, because they measure other things:

| benchmark | boehm time (s) | immix time (s) | boehm RSS (MB) | immix RSS (MB) | boehm GCs | immix GCs |
|---|---:|---:|---:|---:|---:|---:|
| array_growth | 0.22 | 0.11 | 86.4 | 48.9 | 23 | 43 |
| binary_trees | 0.25 | 0.14 | 16.3 | 25.3 | 91 | 54 |
| containers | 0.72 | 0.67 | 56.8 | 61.0 | 81 | 71 |
| fibers | 0.41 | 0.17 | 63.2 | 21.5 | 103 | 45 |
| hash_churn | 0.28 | 0.15 | 5.3 | 6.7 | 274 | 95 |
| http_server | 1.73 | 1.59 | 53.9 | 56.6 | 42 | 12 |
| huge_growth | 1.73 | 0.67 | 1361.6 | 763.1 | 29 | 34 |
| interleaved_growth | 0.77 | 0.48 | 100.3 | 65.0 | 35 | 163 |
| json | 0.30 | 0.21 | 4.4 | 5.1 | 416 | 90 |
| json_generate | 0.87 | 0.70 | 249.4 | 252.4 | 9 | 7 |
| large_churn | 1.78 | 0.98 | 1638.5 | 1727.5 | 133 | 67 |
| live_heap | 0.96 | 0.64 | 62.3 | 67.5 | 52 | 34 |
| mixed_cache | 0.86 | 0.58 | 55.4 | 56.7 | 48 | 24 |
| reverse_complement | 0.47 | 0.37 | 184.9 | 164.7 | 14 | 13 |
| strings | 0.20 | 0.08 | 3.7 | 4.9 | 828 | 102 |

`large_churn` replaces large objects of random sizes all the time. It depends most on the state of the machine: when memory is fragmented, the kernel stalls the program while it looks for free huge pages, and we have seen it take several times as long. With `GC_HUGE_PAGES=0` this doesn't happen, but it took 1.58 s here.

`http_server` has 500 keep-alive connections. After one `GC.collect`, 21 MB of its memory are left with this GC, and 52 MB with Boehm.

### Real-world: a Kemal server

A [Kemal](https://kemalcr.com) application that answers with small JSON documents, under load from `wrk`. All clients disconnected and came back once. The table shows the resident memory of the server, as medians of 5 runs:

| connections | | Boehm (MB) | this GC (MB) |
|---:|---|---:|---:|
| 100 | under load | 24 | 26 |
| | after one `GC.collect` | 24 | 14 |
| 1000 | under load | 133 | 104 |
| | after one `GC.collect` | 133 | 37 |

### Real-world: the Crystal compiler

The official Crystal compiler (1.22.3) builds and runs on this GC. We built it from source twice with `--release`: once with the stdlib's Boehm GC, once with this shard first in `CRYSTAL_PATH`. Both compilers then did the same work, in 5 alternating runs each, on the machine above. Every run started with an empty compiler cache. The table shows medians.

| task | compiler with | time (s) | peak RSS (MB) |
|---|---|---:|---:|
| type-check the standard library's specs (`--no-codegen`) | Boehm (stdlib) | 18.20 | 2723 |
| | this GC | 10.80 | 2460 |
| build the compiler (without `--release`) | Boehm (stdlib) | 30.29 | 4690 |
| | this GC | 20.29 | 4094 |

While it generates code, much of the compiler's memory belongs to LLVM, outside the heap. Both compilers produced byte-identical binaries for the same source, also with `--release`.

## Development

```sh
crystal spec                   # unit specs
test/run.sh                    # differential tests against the Boehm GC
test/fault_injection/run.sh    # failing system calls, other kernels and page sizes
bench/run.sh                   # benchmarks against the Boehm GC
```

The tests and benchmarks need libgc for the comparison. `bench/run.sh` also needs GNU time as `/usr/bin/time`. Both scripts take a part of a test's name as a filter, and describe their options at the top.

## Contributing

1. Fork it (<https://gitlab.com/quasicrystal/gc/-/forks/new>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Merge Request

## Contributors

- David Keller - creator and maintainer

## License

MIT, see [LICENSE](LICENSE). Parts of `src/gc.cr` and `src/gc/runtime.cr` come from Crystal's standard library and are licensed under Apache 2.0 with a runtime library exception, see [NOTICE.md](NOTICE.md).
