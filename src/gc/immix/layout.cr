module GC::Immix
  # The sizes of the collector's reservations. Without an address space limit
  # they are generous, as reserved memory costs nothing. With one (`RLIMIT_AS`,
  # `ulimit -v`) every mapping counts against it, used or not, so they are
  # scaled to what is left after a share for the program itself: thread and
  # fiber stacks, shared libraries, `malloc`.
  struct Layout
    DEFAULT_SPACE_SIZE      = 32_u64 << 30
    DEFAULT_HUGE_SPACE_SIZE = 4_u64 << 40

    # Mark stacks hold what overflows them (see `Heap.recover_mark_overflow`),
    # so their size only bounds how often that happens.
    MAX_STACK_SIZE = 4_u64 << 30
    MIN_STACK_SIZE = 2_u64 << 20 # `COMMIT_CHUNK` (literal: see `HugeSpace::MIN_CAPACITY`)
    # Fraction of the budget for all mark stacks together.
    STACK_FRACTION = 16_u64

    # The program keeps a quarter of the free address space, at most
    # `MAX_PROGRAM_ROOM`, but at least `MIN_PROGRAM_ROOM` where that is no more
    # than five eighths: the fiber stacks and `malloc` arenas of a small
    # multithreaded program take several hundred MiB.
    MIN_PROGRAM_ROOM = 1_u64 << 30
    MAX_PROGRAM_ROOM = 16_u64 << 30

    # Under a limit, one marker (a thread with its stack) per this much free
    # address space, unless `GC_MARKERS` asks for more.
    SPACE_PER_MARKER = 256_u64 << 20

    MIN_DERIVED_SPACE_SIZE = 16_u64 << 20
    # A huge space smaller than this holds little (slots are `HUGE_SLACK`
    # times the object); the large object space takes the huge objects then.
    MIN_DERIVED_HUGE_SPACE_SIZE = 4_u64 << 30

    # Alignment slack and the small fixed reservations.
    FIXED_OVERHEAD = 32_u64 << 20

    ROOTS_STACK_SIZE = 1_u64 << 20

    getter space_size : UInt64 # the Immix space and the LOS, each
    getter huge_size : UInt64  # 0: no huge space, the LOS holds huge objects
    getter stack_size : UInt64 # each mark stack, and the markers' pool
    getter markers : UInt64

    def initialize(@space_size : UInt64, @huge_size : UInt64, @stack_size : UInt64,
                   @markers : UInt64, @space_set : Bool = false, @huge_set : Bool = false)
    end

    # *space* and *huge* are the explicit sizes, or 0 to derive them.
    # *markers* is the wanted count (the default one unless *markers_set*),
    # *available* the unused address space under the limit (`UInt64::MAX`
    # without one), *physical* the physical memory.
    def self.plan(space : UInt64, huge : UInt64, markers : UInt64, markers_set : Bool,
                  available : UInt64, physical : UInt64) : Layout
      space_set = space != 0
      huge_set = huge != 0
      # large machines shouldn't cap small and large objects at 32 GiB
      default_space = Immix.align_up(Math.min(physical, MAX_SPACE_SIZE), SPACE_ALIGNMENT)
      default_space = Math.max(default_space, DEFAULT_SPACE_SIZE)

      if available == UInt64::MAX
        return Layout.new(space_set ? space : default_space, huge_set ? huge : DEFAULT_HUGE_SPACE_SIZE,
          MAX_STACK_SIZE, markers, space_set, huge_set)
      end

      room = Math.max(available.unsafe_div(4), Math.min(MIN_PROGRAM_ROOM, available.unsafe_div(8) &* 5))
      budget = available &- Math.min(room, MAX_PROGRAM_ROOM)
      markers = Math.max(Math.min(markers, available.unsafe_div(SPACE_PER_MARKER)), 1_u64) unless markers_set

      stacks = markers &+ 1 # one per marker and the pool
      stack = Math.min(budget.unsafe_div(STACK_FRACTION).unsafe_div(stacks), MAX_STACK_SIZE)
      stack = Math.max(Immix.align_down(stack, MIN_STACK_SIZE), MIN_STACK_SIZE)

      # what is left for the spaces, less their side metadata (under 1/32)
      heap = saturating_sub(budget, stack &* stacks &+ FIXED_OVERHEAD &+ Threads::CAPTURE_SIZE).unsafe_div(33) &* 32

      unless space_set
        space = saturating_sub(heap, huge).unsafe_div(2)
        space = Immix.align_down(Math.min(space, default_space), SPACE_ALIGNMENT)
        space = Math.max(space, MIN_DERIVED_SPACE_SIZE)
      end
      unless huge_set
        left = saturating_sub(heap, saturating_add(space, space))
        huge = left < MIN_DERIVED_HUGE_SPACE_SIZE ? 0_u64 : Immix.align_down(Math.min(left, DEFAULT_HUGE_SPACE_SIZE), HUGE_SPACE_ALIGNMENT)
      end
      Layout.new(space, huge, stack, markers, space_set, huge_set)
    end

    # Halves what was derived, after a reservation failed (a small virtual
    # address space, a limit we couldn't see); false if nothing is left to
    # shrink. The huge space goes first, down to the size of the others.
    def shrink : Bool
      if !@huge_set && @huge_size > @space_size && @huge_size > HUGE_SPACE_ALIGNMENT
        @huge_size = Immix.align_down(@huge_size.unsafe_div(2), HUGE_SPACE_ALIGNMENT)
        return true
      end
      shrunk = false
      if !@huge_set && @huge_size > 0
        @huge_size = Immix.align_down(@huge_size.unsafe_div(2), HUGE_SPACE_ALIGNMENT)
        shrunk = true
      end
      if !@space_set && @space_size > MIN_DERIVED_SPACE_SIZE
        @space_size = Math.max(Immix.align_down(@space_size.unsafe_div(2), SPACE_ALIGNMENT), MIN_DERIVED_SPACE_SIZE)
        shrunk = true
      end
      if @stack_size > MIN_STACK_SIZE
        @stack_size = Math.max(Immix.align_down(@stack_size.unsafe_div(2), MIN_STACK_SIZE), MIN_STACK_SIZE)
        shrunk = true
      end
      shrunk
    end

    # The bytes of the heap reservation, without the alignment slack.
    def heap_size : UInt64
      Layout.saturating_add(Layout.saturating_add(@space_size, @space_size), @huge_size)
    end

    # All the address space the collector reserves at startup.
    def reservation_bytes : UInt64
      blocks = @space_size >> BLOCK_SHIFT
      pages = @space_size >> PAGE_SHIFT
      metadata = blocks &* (sizeof(BlockInfo) &+ ImmixSpace::BITMAP_BYTES_PER_BLOCK) &+
                 pages &* sizeof(PageEntry) &+ HugeSpace.metadata_bytes(@huge_size)
      fixed = HugeSpace::MIN_CAPACITY &+ HUGE_PAGE_SIZE &+ ROOTS_STACK_SIZE &+ Threads::CAPTURE_SIZE
      stacks = @stack_size &* (@markers &+ 1)
      # each region's alignment and rounding to whole pages: the stacks, six
      # others, and the heap itself
      fixed &+= (@markers &+ 8) &* 2 &* OS.page_size
      Layout.saturating_add(heap_size, metadata &+ fixed &+ stacks)
    end

    def self.saturating_add(a : UInt64, b : UInt64) : UInt64
      a > UInt64::MAX &- b ? UInt64::MAX : a &+ b
    end

    def self.saturating_sub(a : UInt64, b : UInt64) : UInt64
      a > b ? a &- b : 0_u64
    end
  end
end
