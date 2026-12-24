#!/bin/sh
# Differential integration tests: every test/*.cr is built once against the
# stdlib's Boehm GC and once against this GC (with -Dgc_debug unless
# TEST_FLAGS overrides it), run, and the outputs/exit codes compared.
#
#   test/run.sh [name-filter]
#
# Env: TEST_FLAGS (extra flags for the immix build, default "-Dgc_debug"),
#      TEST_STRESS (space-separated GC_STRESS values to additionally run the
#      immix build with, default "5 31"), CRYSTAL (compiler binary, default
#      "crystal"), CRYSTAL_STDLIB (the compiler's stdlib directory; default:
#      the compiler's own CRYSTAL_PATH). Set CRYSTAL and CRYSTAL_STDLIB to
#      test with a different compiler. BUILD_DIR: where binaries, outputs and
#      compiler caches go (default: a directory per checkout in
#      ${TMPDIR:-/tmp}).
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build=${BUILD_DIR:-${TMPDIR:-/tmp}/gangue$(printf %s "$root" | tr / -)/test}
mkdir -p "$build" || exit 1
# compiler caches (Crystal's and quasicrystal's) go there too
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$build/cache}"
export QUASI_CACHE_SIZE="${QUASI_CACHE_SIZE:-500M}"
CRYSTAL=${CRYSTAL:-crystal}
flags=${TEST_FLAGS--Dgc_debug}
stress=${TEST_STRESS-5 31}
filter=${1:-}

if [ -n "${CRYSTAL_STDLIB:-}" ]; then
  base_path="$CRYSTAL_STDLIB/src:$CRYSTAL_STDLIB/lib"
else
  base_path=$("$CRYSTAL" env CRYSTAL_PATH)
fi
ref_build() { CRYSTAL_PATH="$base_path" "$CRYSTAL" build "$@"; }
gc_build() { CRYSTAL_PATH="$root/src:$base_path" "$CRYSTAL" build "$@"; }

gc_build "$root/test/support/override_check.cr" -o "$build/override_check" &&
  "$build/override_check" || exit 1

pass=0; fail=0
for src in "$root"/test/*.cr; do
  name=$(basename "$src" .cr)
  case "$name" in *"$filter"*) ;; *) continue ;; esac

  if ! ref_build "$src" -o "$build/$name.boehm" ||
     ! gc_build $flags "$src" -o "$build/$name.immix"; then
    echo "FAIL $name (build)"; fail=$((fail + 1)); continue
  fi

  "$build/$name.boehm" > "$build/$name.boehm.out" 2>&1; boehm_status=$?
  if [ $boehm_status -ne 0 ]; then
    echo "FAIL $name (reference run exited $boehm_status)"; fail=$((fail + 1))
    continue
  fi

  for level in 0 $stress; do
    label=$name
    [ "$level" = 0 ] || label="$name (GC_STRESS=$level)"
    GC_STRESS=$level "$build/$name.immix" > "$build/$name.immix.out" 2>&1; immix_status=$?
    if [ $immix_status -ne 0 ] || ! cmp -s "$build/$name.boehm.out" "$build/$name.immix.out"; then
      echo "FAIL $label (exit $immix_status)"
      diff "$build/$name.boehm.out" "$build/$name.immix.out" | head -20
      fail=$((fail + 1))
    else
      echo "ok   $label"; pass=$((pass + 1))
    fi
  done
done

echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
