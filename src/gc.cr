# Replaces the stdlib's `gc.cr` (found earlier in `CRYSTAL_PATH`): neither
# `gc/boehm` nor `gc/none` is loaded; must provide the full stdlib `GC` API.
#
# Parts of this file come from `src/gc.cr` of Crystal 1.22.3, Copyright
# 2012-2026 Manas Technology Solutions, licensed under Apache-2.0 WITH
# Swift-exception, and were changed for Gangue: see NOTICE.md.

{% unless flag?(:unix) %}
  {% raise "gc: only unix targets are supported for now" %}
{% end %}

require "crystal/system/print_error"
require "./gc/immix"

# The quasicrystal compiler's annotations for the runtime's allocators,
# declared here because this file replaces the ones of the stdlib that declare
# them.
module Quasi
  # The escape analysis takes the result of `GC.malloc_atomic` as fresh memory
  # without pointers and follows a buffer through `GC.realloc`, so a
  # `String.new(capacity)` that doesn't escape can live in a stack slot. The
  # contract: `malloc_atomic` returns fresh memory that no pointer refers to,
  # and `realloc` returns its pointer unchanged when it doesn't grow the
  # object. The official compiler ignores it.
  annotation Allocator
  end

  # The result is fresh memory that nothing else the caller can reach points
  # into (LLVM's `noalias`). Never for `realloc`, which may return its argument.
  annotation NoAlias
  end

  # The official compiler ignores unknown annotations on a `def`, but rejects
  # them on a `fun`, so those are guarded with this constant.
  {% if Crystal::DESCRIPTION.starts_with?("Quasicrystal") %}
    FUN_ANNOTATIONS = true
  {% end %}
end

# :nodoc:
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc(size : UInt32) : Void*
  GC.malloc(LibC::SizeT.new(size))
end

# :nodoc:
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc_atomic(size : UInt32) : Void*
  GC.malloc_atomic(LibC::SizeT.new(size))
end

# :nodoc:
fun __crystal_realloc(pointer : Void*, size : UInt32) : Void*
  GC.realloc(pointer, LibC::SizeT.new(size))
end

