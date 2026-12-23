module GC::Immix
  # Must match `shard.yml` (checked by a spec). Not read from there at compile
  # time, so that `src` also works without the rest of the shard.
  VERSION = "0.1.0"

  WORD_SIZE = 8

  # Every object is aligned to, and a multiple of, a granule.
  GRANULE_SHIFT = 4
  GRANULE_SIZE  = 1 << GRANULE_SHIFT

  # Immix blocks: the unit of allocation from the global pool.
  BLOCK_SHIFT            = 15
  BLOCK_SIZE             = 1 << BLOCK_SHIFT
  GRANULES_PER_BLOCK     = BLOCK_SIZE // GRANULE_SIZE
  BITMAP_WORDS_PER_BLOCK = GRANULES_PER_BLOCK // 64

  # Shift and mask to convert between granule indices and block indices.
  BLOCK_GRANULE_SHIFT = BLOCK_SHIFT - GRANULE_SHIFT
  BLOCK_GRANULE_MASK  = GRANULES_PER_BLOCK - 1

  # Unlike classic Immix, reclamation is at granule granularity (the object
  # bitmaps give exact extents); holes smaller than this many granules are
  # skipped.
  MIN_HOLE_GRANULES = 2

  # Blocks with fewer free granules in holes than this after a sweep aren't
  # recycled.
  MIN_RECYCLE_GRANULES = 256

  # Free blocks (and free LOS runs) are returned to the OS after staying free
  # for this many collections at least `DISCARD_INTERVAL` apart; counting every
  # collection made programs give back memory they needed again right away.
  DISCARD_AGE      =               2
  DISCARD_INTERVAL = 500_000_000_u64 # ns

  # Objects with finalizers may own memory outside the heap. Whenever this many
  # were registered, a collection is due if the process has grown by the given
  # percentage of the allocation budget (and at least the given size) beyond
  # what was allocated on the heap.
  NATIVE_CHECK_FINALIZERS = 256_u64
  NATIVE_GROWTH           =  25_u64
  MIN_NATIVE_GROWTH       = 16_u64 << 20

  # Recyclable blocks with at least this many granules in holes return the pages
  # in them to the OS too. Fuller ones aren't worth splitting a huge page.
  DISCARD_HOLE_GRANULES = GRANULES_PER_BLOCK // 2

  # How far past a to-be-cleared allocation the allocator zeroes its hole
  # (zeroing ahead in chunks is as cheap as zeroing whole holes).
  ZERO_AHEAD = 4096_u64

  CACHE_LINE_SIZE = 64

  # Separates state that slow paths write from state that every thread's fast
  # path reads, or each refill would cost all threads a cache miss. A field of
  # this type goes before and after the written ones, as nothing aligns class
  # variables, or orders them.
  alias CachePadding = StaticArray(UInt64, 8)

  # Objects larger than this that don't fit the current hole go to the
  # overflow allocator instead of skipping the hole.
  MEDIUM_OBJECT_SIZE = 128

  # Recyclable blocks are classified by their largest hole, so the allocation
  # slow path only takes a block with a hole that fits the request (class 0:
  # at least `MEDIUM_OBJECT_SIZE`, 1: half that, 2: at least
  # `MIN_HOLE_GRANULES`); small requests prefer the tightest class.
  HOLE_CLASSES = 3

  # Objects up to this size live in the Immix space, larger ones in the LOS.
  MAX_SMALL_OBJECT_SIZE = 8192

  # Large and huge atomic objects count this many times less than small ones for
  # the budget between collections (see `GC_ATOMIC_WEIGHT`).
  LARGE_ATOMIC_DIVISOR = 2

  # Explicitly freed objects and rests of holes of up to this many granules
  # (512 B) go to their thread's free list for their size and kind (see
  # `Heap.free` and `Heap.keep_rest`).
  FREE_LIST_CLASSES = 32
  FREE_LIST_SLOTS   = 64 # FREE_LIST_CLASSES * 2: pointerful, then atomic

  # What each thread that allocates adds to the minimum allocation volume between
  # collections, after the first (see `Heap.collect`).
  THREAD_HEAP_SIZE = 1_u64 << 20

  # Bits of `Heap`'s filter of the objects that have a finalizer or contain a
  # weak link, which `Heap.free` leaves to its locked path.
  FREE_FILTER_BITS        = 16384
  FREE_FILTER_INDEX_SHIFT =    14 # log2(FREE_FILTER_BITS)
  FREE_FILTER_WORDS       = FREE_FILTER_BITS // 64

  # The hole size (in granules) blocks of *hole_class* are guaranteed to have.
  # A method, not a tuple constant: those initialize lazily, which allocates.
  @[AlwaysInline]
  def self.hole_class_granules(hole_class) : UInt32
    case hole_class
    when 0 then (MEDIUM_OBJECT_SIZE // GRANULE_SIZE).to_u32
    when 1 then (MEDIUM_OBJECT_SIZE // GRANULE_SIZE // 2).to_u32
    else        MIN_HOLE_GRANULES.to_u32
    end
  end

  # Objects of at least this size live in the huge object space, each in its
  # own slot of reserved address space (see `HugeSpace`).
  HUGE_OBJECT_SIZE = 2 << 20

  MIN_HUGE_SPACE_SIZE = 1_u64 << 30

  # Address-space alignment and minimum size for the Immix and LOS spaces.
  # The Immix space alignment keeps the huge space aligned too.
  SPACE_ALIGNMENT = 8_u64 << 20
  MIN_SPACE_SIZE  = 64_u64 << 20

  # Huge space slots are aligned to their size; the space itself is aligned
  # to this.
  HUGE_SPACE_ALIGNMENT = 1_u64 << 30

  # Largest 8 MiB-aligned size whose Immix block and LOS page indices fit in
  # UInt32. The LOS is stricter: 2048 pages per alignment unit, so this is
  # (UInt32::MAX - 2047) pages, or 16 TiB - 8 MiB.
  MAX_SPACE_SIZE = 0x00000fffff800000_u64

  # A huge object's slot is at least this many times its size (rounded up
  # to a power of two): it grows in place up to there.
  HUGE_SLACK = 4

  MAX_MARKERS = 32

  # Upper bound for the default marker count: more markers help little on
  # large heaps and contend for mark-bitmap cache lines on small, dense ones.
  DEFAULT_MAX_MARKERS = 8

  # Unless `GC_MARKERS` asks for a number, a parallel collection uses one marker
  # per this much live memory, but at least `MIN_PARALLEL_MARKERS`. On small
  # heaps, more markers wait for each other's cache lines, and leave the heap in
  # the caches of cores the program doesn't run on.
  LIVE_PER_MARKER      = 8_u64 << 20
  MIN_PARALLEL_MARKERS = 4_u64

  # The unit of the large object space. The system's pages may be bigger, see
  # `OS.page_size`.
  PAGE_SHIFT = 12
  PAGE_SIZE  = 1 << PAGE_SHIFT

  # Size of a transparent huge page (x86_64 and aarch64 with 4 KiB pages).
  HUGE_PAGE_SIZE = 2 << 20

  # Huge pages are only requested past this offset of each space (and past the
  # first huge page of the Immix bitmaps): small heaps barely miss the TLB and
  # would otherwise grow by a whole huge page per region.
  HUGE_PAGE_START = 8 << 20

  # Commit granularity: a huge page, so committed ranges fill whole huge pages
  # (the kernel only backs fully mapped, aligned 2 MiB ranges with them).
  COMMIT_CHUNK = HUGE_PAGE_SIZE

  BLOCK_GROWTH = COMMIT_CHUNK // BLOCK_SIZE

  BLOCKS_PER_HUGE_PAGE = HUGE_PAGE_SIZE // BLOCK_SIZE

  {% unless flag?(:bits64) %}
    {% raise "gc: only 64-bit targets are supported for now" %}
  {% end %}

  # If a collection scanned this much, twice `GC_HEAP_GROWTH` percent of it may
  # be allocated until the next one (see `Heap.allocation_budget`): more in
  # smaller heaps, down to `GC_HEAP_GROWTH` percent in big ones.
  SMALL_HEAP_BUDGET = 36 << 20

  # Runtime configuration, read from the environment at startup. Sizes accept
  # a `k`, `m` or `g` suffix.
  # - `GC_INITIAL_HEAP_SIZE`: minimum allocation volume between collections.
  # - `GC_MAXIMUM_HEAP_SIZE`: hard limit of committed heap memory.
  # - `GC_HEAP_GROWTH`: allocation volume between collections, as a percentage
  #   of the bytes the last collection scanned, plus a share for small heaps
  #   (see `Heap.allocation_budget`): live objects and stacks. Atomic live
  #   bytes count `GC_ATOMIC_WEIGHT` percent (marking never scans them), those
  #   above 8 KiB half as much.
  # - `GC_SPACE_SIZE`: address space reserved for each of the Immix space and
  #   the large object space, which caps small and large objects. Default:
  #   the physical memory, at least 32 GiB, less under `ulimit -v`.
  # - `GC_HUGE_SPACE_SIZE`: address space reserved for huge objects. Default:
  #   4 TiB, less or none under `ulimit -v` (see `Layout`). Explicit sizes are
  #   used as they are; startup fails if they can't be reserved.
  # - `GC_MARKERS`: threads marking in parallel, the collecting thread
  #   included; 1 disables parallel marking. Default: by the CPUs available and
  #   the live size (see `LIVE_PER_MARKER`).
  # - `GC_PARALLEL_MARK_MIN`: mark in parallel only if the previous collection
  #   found at least this many live bytes (waking helpers costs more below).
  # - `GC_HUGE_PAGES`: 1 asks for transparent huge pages (`MADV_HUGEPAGE`, for
  #   `madvise`-mode THP), 0 doesn't.
  # - `GC_STRESS`: collect every N allocation slow paths (debugging aid).
  # - `GC_DEBUG_STATS`: print statistics after each collection.
  # - `GC_FREE_MODE` (measurement): 0 lock only, 1 adds the LIFO path, 2 the
  #   free lists.
  # - `GC_LAZY_ROOTS` (measurement): 0 scans every root range eagerly, 1 pushes
  #   suspended fibers' stacks onto the mark stack when several markers take
  #   part, 2 also other threads' stacks and TLS, 3 scans pushed ranges with a
  #   direct scanner (see `Heap.scan_root_words`).
  # - `GC_DEBUG_NO_FREE`: ignore explicit frees.
  # - `GC_DEBUG_VERIFY`: after marking, check that marked objects only
  #   reference marked objects (`-Dgc_debug` builds only).
  struct Options
    property initial_heap_size : UInt64
    property maximum_heap_size : UInt64
    property heap_growth : UInt64
    property atomic_weight : UInt64
    property space_size : UInt64
    property huge_space_size : UInt64
    property stress : UInt64
    property markers : UInt64
    property parallel_mark_min : UInt64
    property? huge_pages : Bool
    property print_stats : Bool
    property? no_free : Bool
    property free_mode : UInt64
    property lazy_roots : UInt64
    property? verify_marking : Bool

    def initialize
      @initial_heap_size = 2_u64 << 20
      @maximum_heap_size = 0_u64
      @heap_growth = 50_u64
      @atomic_weight = 50_u64
      @space_size = 0_u64 # derived, see `Layout`
      @huge_space_size = 0_u64
      @stress = 0_u64
      @markers = 0_u64
      @parallel_mark_min = 1_u64 << 20
      @huge_pages = true
      @print_stats = false
      @no_free = false
      @free_mode = 2_u64
      @lazy_roots = 3_u64
      @verify_marking = false
    end

    def load_from_env : Nil
      initialize
      @initial_heap_size = Options.env_size("GC_INITIAL_HEAP_SIZE", @initial_heap_size)
      @maximum_heap_size = Options.env_size("GC_MAXIMUM_HEAP_SIZE", @maximum_heap_size)
      @heap_growth = Options.env_size("GC_HEAP_GROWTH", @heap_growth)
      @atomic_weight = Math.min(Options.env_size("GC_ATOMIC_WEIGHT", @atomic_weight), 100_u64)
      space_set = Options.env_set?("GC_SPACE_SIZE")
      huge_set = Options.env_set?("GC_HUGE_SPACE_SIZE")
      @space_size = Options.env_size("GC_SPACE_SIZE", @space_size)
      @huge_space_size = Options.env_size("GC_HUGE_SPACE_SIZE", @huge_space_size)
      @stress = Options.env_size("GC_STRESS", @stress)
      @markers = Options.env_size("GC_MARKERS", @markers)
      @parallel_mark_min = Options.env_size("GC_PARALLEL_MARK_MIN", @parallel_mark_min)
      @huge_pages = Options.env_size("GC_HUGE_PAGES", 1_u64) != 0
      @print_stats = !LibC.getenv("GC_DEBUG_STATS").null?
      @no_free = !LibC.getenv("GC_DEBUG_NO_FREE").null?
      @free_mode = Math.min(Options.env_size("GC_FREE_MODE", @free_mode), 2_u64)
      @lazy_roots = Math.min(Options.env_size("GC_LAZY_ROOTS", @lazy_roots), 3_u64)
      @verify_marking = !LibC.getenv("GC_DEBUG_VERIFY").null?

      # Check before aligning: align_up wraps at UInt64::MAX, and rounding an
      # oversized value up must not wrap it back into the accepted range.
      if @space_size > MAX_SPACE_SIZE
        Debug.fatal("GC_SPACE_SIZE too large: %llu bytes (maximum %llu)", @space_size, MAX_SPACE_SIZE)
      end
      if @huge_space_size > UInt64::MAX - HUGE_SPACE_ALIGNMENT + 1
        Debug.fatal("GC_HUGE_SPACE_SIZE too large: %llu bytes", @huge_space_size)
      end

      if space_set
        @space_size = Math.max(Immix.align_up(@space_size, SPACE_ALIGNMENT), MIN_SPACE_SIZE)
      end
      if huge_set
        @huge_space_size = Immix.align_up(Math.max(@huge_space_size, MIN_HUGE_SPACE_SIZE.to_u64), HUGE_SPACE_ALIGNMENT)
      end
    end

    # Whether *name* holds a size `env_size` accepts.
    def self.env_set?(name : String) : Bool
      env_size(name, 0_u64) == env_size(name, 1_u64)
    end

    # Parses an unsigned size with an optional `k`/`m`/`g` suffix without
    # allocating; returns *default* if unset, malformed, or overflowing.
    def self.env_size(name : String, default : UInt64) : UInt64
      str = LibC.getenv(name)
      return default if str.null?

      value = 0_u64
      digits = 0
      while (c = str.value) >= '0'.ord && c <= '9'.ord
        digit = (c - '0'.ord).to_u64
        return default if value > (UInt64::MAX - digit) // 10
        value = value * 10 + digit
        digits += 1
        str += 1
      end
      return default if digits == 0

      case str.value
      when 'k'.ord, 'K'.ord
        return default if value > UInt64::MAX >> 10
        value <<= 10
        str += 1
      when 'm'.ord, 'M'.ord
        return default if value > UInt64::MAX >> 20
        value <<= 20
        str += 1
      when 'g'.ord, 'G'.ord
        return default if value > UInt64::MAX >> 30
        value <<= 30
        str += 1
      end
      str.value == 0 ? value : default
    end
  end
end
