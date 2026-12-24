#!/bin/sh
# Builds test/*.cr as Windows programs (x86_64, MinGW), runs them with Wine and
# compares their output with that of the Boehm GC on Linux.
#
#   test/ports/wine.sh [name-filter]
#
# Needs wine and x86_64-w64-mingw32-gcc. Wine isn't Windows (its memory manager and
# the way it stops threads differ), so this shows bugs, but not their absence.
#
# Env: TEST_FLAGS (default "-Dgc_debug"), TEST_STRESS (default "5 31"), JOBS (default
# 4), TEST_TIMEOUT (seconds, default 240), BUILD_DIR, WINEPREFIX (default: in BUILD_DIR).
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
build=${BUILD_DIR:-${TMPDIR:-/tmp}/gangue$(printf %s "$root" | tr / -)/wine}
mkdir -p "$build" || exit 1
export root build WINEDEBUG=-all WINEPREFIX="${WINEPREFIX:-$build/prefix}" DISPLAY=
export flags="${TEST_FLAGS--Dgc_debug}" limit="${TEST_TIMEOUT:-240}" stdlib="$(crystal env CRYSTAL_PATH)"
jobs=${JOBS:-4}
[ -d "$WINEPREFIX" ] || wineboot -i > /dev/null 2>&1

# These use fork, signals, POSIX threads or limits of Unix.
skip=' blocked_signals finalizer_cycles fork fork_switches large_unlocked raw_threads release ulimit '
names=$(for file in "$root"/test/*.cr; do
  name=$(basename "$file" .cr)
  case $skip in *" $name "*) continue ;; esac
  case $name in *"${1:-}"*) echo "$name" ;; esac
done)

echo "$names" | xargs -P "$jobs" -I{} sh -c '
  cd "$build" && export CRYSTAL_CACHE_DIR="$build/cache-{}"
  CRYSTAL_PATH="$stdlib" crystal build "$root/test/{}.cr" -o {}.boehm > {}.log 2>&1 && ./{}.boehm > {}.expected 2>&1 &&
  CRYSTAL_PATH="$root/src:$stdlib" crystal build $flags --cross-compile --target x86_64-pc-windows-gnu -Dwithout_iconv \
    "$root/test/{}.cr" -o {} >> {}.log 2>&1 &&
  x86_64-w64-mingw32-gcc {}.obj -o {}.exe -municode -Wl,--stack,0x800000 -lntdll -lole32 -lws2_32 -ldbghelp -lshell32 \
    -ladvapi32 >> {}.log 2>&1 || { rm -f {}.exe; echo "FAIL {} (build, see $build/{}.log)"; }
  rm -rf "$CRYSTAL_CACHE_DIR"' > "$build/results"

for level in 0 ${TEST_STRESS-5 31}; do for name in $names; do echo "$name $level"; done; done |
  xargs -P "$jobs" -L1 sh -c '
    cd "$build" && [ -f "$0.exe" ] || exit 0
    GC_STRESS=$1 timeout "$limit" wine "$0.exe" > "$0.$1.raw" 2>&1; status=$?
    tr -d "\r" < "$0.$1.raw" > "$0.$1.out"
    if [ $status = 0 ] && cmp -s "$0.expected" "$0.$1.out"; then echo "ok   $0 (GC_STRESS=$1)"
    else echo "FAIL $0 (GC_STRESS=$1, exit $status, see $build/$0.$1.out)"; fi' >> "$build/results"
sort -k2 "$build/results"
! grep -q ^FAIL "$build/results"
