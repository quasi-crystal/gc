# Core of the collector.
#
# Everything below `GC::Immix` must only depend on primitives, `Pointer`,
# `LibC` and the atomic primitives, so it doesn't depend on a particular
# standard library. In particular the core must never allocate on the GC heap,
# `raise`, or create closures.
#
# Requiring this file does not touch the public `GC` API, so unit specs can
# load the core on top of the regular (Boehm) GC.

require "c/fcntl"
require "c/stdio"
require "c/sys/resource"
require "c/time"
require "./immix/lib_c"
require "./immix/config"
require "./immix/atomics"
require "./immix/debug"
require "./immix/free_trace"
require "./immix/os"
require "./immix/bitmap"
require "./immix/collections"
require "./immix/immix_space"
require "./immix/large_object_space"
require "./immix/huge_space"
require "./immix/layout"
require "./immix/roots"
require "./immix/threads"
require "./immix/finalization"
require "./immix/heap"
require "./immix/marking"
