#!/bin/sh
# Standalone LD_PRELOAD regression tests for OS failure handling. This is
# separate from test/run.sh, which cannot select LD_PRELOAD per test.
#
# Run from any directory:
#   test/fault_injection/run.sh
#
# To check another source tree (for example, a pre-fix git archive):
#   GC_ROOT=/tmp/prefix test/fault_injection/run.sh
# Binaries go to a directory per source tree in ${TMPDIR:-/tmp}, or to BUILD_DIR.
#
# The runner builds the shims with cc -shared -fPIC and the drivers with
# $CRYSTAL (default: crystal) and GC_ROOT/src first in CRYSTAL_PATH, using a
# private CRYSTAL_CACHE_DIR for each build.
# Every scenario has a 20-second watchdog (exit 124 means it fired). Outputs
# are compared byte-for-byte with the expected post-fix output.
set -u
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${GC_ROOT:-$(CDPATH= cd -- "$script_dir/../.." && pwd)}
root=$(CDPATH= cd -- "$root" && pwd) || exit 1
build=${BUILD_DIR:-${TMPDIR:-/tmp}/gangue$(printf %s "$root" | tr / -)/fault_injection}
mkdir -p "$build" || exit 1
build=$(CDPATH= cd -- "$build" && pwd) || exit 1
CRYSTAL=${CRYSTAL:-crystal}
crystal_path="$root/src:$("$CRYSTAL" env CRYSTAL_PATH)" || exit 1
ulimit -c 0

pass=0
fail=0

# build_driver <name> [<crystal options>]
build_driver() {
  name=$1
  shift
  cache=$(mktemp -d "$build/.crystal-cache-$name.XXXXXX") || exit 1
  CRYSTAL_CACHE_DIR="$cache" CRYSTAL_PATH="$crystal_path" "$CRYSTAL" build \
    "$script_dir/$name.cr" -o "$build/$name" "$@"
  status=$?
  rm -rf "$cache"
  if [ $status -ne 0 ]; then
    echo "FAIL $name (build exit $status)"
    exit $status
  fi
}

cc -shared -fPIC -O2 -Wall -Wextra "$script_dir/madvise_fail.c" \
  -o "$build/madvise_fail.so" || exit 1
cc -shared -fPIC -O2 -Wall -Wextra "$script_dir/mremap_fail.c" \
  -o "$build/mremap_fail.so" -ldl || exit 1
cc -shared -fPIC -O2 -Wall -Wextra "$script_dir/page_size.c" \
  -o "$build/page_size.so" -ldl || exit 1
build_driver madvise_discard
build_driver swap_relocate
build_driver grow_relocate
build_driver page_discard
build_driver page_size

# a Crystal program in a shared library, and the C program that loads it
# (--single-module, because the linker takes the @ in the names of symbols
# shared between object files for a version)
cc -O2 -Wall -Wextra "$script_dir/shared_library.c" -o "$build/shared_library_host" -ldl || exit 1
build_driver shared_library --single-module --link-flags=-shared
echo "kept: 4 of 4" > "$build/shared_library.expected"

cat > "$build/madvise.expected" <<'EOF'
dirty after failed discard: 2097152 ok
reused same slot: ok
first byte after cleared allocation: 0 ok
EOF
# expect_swap <moves> <failed>: writes the expected output of swap_relocate
# (the shim prints the last line).
expect_swap() {
  cat > "$build/swap.expected" <<EOF
relocate: ok
prefix: 5 ok
growth: 0 ok
old slot released: ok
verify ok
moves: $1, failed: $2
EOF
}
# likewise for grow_relocate
expect_grow() {
  for move in "first move" "second move" "third move" \
      "first exchange" "second exchange" "third exchange"; do
    echo "$move: contents ok, growth ok, slots ok"
  done > "$build/grow.expected"
  echo "moves: $1, failed: $2" >> "$build/grow.expected"
}

cat > "$build/page_size.expected" <<'EOF'
contents: ok
memory returned: ok
EOF

run_scenario() {
  label=$1
  binary=$2
  shim=$3
  expected=$4
  shift 4
  out="$build/$label.out"
  timeout 20 env LD_PRELOAD="$shim" GC_STRESS=0 "$@" "$build/$binary" \
    > "$out" 2>&1
  status=$?
  printf '%s\n' "--- $label (exit $status) ---"
  cat "$out"

  failed=0
  [ $status -eq 0 ] || failed=1
  if ! cmp -s "$expected" "$out"; then
    failed=1
    diff -u "$expected" "$out" || true
  fi
  if [ $failed -ne 0 ]; then
    echo "FAIL $label (exit $status)"
    fail=$((fail + 1))
  else
    echo "ok   $label"
    pass=$((pass + 1))
  fi
}

run_scenario madvise_discard madvise_discard "$build/madvise_fail.so" \
  "$build/madvise.expected"
expect_swap 2 1
for n in 1 2 3; do
  run_scenario swap_FAIL_MREMAP_AT=$n swap_relocate "$build/mremap_fail.so" \
    "$build/swap.expected" FAIL_MREMAP_AT=$n
done

# Growing objects span several mappings after a move: the pages still move, in
# as many parts as on a new kernel, and one failure doesn't stop later moves.
parts=57
expect_grow $parts 0
run_scenario grow grow_relocate "$build/mremap_fail.so" "$build/grow.expected"
run_scenario grow_KERNEL=6.16 grow_relocate "$build/mremap_fail.so" \
  "$build/grow.expected" KERNEL=6.16
expect_grow $((parts - 1)) 1
n=1
while [ $n -le $parts ]; do
  run_scenario grow_FAIL_MREMAP_AT=$n grow_relocate "$build/mremap_fail.so" \
    "$build/grow.expected" FAIL_MREMAP_AT=$n
  n=$((n + 1))
done
# without MREMAP_DONTUNMAP everything is copied, without trying again
expect_grow 0 0
run_scenario grow_KERNEL=5.6 grow_relocate "$build/mremap_fail.so" \
  "$build/grow.expected" KERNEL=5.6

# 4096 checks the same rules on this system's own pages
for size in 4096 16384 65536; do
  printf 'page size: %s\nblocks: ok\nruns: ok\n' $size > "$build/page_discard.expected"
  run_scenario page_discard_$size page_discard "$build/page_size.so" \
    "$build/page_discard.expected" EMULATED_PAGE_SIZE=$size
  for stress in 0 31; do
    run_scenario page_size_${size}_GC_STRESS=$stress page_size "$build/page_size.so" \
      "$build/page_size.expected" EMULATED_PAGE_SIZE=$size GC_STRESS=$stress
  done
done

for stress in 0 31; do
  run_scenario shared_library_GC_STRESS=$stress shared_library_host "" \
    "$build/shared_library.expected" LIBRARY="$build/shared_library" GC_STRESS=$stress
done

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