# :nodoc:
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc64(size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.malloc(LibC::SizeT.new!(size))
end

# :nodoc:
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc_atomic64(size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.malloc_atomic(LibC::SizeT.new!(size))
end

# :nodoc:
#
# Like `__crystal_malloc64`, but the memory may hold anything
# (`uninitialized T`): caller overwrites it all before reading. A permission,
# not a promise: the memory may be zeroed.
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc_uninitialized64(size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.malloc_uninitialized(LibC::SizeT.new!(size))
end

# :nodoc:
#
# Like `__crystal_malloc_atomic64`, but the memory is zeroed (clean memory,
# such as fresh pages, isn't cleared again).
{% if Quasi.has_constant?(:FUN_ANNOTATIONS) %} @[Quasi::NoAlias] {% end %}
fun __crystal_malloc_atomic_zeroed64(size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.malloc_atomic_zeroed(LibC::SizeT.new!(size))
end

# :nodoc:
fun __crystal_realloc64(ptr : Void*, size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.realloc(ptr, LibC::SizeT.new!(size))
end

# :nodoc:
#
# Like `__crystal_realloc64`, but the growth is zeroed for atomic objects too,
# only from the old extent on (reads as zero from the old size if the object
# came from a zeroing allocation).
fun __crystal_realloc_zeroed64(ptr : Void*, size : UInt64) : Void*
  {% if flag?(:bits32) %}
    GC.oom(size) if size > UInt32::MAX
  {% end %}
  GC.realloc_zeroed(ptr, LibC::SizeT.new!(size))
end

module GC
  struct Stats
    # The system memory allocated by the GC for its HEAP, in bytes.
    getter heap_size : UInt64

    # Approximate number of free bytes in the GC HEAP.
    getter free_bytes : UInt64

    # The size (in bytes) of virtual memory that the GC returned to the OS.
    getter unmapped_bytes : UInt64

    # Total memory allocated by the GC since the last collection, in bytes.
    getter bytes_since_gc : UInt64

    # Total memory allocated by the GC since the program started, in bytes.
    getter total_bytes : UInt64

    def initialize(@heap_size, @free_bytes, @unmapped_bytes, @bytes_since_gc, @total_bytes)
    end

    @[Deprecated]
    def copy_with(heap_size = @heap_size, free_bytes = @free_bytes, unmapped_bytes = @unmapped_bytes, bytes_since_gc = @bytes_since_gc, total_bytes = @total_bytes)
      self.class.new(heap_size, free_bytes, unmapped_bytes, bytes_since_gc, total_bytes)
    end

    @[Deprecated]
    def clone
      self.class.new(@heap_size, @free_bytes, @unmapped_bytes, @bytes_since_gc, @total_bytes)
    end
  end

  record ProfStats,
    heap_size : UInt64,
    free_bytes : UInt64,
    unmapped_bytes : UInt64,
    bytes_since_gc : UInt64,
    bytes_before_gc : UInt64,
    non_gc_bytes : UInt64,
    gc_no : UInt64,
    markers_m1 : UInt64,
    # Gangue does not maintain Boehm's approximate reclaimed-byte counters.
    # Its sweep returns live bytes, while explicit frees and free-list reuse
    # are tracked separately; a live-byte delta would have different semantics.
    # These two fields therefore stay zero rather than reporting a fabricated
    # reclaimed total (see `GC.prof_stats` in runtime.cr).
    bytes_reclaimed_since_gc : UInt64,
    reclaimed_bytes_before_gc : UInt64,
    expl_freed_bytes_since_gc : UInt64,
    # Cumulative bytes successfully committed through `Immix::OS.commit`.
    # Reservations, relocations, and discards don't change this total; unlike
    # `heap_size`, it never decreases. See `Immix::OS` for what is included.
    obtained_from_os_bytes : UInt64

  # :nodoc:
  #
  # Aborts the program when the GC failed to allocate memory. Must not
  # allocate memory itself.
  def self.oom(size) : NoReturn
    Crystal::System.print_error "Out of memory: failed to allocate %llu bytes\n", size.to_u64!
    LibC.exit(1)
  end

  # Allocates and clears *size* bytes of memory that may contain pointers.
  @[Quasi::NoAlias]
  def self.malloc(size : Int) : Void*
    malloc(LibC::SizeT.new(size))
  end

  # Allocates *size* bytes of pointer-free memory. The memory is not cleared.
  @[Quasi::NoAlias]
  def self.malloc_atomic(size : Int) : Void*
    malloc_atomic(LibC::SizeT.new(size))
  end

  # Allocates *size* bytes that may contain pointers, without clearing;
  # caller must overwrite all of it before reading (stale contents may be
  # scanned conservatively until then).
  @[Quasi::NoAlias]
  def self.malloc_uninitialized(size : Int) : Void*
    malloc_uninitialized(LibC::SizeT.new(size))
  end

  # Allocates and clears *size* bytes of pointer-free memory.
  @[Quasi::NoAlias]
  def self.malloc_atomic_zeroed(size : Int) : Void*
    malloc_atomic_zeroed(LibC::SizeT.new(size))
  end

  # Changes the allocated memory size of *pointer* to *size*. The growth is
  # zeroed if the memory may hold pointers, uninitialized otherwise.
  def self.realloc(pointer : T*, size : Int) : T* forall T
    realloc(pointer.as(Void*), LibC::SizeT.new(size)).as(T*)
  end

  # Like `realloc`, but the growth is zeroed for pointer-free memory too.
  def self.realloc_zeroed(pointer : T*, size : Int) : T* forall T
    realloc_zeroed(pointer.as(Void*), LibC::SizeT.new(size)).as(T*)
  end
end

require "./gc/runtime"
