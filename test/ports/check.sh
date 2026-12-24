#!/bin/sh
# Checks the parts for other systems as far as that goes without running them:
#
#   test/ports/check.sh [target...]
#
# 1. A program that uses all of the collector compiles for every target.
# 2. The core has no constants or class variables that initialize lazily: that
#    allocates, and would deadlock inside the allocator.
# 3. With `zig`, which has the headers and symbols of most systems: our constants
#    and structs agree with the headers, and the system has every function that the
#    collector calls.
#
# wine.sh runs the tests as Windows programs.
#
# Env: CRYSTAL (default: crystal), ZIG (default: zig). With ZIG_GLOBAL_CACHE_DIR and
# ZIG_LOCAL_CACHE_DIR, zig doesn't build the C libraries again every time.
set -u
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$here/../.." && pwd)
CRYSTAL=${CRYSTAL:-crystal}
ZIG=${ZIG:-zig}
[ $# -gt 0 ] || set -- x86_64-unknown-freebsd x86_64-unknown-netbsd x86_64-unknown-openbsd \
  x86_64-unknown-dragonfly aarch64-apple-darwin x86_64-apple-darwin \
  x86_64-pc-windows-msvc aarch64-pc-windows-msvc x86_64-pc-windows-gnu aarch64-pc-windows-gnu \
  aarch64-linux-gnu x86_64-linux-musl
path="$root/src:$("$CRYSTAL" env CRYSTAL_PATH)" || exit 1
dir=$(mktemp -d) || exit 1
trap 'rm -r "$dir"' EXIT
nm=$(command -v llvm-nm || command -v nm)
command -v "$ZIG" > /dev/null || { echo "no zig: skipping headers and symbols"; ZIG=; }
export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$dir/zig}" ZIG_LOCAL_CACHE_DIR="${ZIG_LOCAL_CACHE_DIR:-$dir/zig}"

check() {
  target=$1; out="$dir/$target"
  if ! CRYSTAL_CACHE_DIR="$out.cache" CRYSTAL_PATH="$path" "$CRYSTAL" build --cross-compile \
    -Dwithout_iconv --target "$target" "$here/program.cr" -o "$out" > "$out.log" 2>&1; then
    echo "FAIL $target: $(grep Error "$out.log" | tail -1)"; return
  fi
  object=$(ls "$out".o "$out".obj 2> /dev/null)

  lazy=$("$nm" "$object" | grep -aoE '~GC::Immix.*:(const_init|init)' | sort -u | tr '\n' ' ')
  [ -z "$lazy" ] || { echo "FAIL $target: lazy initialization of $lazy"; return; }

  case $target in
    *-dragonfly | *-linux-*) zig= ;; # zig doesn't have it, or it is tested for real
    x86_64-unknown-*) zig=x86_64-${target##*-} ;;
    *-apple-darwin) zig=${target%%-*}-macos ;;
    *-windows-*) zig=${target%%-*}-windows-gnu ;;
    *) zig= ;;
  esac
  [ -n "$ZIG" ] && [ -n "$zig" ] || { echo "ok   $target (compiled)"; return; }

  # numbers only: hexadecimal and suffixes like C's, products and sums as they are
  grep '^GC_CONSTANT' "$out.log" | sed -E 's/_(u|i)(8|16|32|64)//g; s/([0-9])_([0-9])/\1\2/g; s/LibC::SIGRTMIN/65/; s/LibC::SIGXFSZ/25/' |
    sed -nE 's/^GC_CONSTANT ([A-Z0-9_]+) (.*)$/#define GC_\1 (\2)/p' > "$out.h"
  if ! "$ZIG" cc -target "$zig" -Wno-everything -include "$out.h" -c "$here/headers.c" -o "$out.headers.o" > "$out.headers" 2>&1; then
    echo "FAIL $target: headers: $(grep error: "$out.headers" | head -5)"; return
  fi

  # what the collector needs, by its prefixes; the program's other libraries
  # (the unwinder, for example) aren't there
  "$ZIG" cc -target "$zig" "$object" -o "$out.linked" -lpthread $(case $target in *windows*) echo -lntdll -lole32 -lws2_32 -ldbghelp -lshell32 -ladvapi32 -municode ;; esac) > "$out.link" 2>&1
  missing=$(grep -oE 'undefined symbol: .*' "$out.link" | grep -vE '_Unwind|_GCC_specific_handler|pcre2|__udivti3|__cxa|_fltused|type_info' | sort -u | tr '\n' ' ')
  [ -z "$missing" ] || { echo "FAIL $target: $missing"; return; }
  echo "ok   $target (compiled, headers, symbols)"
}

for target in "$@"; do check "$target" & done > "$dir/results"
wait
sort "$dir/results"
! grep -q ^FAIL "$dir/results"
