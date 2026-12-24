# The system layer. Everything else in the core names no function or constant of
# a particular system. `OS` provides:
#
# - memory: `page_size`, `reserve`, `commit`, `discard`, `release`, `try_map`;
#   if `DECOMMITS`, also `decommit`, `recommit` and `discard_contents`;
#   what a system may lack: `use_huge_pages`, `avoid_huge_pages`, `can_move?`, `move`
# - threads: `Mutex` (valid if zeroed), `wait` and `wake`, `yield`, `spawn_helper`
# - the process: `address_space_limit`, `mapped_bytes`, `resident_bytes`,
#   `physical_memory`, `available_cpus`, `cpu_quota`, `monotonic_ns`
# - the end: `write_error`, `exit`, `abort`
#
# `Threads` gets the parts of `threads/`: where a thread's state lives
# (`local_*.cr`), how threads are created (`create_*.cr`) and stopped
# (`suspend_*.cr`). `Roots` gets those of `roots/`: static data.
#
# While the world is stopped, nothing here may take a lock that a stopped thread
# can hold: those of `malloc`, `stdio`, the loader and (Darwin) the list of
# threads. New code has to use what it needs once before, or system calls only.

module GC::Immix
  module OS
    # Whether free memory has to be committed again before it is used. Only on
    # Windows, where committed memory counts against a limit of the system even if
    # it isn't resident. With `-Dgc_decommit`, Linux does the same (for tests):
    # memory that is used without `recommit` then crashes the program.
    DECOMMITS = {{ flag?(:win32) || flag?(:gc_decommit) }}

    {% unless flag?(:win32) || flag?(:gc_decommit) %}
      # Returns free memory to the OS, like `discard`: it reads as zero afterwards.
      # If `DECOMMITS`, it also needs a `recommit` first, all of it or in parts.
      # The range must consist of whole system pages in that case.
      @[AlwaysInline]
      def self.decommit(ptr : UInt8*, size : UInt64) : Bool
        discard(ptr, size)
      end

      # Makes memory accessible that may have been decommitted. What wasn't keeps
      # its contents. False if the system has no memory left.
      @[AlwaysInline]
      def self.recommit(ptr : UInt8*, size : UInt64) : Bool
        true
      end

      # Returns memory whose contents nobody needs to the OS. It stays accessible,
      # but may hold anything afterwards.
      @[AlwaysInline]
      def self.discard_contents(ptr : UInt8*, size : UInt64) : Nil
        discard(ptr, size)
      end
    {% end %}

    @@page_size = uninitialized UInt64

    # The size of the system's pages: 4 KiB, or 16 or 64 KiB on some aarch64
    # systems. Every mapping starts at a multiple of it.
    def self.page_size : UInt64
      size = @@page_size
      size = @@page_size = query_page_size if size == 0
      size
    end

    # Cumulative bytes successfully committed through `OS.commit`. This includes
    # space data/side metadata and Region-backed collector stacks. Reservations,
    # relocations (including the MAP_FIXED fallback), discards, and direct
    # `OS.map` metadata (AddressTable and FreeTrace) are not counted.
    #
    # Keep the atomic counter on its own cache line so commits don't invalidate
    # neighboring collector globals. The 256-byte array leaves room both to
    # align the counter and for a full 128-byte counter/padding area.
    @@obtained_from_os = uninitialized StaticArray(UInt64, 32)

    private def self.obtained_from_os_counter : UInt64*
      Pointer(UInt64).new(Immix.align_up(pointerof(@@obtained_from_os).address, 128_u64))
    end

    def self.obtained_from_os_bytes : UInt64
      Atomics.load_relaxed(obtained_from_os_counter)
    end

    # Whether *size* bytes of address space can be reserved now.
    def self.reservable?(size : UInt64) : Bool
      ptr = reserve(size)
      return false if ptr.null?
      release(ptr, size)
      true
    end

    # Reserves *size* bytes for the heap. Left alone, some systems put it right after
    # the executable, at a few GiB, where the scan would take many a number for a
    # pointer: any that uses little more than 32 bits, or two small ones side by
    # side. So ask for 16 to 32 TiB there, which nothing else uses.
    def self.reserve_heap(size : UInt64) : UInt8*
      {% if flag?(:darwin) || flag?(:freebsd) || flag?(:dragonfly) || flag?(:win32) %}
        # (a different place in every process)
        seed = monotonic_ns ^ pointerof(size).address
        4.times do
          seed = seed &* 0x9E3779B97F4A7C15_u64 &+ 1
          address = (1_u64 << 44) &+ Immix.align_down(seed >> 20, HUGE_PAGE_SIZE.to_u64)
          ptr = reserve(size, address)
          return ptr if !ptr.null? && ptr.address >= 1_u64 << 44
          release(ptr, size) unless ptr.null?
        end
      {% end %}
      reserve(size)
    end

    # Exchanges the contents of [*a*, *a* + *size*) and [*b*, *b* + *size*) via
    # *scratch* (must be reserved for the purpose), which reads as zero after.
    def self.swap(a : UInt8*, b : UInt8*, scratch : UInt8*, size : UInt64) : Nil
      move(b, scratch, size)
      move(a, b, size)
      move(scratch, a, size)
    end

    # Maps *size* bytes of zeroed, committed memory outside the heap.
    def self.map(size : UInt64) : UInt8*
      ptr = try_map(size)
      Debug.fatal("cannot map %zu bytes", size) if ptr.null?
      ptr
    end

    # The whole system pages in the range, as start and end (none if they are equal
    # or reversed). Discarding has to round inward: systems reject a start inside a
    # page, but round the length up, which would zero what follows the range.
    @[AlwaysInline]
    def self.whole_pages(ptr : UInt8*, size : UInt64) : {UInt64, UInt64}
      {Immix.align_up(ptr.address, page_size), Immix.align_down(ptr.address &+ size, page_size)}
    end

    # Zeroes what of the range is outside the whole pages from *start* to *stop*.
    private def self.clear_edges(ptr : UInt8*, size : UInt64, start : UInt64, stop : UInt64) : Nil
      head = start &- ptr.address
      tail = ptr.address &+ size &- stop
      LibGCImmix.memset(ptr, 0, head) if head > 0
      LibGCImmix.memset(Pointer(Void).new(stop), 0, tail) if tail > 0
    end
  end

  # A contiguous reservation of address space that is committed on demand,
  # growing from its start.
  struct Region
    getter base : UInt8*
    getter reserved : UInt64
    getter committed : UInt64

    def initialize
      @base = Pointer(UInt8).null
      @reserved = 0_u64
      @committed = 0_u64
    end

    # Reserves *size* bytes aligned to *align* (a power of two).
    # *heap*: see `OS.reserve_heap`.
    def reserve(size : UInt64, align : UInt64 = PAGE_SIZE.to_u64, heap : Bool = false) : Bool
      size = Immix.align_up(size, PAGE_SIZE.to_u64)
      raw = heap ? OS.reserve_heap(size + align) : OS.reserve(size + align)
      return false if raw.null?
      @base = Pointer(UInt8).new(Immix.align_up(raw.address, align))
      @reserved = size
      @committed = 0_u64
      true
    end

    @[AlwaysInline]
    def commit(size : UInt64) : Bool
      size <= @committed || grow(size)
    end

    private def grow(size : UInt64) : Bool
      return false if size > @reserved
      target = Math.min(Immix.align_up(size, COMMIT_CHUNK.to_u64), @reserved)
      return false unless OS.commit(@base + @committed, target - @committed)
      @committed = target
      true
    end

    def to_unsafe : UInt8*
      @base
    end
  end

  @[AlwaysInline]
  def self.align_up(value : UInt64, align : UInt64) : UInt64
    (value &+ align &- 1) & ~(align &- 1)
  end

  @[AlwaysInline]
  def self.align_down(value : UInt64, align : UInt64) : UInt64
    value & ~(align &- 1)
  end
end

{% if flag?(:win32) %}
  require "./os/windows"
{% elsif flag?(:unix) %}
  require "./os/unix"
  {% if flag?(:linux) %}
    require "./os/linux"
  {% elsif flag?(:darwin) %}
    require "./os/darwin"
  {% elsif flag?(:freebsd) || flag?(:netbsd) || flag?(:openbsd) || flag?(:dragonfly) %}
    require "./os/bsd"
  {% else %}
    {% raise "gc: unsupported system (supported: Linux, macOS, FreeBSD, NetBSD, OpenBSD, DragonFly, Windows)" %}
  {% end %}
{% else %}
  {% raise "gc: unsupported system (supported: Linux, macOS, FreeBSD, NetBSD, OpenBSD, DragonFly, Windows)" %}
{% end %}
