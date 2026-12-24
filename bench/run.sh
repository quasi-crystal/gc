#!/bin/sh
# Benchmarks this GC against the stdlib's Boehm GC.
#
#   bench/run.sh [name-filter]
#
# Every bench/*.cr is built in release mode against both GCs, run BENCH_RUNS
# times each, and reported as a markdown table: median wall time, peak RSS
# (max over runs) and the number of collections. The checksums printed on
# stdout must match between the two GCs.
#
# Env:
#   BENCH_RUNS=3           runs per GC
#   BENCH_FLAGS=""         extra compiler flags for both builds (e.g. -Dpreview_mt)
#   BENCH_ARG_<name>=N     override a benchmark's size argument
#   CRYSTAL=crystal        compiler binary
#   CRYSTAL_STDLIB=        the compiler's stdlib directory (default: the
#                          compiler's own CRYSTAL_PATH). Set CRYSTAL and
#                          CRYSTAL_STDLIB to benchmark with another compiler.
#   BUILD_DIR=             where binaries, outputs and compiler caches go
#                          (default: a directory per checkout in ${TMPDIR:-/tmp})
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build=${BUILD_DIR:-${TMPDIR:-/tmp}/gangue$(printf %s "$root" | tr / -)/bench}
mkdir -p "$build" || exit 1
# compiler caches (Crystal's and quasicrystal's) go there too
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$build/cache}"
export QUASI_CACHE_SIZE="${QUASI_CACHE_SIZE:-500M}"
CRYSTAL=${CRYSTAL:-crystal}
runs=${BENCH_RUNS:-3}
flags=${BENCH_FLAGS:-}
filter=${1:-}
status=0
if [ -n "${CRYSTAL_STDLIB:-}" ]; then
  base_path="$CRYSTAL_STDLIB/src:$CRYSTAL_STDLIB/lib"
else
  base_path=$("$CRYSTAL" env CRYSTAL_PATH)
fi
# quasicrystal has presets instead of `--release`
case "$("$CRYSTAL" --version)" in
  quasi*) release="-P release" ;;
  *) release="--release" ;;
esac
ref_build() { CRYSTAL_PATH="$base_path" "$CRYSTAL" build "$@"; }
gc_build() { CRYSTAL_PATH="$root/src:$base_path" "$CRYSTAL" build "$@"; }

# run <binary> <arg> <prefix>: writes <prefix>.times, <prefix>.rss, <prefix>.out, <prefix>.gc
run() {
  : > "$3.times"; : > "$3.rss"
  i=0
  while [ $i -lt "$runs" ]; do
    if ! /usr/bin/time -f "%e %M" -o "$3.time" "$1" $2 > "$3.out" 2> "$3.err"; then
      echo "  $(basename "$1") failed:" >&2; tail -5 "$3.err" >&2; return 1
    fi
    tail -1 "$3.time" | cut -d' ' -f1 >> "$3.times"
    tail -1 "$3.time" | cut -d' ' -f2 >> "$3.rss"
    i=$((i + 1))
  done
  grep '^gc:' "$3.err" | sed 's/.*collections=\([0-9]*\).*/\1/' > "$3.gc"
}

median() { sort -n "$1" | awk '{ a[NR] = $1 } END { print a[int((NR + 1) / 2)] }'; }
max_mb() { sort -n "$1" | tail -1 | awk '{ printf "%.1f", $1 / 1024 }'; }

printf '| benchmark | boehm time (s) | immix time (s) | boehm RSS (MB) | immix RSS (MB) | boehm GCs | immix GCs |\n'
printf '|---|---:|---:|---:|---:|---:|---:|\n'

for src in "$root"/bench/*.cr; do
  name=$(basename "$src" .cr)
  case "$name" in *"$filter"*) ;; *) continue ;; esac
  arg=$(eval echo "\${BENCH_ARG_$name:-}")

  if ! ref_build $release $flags "$src" -o "$build/$name.boehm" ||
     ! gc_build $release $flags "$src" -o "$build/$name.immix"; then
    echo "| $name | build failed | | | | | |"; status=1; continue
  fi

  if ! run "$build/$name.boehm" "$arg" "$build/$name.boehm" ||
     ! run "$build/$name.immix" "$arg" "$build/$name.immix"; then
    echo "| $name | run failed | | | | | |"; status=1; continue
  fi

  note=""
  if ! cmp -s "$build/$name.boehm.out" "$build/$name.immix.out"; then
    note=" (CHECKSUM MISMATCH)"; status=1
  fi

  printf '| %s%s | %s | %s | %s | %s | %s | %s |\n' "$name" "$note" \
    "$(median "$build/$name.boehm.times")" "$(median "$build/$name.immix.times")" \
    "$(max_mb "$build/$name.boehm.rss")" "$(max_mb "$build/$name.immix.rss")" \
    "$(cat "$build/$name.boehm.gc")" "$(cat "$build/$name.immix.gc")"
done

exit $status
