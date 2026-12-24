# Development

```sh
crystal spec                   # unit specs
test/run.sh                    # compares the output of test programs with the Boehm GC
test/fault_injection/run.sh    # failing system calls, other kernels and page sizes
test/ports/check.sh            # compiles for other systems, compares with their headers (needs zig)
test/ports/wine.sh             # the tests as Windows programs (needs Wine and MinGW)
bench/run.sh                   # benchmarks against the Boehm GC
```

The tests and benchmarks need libgc for the comparison, and `bench/run.sh` needs GNU time as `/usr/bin/time`. Both take a part of a test's name as a filter. Their options are described at the top of each script.

`large_churn` varies a lot between runs: when memory is fragmented, the kernel stalls the program while it looks for free huge pages.

## Environment variables for debugging

| variable | meaning |
|---|---|
| `GC_DEBUG_STATS` | Print statistics after every collection and at exit, on stderr. |
| `GC_STRESS` | Collect on every Nth slow path of the allocator. |
| `GC_DEBUG_NO_FREE` | Ignore explicit frees. |
| `GC_DEBUG_VERIFY` | Check after marking that marked objects only refer to marked objects. Needs `-Dgc_debug`. Very slow. |

`GC_STRESS` takes a number. The others are on if they are set, to any value.

## Compiler flags

| flag | meaning |
|---|---|
| `-Dgc_debug` | Enable assertions, check the heap after every collection and overwrite freed memory. |
| `-Dgc_free_trace` | Record recent frees, and print those of a pointer that `realloc` rejects. |
