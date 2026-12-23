module GC::Immix
  record ScanRange, start : UInt8*, stop : UInt8*

  struct Statistics
    # (each block taken changes the counters)
    @padding : CachePadding
    property collections : UInt64
    property total_allocated : UInt64
    property allocated_since_gc : UInt64
    property live_bytes : UInt64
    property freed_explicitly : UInt64
    property last_pause_ns : UInt64
    property total_pause_ns : UInt64
    property max_pause_ns : UInt64
    # Blocks taken by allocators since the last collection.
    property recycled_blocks : UInt64
    property fresh_blocks : UInt64
    # Explicit frees by path (see `Heap.free`; most old copies of `realloc`
    # included): cursor moved back, free list, locked; and allocations served
    # by the free lists. Counts and bytes.
    property lifo_frees : UInt64
    property lifo_freed : UInt64
    property list_frees : UInt64
    property list_freed : UInt64
    property locked_frees : UInt64
    property locked_freed : UInt64
    property list_reuses : UInt64
    property list_reused : UInt64
    # Small objects that `realloc` moved (it frees the old copy).
    property realloc_moves : UInt64
    # Stacks and TLS of fibers and stopped threads and other ranges that are
    # pushed as roots (or scanned at once, if only one marker takes part):
    # bytes in the last collection and in total.
    property pushed_bytes : UInt64
    property total_pushed_bytes : UInt64
    property total_mark_ns : UInt64
    # Times marking recovered from a full mark stack.
    property mark_overflows : UInt64
    # Objects visited to order the finalizers of cycles (see
    # `Finalization.select_cycle_roots`).
    property cycle_visits : UInt64
    @padding_after : CachePadding

    def initialize
      @padding = @padding_after = CachePadding.new(0_u64)
      @collections = @total_allocated = @allocated_since_gc = @live_bytes = 0_u64
      @freed_explicitly = @last_pause_ns = @total_pause_ns = @max_pause_ns = 0_u64
      @recycled_blocks = @fresh_blocks = 0_u64
      @lifo_frees = @lifo_freed = @list_frees = @list_freed = @locked_frees = @locked_freed = 0_u64
      @list_reuses = @list_reused = @realloc_moves = 0_u64
      @pushed_bytes = @total_pushed_bytes = @total_mark_ns = @mark_overflows = @cycle_visits = 0_u64
    end
  end

  # One address space reservation holding the Immix space and the large object
  # space side by side, plus the (stop-the-world, non-moving, conservative)
  # collector. State lives in zero-initialized class variables (see `Atomics`);
  # fast paths are thread-local, all else is serialized by `Threads.lock`.
  module Heap
    @@initialized = uninitialized Bool
    @@collecting = uninitialized Bool
    @@disabled = uninitialized Int32
    @@options = uninitialized Options
    @@stats = uninitialized Statistics
    class_getter stats
    @@space = uninitialized ImmixSpace
    @@los = uninitialized LargeObjectSpace
    @@huge = uninitialized HugeSpace
    @@heap_start = uninitialized UInt64
    @@heap_size = uninitialized UInt64
    @@los_offset = uninitialized UInt64
    @@huge_offset = uninitialized UInt64
    @@trigger = uninitialized UInt64
    @@last_aging = uninitialized UInt64
    # Whether the next collection was asked for explicitly, and when one of those
    # last returned all free memory.
    @@release = uninitialized Bool
    @@last_release = uninitialized UInt64
    # Finalizers registered since the last look at the process' size (see
    # `native_growth?`), and that size after the last collection.
    @@new_finalizers = uninitialized UInt64
    @@resident_after = uninitialized UInt64
    @@slow_paths = uninitialized UInt64
    @@collect_hook = uninitialized Proc(Nil)

    def self.huge_pages? : Bool
      @@options.huge_pages?
    end

    # Initializes the heap; called by the first allocation, lock must be held.
    def self.init : Nil
      return if @@initialized
      @@options.load_from_env
      @@stats = Statistics.new
      LibGCImmix.atexit(-> { Heap.print_summary }) if @@options.print_stats

      limit = OS.address_space_limit
      available = limit == UInt64::MAX ? limit : Layout.saturating_sub(limit, OS.mapped_bytes)
      markers = Markers.default_count(@@options.markers)
      layout = Layout.plan(@@options.space_size, @@options.huge_space_size, markers,
        @@options.markers != 0, available, OS.physical_memory)
      until OS.reservable?(layout.reservation_bytes)
        reservation_failed(layout, limit) unless layout.shrink
      end

      space_size = layout.space_size
      huge_size = layout.huge_size
      reservation = Region.new
      reservation_failed(layout, limit) unless reservation.reserve(layout.heap_size, HugeSpace::MIN_CAPACITY)
      if @@options.huge_pages?
        OS.use_huge_pages(reservation.base + HUGE_PAGE_START, space_size &- HUGE_PAGE_START)
      end
      @@heap_start = reservation.base.address
      @@heap_size = layout.heap_size
      @@los_offset = space_size
      @@huge_offset = space_size &* 2

      unless @@space.setup(reservation.base, space_size, @@options.huge_pages?) &&
             @@los.setup(reservation.base + space_size, space_size, @@options.huge_pages?) &&
             (huge_size == 0 || @@huge.setup(reservation.base + space_size &* 2, huge_size, @@options.huge_pages?)) &&
             Markers.setup(layout.markers, layout.stack_size) &&
             Roots.setup &&
             Finalization.setup
        reservation_failed(layout, limit)
      end
      if @@options.print_stats
        LibC.dprintf(2, "GC layout: Immix and LOS %llu MiB each, huge %llu MiB, %llu markers, mark stacks %llu KiB\n",
          space_size >> 20, huge_size >> 20, layout.markers, layout.stack_size >> 10)
      end

      @@trigger = @@options.initial_heap_size
      Threads.install_signal_handlers
      Threads.install_fork_handlers
      @@initialized = true
    end

    private def self.reservation_failed(layout : Layout, limit : UInt64) : NoReturn
      Debug.fatal("cannot reserve %llu bytes of address space (Immix and large object spaces %llu each, huge object space %llu, address space limit %llu, 0 = none); lower GC_SPACE_SIZE or GC_HUGE_SPACE_SIZE, or raise `ulimit -v`",
        layout.reservation_bytes, layout.space_size, layout.huge_size, limit == UInt64::MAX ? 0_u64 : limit)
    end

    # Sets the procedure that performs a full collection; it must call
    # `collect` with the roots that only the runtime knows about.
    def self.collect_hook=(hook : Proc(Nil)) : Nil
      @@collect_hook = hook
    end

    # Undoes one `disable`; false if collections weren't disabled. Callable
    # from any thread without the lock, so the counter is updated atomically
    # and the check-and-decrement is one CAS.
    def self.enable : Bool
      ptr = pointerof(@@disabled)
      count = Atomics.load(ptr)
      while count > 0
        return true if Atomics.cas(ptr, count, count &- 1)
        count = Atomics.load(ptr)
      end
      false
    end

    # No collection runs or starts after this returns: the lock makes it wait
    # for one that another thread has already started.
    def self.disable : Nil
      Threads.lock
      Atomics.add(pointerof(@@disabled), 1)
      Threads.unlock
    end

    def self.disabled? : Bool
      Atomics.load(pointerof(@@disabled)) > 0
    end

    def self.maximum_heap_size=(size : UInt64) : Nil
      @@options.maximum_heap_size = size
    end

    @[AlwaysInline]
    def self.malloc(size : LibC::SizeT) : Void*
      allocate(size.to_u64!, atomic: false, clear: true)
    end

    @[AlwaysInline]
    def self.malloc_uninitialized(size : LibC::SizeT) : Void*
      allocate(size.to_u64!, atomic: false, clear: false)
    end

    @[AlwaysInline]
    def self.malloc_atomic(size : LibC::SizeT) : Void*
      allocate(size.to_u64!, atomic: true, clear: false)
    end

    @[AlwaysInline]
    def self.malloc_atomic_zeroed(size : LibC::SizeT) : Void*
      allocate(size.to_u64!, atomic: true, clear: true)
    end

    # Rounds an allocation size without allowing `Immix.align_up` to wrap.
    # Allocation sizes are never allowed to become zero after rounding: the
    # allocators use zero as a failure sentinel and a zero granule count would
    # underflow the free-list index. Fail through the same NoReturn OOM path as
    # huge allocations, so internal realloc callers never receive a null move
    # destination that they would have to check.
    @[AlwaysInline]
    private def self.checked_align_up(size : UInt64, alignment : UInt64) : UInt64
      out_of_memory(size) if size > UInt64::MAX &- (alignment &- 1)
      Immix.align_up(size, alignment)
    end

    # Allocates *size* bytes; atomic memory is never scanned, *clear* zeroes.
    #
    # The fast path is a bump allocation in the thread's current hole. All else is
    # tail calls, so it needs no stack frame (check the generated code after
    # changes). The thread must not be suspended between taking the memory and
    # recording the object (see `Threads.on_suspend_signal`). A thread that isn't
    # registered has no hole (`Threads.unlink` resets the allocators) and gets to
    # `allocate_locked`, which registers it.
    @[AlwaysInline]
    def self.allocate(size : UInt64, atomic : Bool, clear : Bool) : Void*
      # (0 wraps around)
      return allocate_large_or_empty(size, atomic, clear) if size &- 1 >= MAX_SMALL_OBJECT_SIZE
      size = Immix.align_up(size, GRANULE_SIZE.to_u64)
      return allocate_with_accessor(size, atomic, clear) unless Threads.offset_known?
      state = Threads.current
      state.value.in_alloc = 1_u8
      Atomics.signal_fence
      allocator = state.value.allocator(atomic)
      # (`try_bump`, without the null check that would remain of it)
      ptr = allocator.value.cursor
      return allocate_in_window(state, size, atomic, clear) if ptr + size > allocator.value.bump_limit(clear)
      allocator.value.cursor = ptr + size
      @@space.record(ptr, size)
      Atomics.signal_fence
      state.value.in_alloc = 0_u8
      Atomics.signal_fence
      return allocate_after_suspension(size, atomic, clear) if state.value.pending != 0
      ptr.as(Void*)
    end

    # The fast path was asked to suspend the thread. The object it has recorded is
    # left to that collection: keeping it would take a stack frame (LLVM sees
    # through a method that returns its argument, and calls it from one).
    @[NoInline]
    private def self.allocate_after_suspension(size : UInt64, atomic : Bool, clear : Bool) : Void*
      Threads.suspend_deferred
      allocate_with_accessor(size, atomic, clear)
    end

    # Allocates without the fast path: the first object of the process, and all in
    # a shared library.
    @[NoInline]
    private def self.allocate_with_accessor(size : UInt64, atomic : Bool, clear : Bool) : Void*
      state = Threads.current
      state.value.in_alloc = 1_u8
      Atomics.signal_fence
      # (`allocate_in_window` would leave the current hole)
      ptr = allocate_owned(state, atomic, size, clear)
      Atomics.signal_fence
      state.value.in_alloc = 0_u8
      Atomics.signal_fence
      Threads.suspend_deferred if state.value.pending != 0
      return ptr.as(Void*) unless ptr.null?
      allocate_slow(size, atomic, clear)
    end

    # Large allocations register the thread in `allocate_large`, before touching
    # any shared allocator state.
    @[NoInline]
    private def self.allocate_large_or_empty(size : UInt64, atomic : Bool, clear : Bool) : Void*
      allocate_slow(size == 0 ? GRANULE_SIZE.to_u64 : checked_align_up(size, GRANULE_SIZE.to_u64), atomic, clear)
    end

    # The rest of a small allocation whose fast path found no room (or no zeroed
    # memory) at the cursor. The caller has set `in_alloc`.
    @[NoInline]
    private def self.allocate_in_window(state : ThreadState*, size : UInt64, atomic : Bool, clear : Bool) : Void*
      ptr = take_from_block(state, atomic, size, clear)
      Atomics.signal_fence
      state.value.in_alloc = 0_u8
      Atomics.signal_fence
      Threads.suspend_deferred if state.value.pending != 0
      return ptr.as(Void*) unless ptr.null?
      allocate_slow(size, atomic, clear)
    end

    # Allocates and records a small object in memory the thread already owns, or
    # returns null; the caller is inside the `in_alloc` window or holds the lock.
    @[AlwaysInline]
    private def self.allocate_owned(state : ThreadState*, atomic : Bool, size : UInt64, clear : Bool) : UInt8*
      ptr = state.value.allocator(atomic).value.try_bump(size, clear)
      return allocate_in_block(state, atomic, size, clear) if ptr.null?
      @@space.record(ptr, size)
      ptr
    end

    # `take_from_block` for all but `allocate_in_window`, which inlines it.
    @[NoInline]
    private def self.allocate_in_block(state : ThreadState*, atomic : Bool, size : UInt64, clear : Bool) : UInt8*
      take_from_block(state, atomic, size, clear)
    end

    # From the thread's free list, else the current hole if only zeroed memory
    # was missing there (*clear*), else the next hole of the current block
    # (overflow block for medium objects), lock-free; null on failure.
    # Free-list objects are still recorded: their bitmap words may belong to
    # another thread's block. A hole too small for the request goes to the lists.
    @[AlwaysInline]
    private def self.take_from_block(state : ThreadState*, atomic : Bool, size : UInt64, clear : Bool) : UInt8*
      granules = size >> GRANULE_SHIFT
      Immix.assert granules != 0 # checked entry-point rounding makes size-1 unreachable
      if granules <= FREE_LIST_CLASSES
        list = state.value.free_list(atomic, granules)
        unless (ptr = list.value).null?
          list.value = Pointer(UInt8).new(~ptr.as(UInt64*).value)
          state.value.list_reuses = state.value.list_reuses &+ 1
          state.value.list_reused = state.value.list_reused &+ size
          LibGCImmix.memset(ptr, 0, size) if clear
          return ptr
        end
      end
      allocator = state.value.allocator(atomic)
      ptr = clear ? allocator.value.try_alloc(size, clear) : Pointer(UInt8).null
      if ptr.null?
        if size > MEDIUM_OBJECT_SIZE
          ptr = allocator.value.try_alloc_overflow(size, clear)
        else
          keep_rest(state, atomic)
          while allocator.value.next_hole_in_block(pointerof(@@space))
            ptr = allocator.value.try_alloc(size, clear)
            break unless ptr.null?
            keep_rest(state, atomic)
          end
        end
      end
      @@space.record(ptr, size) unless ptr.null?
      ptr
    end

    # Puts what is left of the current hole on the thread's free list for its size,
    # recorded as an object, like those freed explicitly: too small for this
    # allocation, but not for a later one. (Fragmented heaps lost up to a quarter
    # of the memory in holes without this.)
    @[AlwaysInline]
    private def self.keep_rest(state : ThreadState*, atomic : Bool) : Nil
      ptr, size = state.value.allocator(atomic).value.take_rest
      granules = size >> GRANULE_SHIFT
      return if granules < MIN_HOLE_GRANULES || granules > FREE_LIST_CLASSES || @@options.free_mode < 2
      @@space.record(ptr, size)
      push_free(state, atomic, ptr, granules)
    end

    # Puts a recorded object on the thread's free list for its size. The link in
    # its first word is inverted: if something stale still points into one of
    # these objects, marking must not follow the list and retain it all.
    @[AlwaysInline]
    private def self.push_free(state : ThreadState*, atomic : Bool, ptr : UInt8*, granules : UInt64) : Nil
      list = state.value.free_list(atomic, granules)
      ptr.as(UInt64*).value = ~list.value.address
      list.value = ptr
    end

    # Finalizers that one allocation runs at most (in its slow path), and one
    # that registers a finalizer in addition.
    FINALIZERS_PER_ALLOCATION   = 256_u64
    FINALIZERS_PER_REGISTRATION =   2_u64

    @[NoInline]
    private def self.allocate_slow(size : UInt64, atomic : Bool, clear : Bool) : Void*
      if size <= MAX_SMALL_OBJECT_SIZE
        Threads.lock
        prepare_allocation
        state = Threads.current
        refill(state, atomic, size)
        # Looking for the first hole, zeroing and first touches of memory don't
        # need the lock. The window starts before it is released: a collection
        # by another thread would take the block away again.
        state.value.in_alloc = 1_u8
        Atomics.signal_fence
        Threads.unlock
        ptr = allocate_owned(state, atomic, size, clear).as(Void*)
        Atomics.signal_fence
        state.value.in_alloc = 0_u8
        Atomics.signal_fence
        Threads.suspend_deferred if state.value.pending != 0
      else
        ptr = allocate_large(size, atomic, clear)
      end
      Immix.assert !ptr.null?
      # like Boehm: run the finalizers of objects found unreachable by an
      # allocation-triggered collection, outside of the lock
      Finalization.run_pending(FINALIZERS_PER_ALLOCATION) if Finalization.pending?
      {% if flag?(:quasi_arenas) %}
        GC.trim_arenas
      {% end %}
      ptr
    end

    def self.register_finalizer(object : Void*, finalizer : Proc(Void*, Nil)) : Nil
      Threads.lock
      Finalization.register_finalizer(object, finalizer)
      @@new_finalizers &+= 1
      track_object(object.address)
      # not left to the slow paths: a block holds a thousand small objects
      collect_now if native_growth?
      Threads.unlock
      # Whoever makes such objects pays for them: more run than are made, so the
      # queue can't grow from one collection to the next.
      Finalization.run_pending(FINALIZERS_PER_REGISTRATION) if Finalization.pending?
    end

    def self.register_disappearing_link(link : Void**) : Nil
      Threads.lock
      Finalization.register_link(link)
      track_object(link.address)
      Threads.unlock
    end

    # Remembers that the object containing *address* has a finalizer or contains
    # a disappearing link, so that `Finalization.unregister` is only needed for
    # such objects: small ones go to the free filter, others get a flag. Lock
    # must be held.
    private def self.track_object(address : UInt64) : Nil
      return unless @@initialized && in_heap?(address)
      if address &- @@heap_start < @@los_offset
        filter_object(address)
      elsif address &- @@heap_start < @@huge_offset
        page = @@los.find_object(address)
        @@los.track(page) if page != 0
      else
        s = @@huge.find(address)
        s.value.flags = s.value.flags | HugeSlot::TRACKED unless s.null?
      end
    end

    # Filter of the Immix objects that have a finalizer or contain a
    # disappearing link (one bit per hash of their start granule). Such an
    # object must only be freed or moved with the lock and
    # `Finalization.unregister`. Set under the lock, read without it, rebuilt by
    # each collection.
    @@free_filter = uninitialized StaticArray(UInt64, FREE_FILTER_WORDS)

    # Adds the Immix object containing *address* to the free filter; lock
    # must be held.
    private def self.filter_object(address : UInt64) : Nil
      return unless @@initialized && address &- @@heap_start < @@los_offset
      start, _ = @@space.find_object(address)
      return if start < 0
      i = filter_index(start.to_u64!)
      word = pointerof(@@free_filter).as(UInt64*) + (i >> 6)
      Atomics.or(word, 1_u64 << (i & 63))
    end

    # Whether the small object starting at *granule* may have a finalizer or contain
    # a disappearing link (never wrongly false). Doesn't need the lock.
    @[AlwaysInline]
    private def self.filtered?(granule : UInt64) : Bool
      i = filter_index(granule)
      word = pointerof(@@free_filter).as(UInt64*) + (i >> 6)
      Atomics.load_relaxed(word) & (1_u64 << (i & 63)) != 0
    end

    @[AlwaysInline]
    private def self.filter_index(granule : UInt64) : UInt64
      (granule &* 0x9E3779B97F4A7C15_u64) >> (64 - FREE_FILTER_INDEX_SHIFT)
    end

    private def self.rebuild_free_filter : Nil
      pointerof(@@free_filter).clear
      Finalization.each_registered { |address| filter_object(address) }
    end

    @[AlwaysInline]
    private def self.prepare_allocation : Nil
      init unless @@initialized
      Threads.register_current
      Debug.fatal("allocation during a collection") if @@collecting
    end

    # Allocates *size* bytes for a small object (a multiple of the granule
    # size); lock must be held.
    private def self.allocate_locked(size : UInt64, atomic : Bool, clear : Bool) : Void*
      prepare_allocation
      allocate_small(Threads.current, atomic, size, clear).as(Void*)
    end

    # Allocates and records a small object; lock must be held.
    private def self.allocate_small(state : ThreadState*, atomic : Bool, size : UInt64, clear : Bool) : UInt8*
      # (`realloc` gets here without having tried what the thread has)
      ptr = allocate_owned(state, atomic, size, clear)
      return ptr unless ptr.null?
      refill(state, atomic, size)
      allocate_owned(state, atomic, size, clear)
    end

    # Gives the thread a block in which `allocate_owned` finds room for *size*
    # bytes; lock must be held. Every block taken fits the request, so that slow
    # paths make progress.
    private def self.refill(state : ThreadState*, atomic : Bool, size : UInt64) : Nil
      # Collect at most once per allocation: under `GC_STRESS`, every slow
      # path could otherwise collect again.
      collected = maybe_collect
      until take_block(state.value.allocator(atomic), size)
        out_of_memory(size) if collected
        collect_now
        collected = true
      end
      state.value.blocks_taken = state.value.blocks_taken &+ 1 if state.value.blocks_taken < UInt16::MAX
    end

    private def self.take_block(allocator : Allocator*, size : UInt64) : Bool
      if size <= MEDIUM_OBJECT_SIZE
        if (free = allocator.value.take_recyclable_block(pointerof(@@space), size)) > 0
          account(free)
          @@stats.recycled_blocks &+= 1
          return true
        end
        return false unless allocator.value.take_free_block(pointerof(@@space), space_limit(@@space.committed_bytes))
      else
        return false unless allocator.value.take_overflow_block(pointerof(@@space), space_limit(@@space.committed_bytes))
      end
      account(BLOCK_SIZE.to_u64)
      @@stats.fresh_blocks &+= 1
      true
    end

    # Memory of a large or huge object that isn't filled yet: its whole extent,
    # of which only the first *dirty* bytes may be non-zero.
    record LargeMemory, start : UInt8*, size : UInt64, dirty : UInt64

    # Allocates a large or huge object, starting with *kept* bytes copied from
    # *source*, and the rest zeroed if *clear*.
    #
    # Filling up to gigabytes would keep all other threads from allocating, so
    # that happens without the lock, and collections (or a `fork` by another
    # thread) may come at any point of it. The object is recorded and only this
    # thread knows it: the pointer on its stack keeps the object alive, and it
    # is atomic until it is filled, so that nothing stale is scanned. The caller
    # keeps *source* alive, and with it what the copies refer to.
    private def self.allocate_large(size : UInt64, atomic : Bool, clear : Bool, source : UInt8* = Pointer(UInt8).null, kept : UInt64 = 0_u64) : Void*
      Threads.lock
      prepare_allocation
      memory = take_large(size)
      Threads.unlock

      LibGCImmix.memcpy(memory.start, source, kept) if kept != 0
      if clear
        LibGCImmix.memset(memory.start + kept, 0, memory.dirty &- kept) if memory.dirty > kept
      else
        Debug.poison(memory.start + kept, memory.size &- kept)
      end
      unless atomic
        Atomics.signal_fence
        scan_large(memory.start.address)
      end
      memory.start.as(Void*)
    end

    # Makes a new large or huge object pointerful, without the lock.
    private def self.scan_large(address : UInt64) : Nil
      if address &- @@heap_start < @@huge_offset
        @@los.scan(@@los.find_object(address))
      else
        @@huge.scan(@@huge.find(address))
      end
    end

    # Takes and records the memory of a large or huge object; lock must be held.
    private def self.take_large(size : UInt64) : LargeMemory
      if size >= HUGE_OBJECT_SIZE
        memory = take_huge(size)
        return memory unless memory.start.null?
        # no (room in the) huge space: the LOS takes it
      end
      pages = checked_align_up(size, PAGE_SIZE.to_u64) >> PAGE_SHIFT
      out_of_memory(size) if pages > UInt32::MAX
      collected = maybe_collect

      loop do
        page, clean = @@los.alloc(pages.to_u32!, space_limit(@@los.committed_bytes))
        if page != 0
          bytes = pages << PAGE_SHIFT
          account(bytes)
          return LargeMemory.new(@@los.page_address(page), bytes, clean ? 0_u64 : bytes)
        end
        out_of_memory(size) if collected
        collect_now
        collected = true
      end
    end

    # Its start is null if the huge space can't hold the object.
    private def self.take_huge(size : UInt64) : LargeMemory
      none = LargeMemory.new(Pointer(UInt8).null, 0_u64, 0_u64)
      bytes = HugeSpace.object_size(size)
      out_of_memory(size) if bytes == 0
      return none unless @@huge.fits?(bytes)
      collected = maybe_collect
      loop do
        s, dirty = @@huge.alloc(bytes, space_limit(@@huge.dirty_bytes))
        unless s.null?
          account(bytes)
          return LargeMemory.new(Pointer(UInt8).new(s.value.start), bytes, dirty)
        end
        return none if collected
        collect_now
        collected = true
      end
    end

    # The maximum committed bytes for a space that has *own* bytes committed,
    # given the other spaces' usage, or 0 if unlimited.
    private def self.space_limit(own : UInt64) : UInt64
      max = @@options.maximum_heap_size
      return 0_u64 if max == 0
      used = committed_bytes &- own
      used >= max ? 1_u64 : max &- used
    end

    @[AlwaysInline]
    private def self.account(bytes : UInt64) : Nil
      @@stats.allocated_since_gc &+= bytes
      @@stats.total_allocated &+= bytes
    end

    # How much may be allocated until the next collection if the last one
    # scanned *scanned* bytes. *growth* percent of that keeps the cost of
    # marking per allocated byte the same for every heap size, but small heaps
    # can afford more: in proportion to the square root, the sum of the time
    # and memory they cost is minimal (Kirisame et al., "Optimal heap limits
    # for reducing browser memory use", 2022).
    def self.allocation_budget(scanned : UInt64, growth : UInt64) : UInt64
      extra = Math.sqrt(scanned.to_f64 * SMALL_HEAP_BUDGET).to_u64!
      (scanned &+ extra) &* growth // 100
    end

    private def self.maybe_collect : Bool
      if (stress = @@options.stress) != 0
        @@slow_paths &+= 1
        if @@slow_paths % stress == 0
          return collect_now
        end
      end
      return false if @@stats.allocated_since_gc < @@trigger
      collect_now
    end

    # Whether the process grew much outside the heap since the last collection
    # while objects with finalizers were made. These can be small and own a lot
    # of memory (from `malloc`, say) that the trigger knows nothing about.
    private def self.native_growth? : Bool
      return false if @@new_finalizers < NATIVE_CHECK_FINALIZERS
      @@new_finalizers = 0_u64
      expected = @@resident_after &+ @@stats.allocated_since_gc
      growth = Layout.saturating_sub(OS.resident_bytes, expected)
      growth > Math.max(@@trigger // 100 &* NATIVE_GROWTH, MIN_NATIVE_GROWTH)
    end

    private def self.collect_now : Bool
      return false if disabled? || @@collecting || @@collect_hook.pointer.null?
      Threads.register_current
      @@collect_hook.call
      Roots.clear_stack
      true
    end

    private def self.out_of_memory(size : UInt64) : NoReturn
      LibC.dprintf(2, "Out of memory: failed to allocate %llu bytes\n", size)
      LibC._exit(1)
    end

    # Completes first-touch registration and lazy initialization; the lock must
    # be held. The usual case stays inline instead of calling register_current.
    @[AlwaysInline]
    private def self.prepare_current_for_realloc : Nil
      Threads.register_current unless Threads.current.value.registered?
      init unless @@initialized
    end

    # Resizes the allocation at *pointer* to *size*, in place if possible. The
    # growth is zeroed if the object may hold pointers or if *zero*; contents
    # are kept to the old extent, so growth reads as zero from the requested
    # size only for objects from a zeroing allocation.
    #
    # A collection in here leaves its finalizers to the next allocation slow path
    # (at most a block away, as the collection has reset the allocators). Until
    # the caller has stored the new pointer, a finalizer that uses the same
    # container would write to the freed memory. `Array` even raises its capacity
    # before it calls `realloc`.
    def self.realloc(pointer : Void*, size : LibC::SizeT, zero : Bool = false) : Void*
      return malloc(size) if pointer.null?
      ptr = realloc_small(pointer, size.to_u64!, zero)
      return ptr unless ptr.null?
      Threads.lock
      prepare_current_for_realloc
      resized = realloc_locked(pointer, size, zero)
      Threads.unlock

      # without the lock, as in `allocate_large`
      clear = zero_growth?(resized.atomic, zero)
      old = pointer.as(UInt8*)
      if resized.start.null?
        bytes = checked_align_up(size.to_u64!, GRANULE_SIZE.to_u64)
        ptr = allocate_large(bytes, resized.atomic, clear, old, resized.kept)
        free_registered(pointer, Threads.current, moved: true)
        return ptr
      end
      growth = resized.start + resized.kept
      if !clear
        Debug.poison(growth, resized.growth)
      elsif resized.dirty != 0
        # a collection may scan what isn't zeroed yet, which only retains garbage
        LibGCImmix.memset(growth, 0, resized.dirty)
      end
      resized.start.as(Void*)
    end

    # What `realloc_locked` did: the object now starts at *start*, with its old
    # contents (*kept* bytes) and *growth* bytes more, of which the first *dirty*
    # may be non-zero. Or, if *start* is null, nothing yet: the contents must be
    # copied to a new large object.
    record Resized, start : UInt8*, kept : UInt64, atomic : Bool, growth : UInt64 = 0_u64, dirty : UInt64 = 0_u64

    # Resizes a small object that stays small without the lock. Null, with
    # nothing changed, if that isn't possible: the thread's allocator is
    # exhausted, a finalizer or weak link may refer to the object (moving it
    # must drop them), the thread isn't registered, or *pointer* is invalid.
    #
    # Another thread may be updating the bitmap words read here, if it owns the
    # block, but it never changes the bits of this object. So the extent is
    # stable, and as *pointer* keeps the object alive, a collection at any point
    # outside the `in_alloc` windows doesn't change it either.
    private def self.realloc_small(pointer : Void*, new_size : UInt64, zero : Bool) : Void*
      none = Pointer(Void).null
      address = pointer.address
      state = Threads.current
      return none unless state.value.registered? && address &- @@heap_start < @@los_offset
      return none unless address & (GRANULE_SIZE.to_u64 &- 1) == 0 && new_size <= MAX_SMALL_OBJECT_SIZE
      old = pointer.as(UInt8*)
      first = @@space.granule(old)
      last = small_object_end(first)
      return none if last < 0
      old_size = (last.to_u64! &- first &+ 1) << GRANULE_SHIFT
      return pointer if new_size <= old_size

      atomic = @@space.atomic_block?(first)
      clear = zero_growth?(atomic, zero)
      bytes = Immix.align_up(new_size, GRANULE_SIZE.to_u64)
      extra = bytes &- old_size
      state.value.in_alloc = 1_u8
      Atomics.signal_fence
      if state.value.allocator(atomic).value.try_extend(old, old + old_size, extra, clear: clear)
        @@space.extend(last.to_u64!, last.to_u64! &+ (extra >> GRANULE_SHIFT))
        # no `account`: taking the block charged all of its holes
        ptr = old
      elsif filtered?(first)
        ptr = Pointer(UInt8).null
      else
        ptr = allocate_owned(state, atomic, bytes, clear: false)
        state.value.realloc_moves = state.value.realloc_moves &+ 1 unless ptr.null?
      end
      Atomics.signal_fence
      state.value.in_alloc = 0_u8
      Atomics.signal_fence
      Threads.suspend_deferred if state.value.pending != 0
      return ptr.as(Void*) if ptr.null? || ptr == old

      # zero only the growth: the old contents are copied over the rest
      LibGCImmix.memcpy(ptr, old, old_size)
      LibGCImmix.memset(ptr + old_size, 0, extra) if clear
      free_registered(pointer, state, moved: true)
      ptr.as(Void*)
    end

    # Whether `realloc` zeroes the growth: always for pointerful objects
    # (stale words would retain garbage), for atomic ones only if *zero*
    # (zeroing all atomic growth cost a growing `Array(Int64)` 25% more cycles).
    @[AlwaysInline]
    private def self.zero_growth?(atomic : Bool, zero : Bool) : Bool
      zero || !atomic
    end

    private def self.realloc_locked(pointer : Void*, size : LibC::SizeT, zero : Bool) : Resized
      address = pointer.address
      ptr = pointer.as(UInt8*)
      new_size = Math.max(size.to_u64!, 1_u64)
      Debug.fatal("realloc: pointer %p not allocated by the GC", pointer) unless in_heap?(address)

      if address &- @@heap_start < @@los_offset
        start, stop = @@space.find_object(address)
        if start < 0 || @@space.granule_address(start.to_u64!) != pointer.as(UInt8*)
          {% if flag?(:gc_free_trace) %}
            FreeTrace.report(address)
            describe(address)
          {% end %}
          Debug.fatal("realloc: invalid pointer %p (object 0x%llx..0x%llx)", pointer,
            start < 0 ? 0_u64 : @@space.granule_address(start.to_u64!).address,
            start < 0 ? 0_u64 : @@space.granule_address(stop.to_u64! &+ 1).address)
        end
        old_size = (stop &- start &+ 1).to_u64! << GRANULE_SHIFT
        atomic = @@space.atomic_block?(start.to_u64!)
        return Resized.new(ptr, old_size, atomic) if new_size <= old_size
        return Resized.new(Pointer(UInt8).null, old_size, atomic) if new_size > MAX_SMALL_OBJECT_SIZE

        # (`realloc_small` has tried to grow it in place)
        bytes = checked_align_up(new_size, GRANULE_SIZE.to_u64)
        moved = allocate_locked(bytes, atomic, clear: false).as(UInt8*)
        LibGCImmix.memcpy(moved, ptr, old_size)
        LibGCImmix.memset(moved + old_size, 0, bytes &- old_size) if zero_growth?(atomic, zero)
        @@stats.realloc_moves &+= 1
        {% if flag?(:gc_free_trace) %}
          FreeTrace.record(pointer.address, old_size, FreeTrace::REALLOC)
        {% end %}
        free_locked(pointer)
        Resized.new(moved, old_size, atomic)
      elsif address &- @@heap_start < @@huge_offset
        page = @@los.find_object(address)
        Debug.fatal("realloc: invalid pointer %p", pointer) if page == 0 || @@los.page_address(page) != ptr
        old_size = @@los.pages(page).to_u64 << PAGE_SHIFT
        atomic = @@los.atomic?(page)
        return Resized.new(ptr, old_size, atomic) if new_size <= old_size

        pages = checked_align_up(new_size, PAGE_SIZE.to_u64) >> PAGE_SHIFT
        out_of_memory(new_size) if pages > UInt32::MAX
        if new_size < HUGE_OBJECT_SIZE || !@@huge.fits?(HugeSpace.object_size(new_size))
          grown, clean = @@los.try_grow(page, pages.to_u32!, space_limit(@@los.committed_bytes))
          if grown
            growth = (pages << PAGE_SHIFT) &- old_size
            account(growth)
            return Resized.new(ptr, old_size, atomic, growth, clean ? 0_u64 : growth)
          end
        end
        Resized.new(Pointer(UInt8).null, old_size, atomic)
      else
        s = @@huge.find(address)
        Debug.fatal("realloc: invalid pointer %p", pointer) if s.null? || s.value.start != address
        old_size = s.value.size
        atomic = s.value.flags & HugeSlot::ATOMIC != 0
        return Resized.new(ptr, old_size, atomic) if new_size <= old_size
        bytes = HugeSpace.object_size(new_size)
        out_of_memory(new_size) if bytes == 0
        grown, dirty = @@huge.try_grow(s, bytes, space_limit(@@huge.dirty_bytes))
        if grown
          account(bytes &- old_size)
          return Resized.new(ptr, old_size, atomic, bytes &- old_size, dirty)
        end
        if OS.can_move? && !@@options.no_free? && @@huge.fits?(bytes)
          moved, dirty = relocate_huge(s, bytes)
          return Resized.new(moved, old_size, atomic, bytes &- old_size, dirty) unless moved.null?
        end
        Resized.new(Pointer(UInt8).null, old_size, atomic)
      end
    end

    # Moves the pages of the huge object in *s* to a bigger slot for *bytes*
    # bytes, collecting first if the budget is exhausted (as `take_huge` does).
    # Returns its new address (null if the huge space has no slot for it) and how
    # many bytes of the growth may be non-zero.
    private def self.relocate_huge(s : HugeSlot*, bytes : UInt64) : {UInt8*, UInt64}
      old_size = s.value.size
      address = s.value.start
      collected = maybe_collect
      # only now: a collection before the move still clears the links
      tracked = s.value.flags & HugeSlot::TRACKED != 0
      loop do
        target, dirty = @@huge.relocate(s, bytes, space_limit(@@huge.dirty_bytes))
        unless target.null?
          account(bytes)
          @@stats.freed_explicitly &+= old_size
          Finalization.unregister(address, old_size) if tracked
          return {Pointer(UInt8).new(target.value.start), dirty}
        end
        return {Pointer(UInt8).null, 0_u64} if collected
        collect_now
        collected = true
      end
    end

    # Frees the allocation at *pointer* immediately. Lock-free fast path for
    # small objects without a finalizer or weak link in them (see `filtered?`):
    # the cursor moves back over the last allocation of the current hole, or
    # the object goes to the thread's free list (up to `FREE_LIST_CLASSES`
    # granules), keeping its bitmap bits, which may belong to another thread's
    # block.
    def self.free(pointer : Void*) : Nil
      return if pointer.null?
      unless @@initialized
        free_cold(pointer)
        return
      end
      state = Threads.current
      # `try_free_last` fails on zeroed TLS, but `free_small` can then push a
      # valid object onto a zeroed free list without taking the lock. Register
      # before `free_fast`; unlike allocation, a zeroed fast path is not safe.
      return free_cold(pointer) unless state.value.registered?
      free_registered(pointer, state)
    end

    # The caller has completed registration and initialization. Keep the retry
    # out of the public method's call cycle so the fast path remains inlineable.
    # *moved*: this is the old copy of an object `realloc` moved.
    @[AlwaysInline]
    private def self.free_registered(pointer : Void*, state : ThreadState*, moved : Bool = false) : Nil
      return if free_fast(pointer, state, moved)
      Threads.lock
      size = free_locked(pointer)
      {% if flag?(:gc_free_trace) %}
        FreeTrace.record(pointer.address, size, moved ? FreeTrace::REALLOC : FreeTrace::LOCKED)
      {% end %}
      if size != 0
        @@stats.locked_frees &+= 1
        @@stats.locked_freed &+= size
      end
      Threads.unlock
    end

    # A raw pthread can reach `free` before any allocating slow path. Complete
    # registration (and lazy initialization, if needed) under the lock before
    # retrying; no allocator or free list is touched before registration.
    @[NoInline]
    private def self.free_cold(pointer : Void*) : Nil
      Threads.lock
      Threads.register_current
      init unless @@initialized
      Threads.unlock
      free_registered(pointer, Threads.current)
    end

    # Moves the fast path's counts of *state* to the statistics; lock must be
    # held (or the world stopped).
    def self.take_free_counts(state : ThreadState*) : Nil
      t = state.value
      @@stats.lifo_frees &+= t.lifo_frees
      @@stats.lifo_freed &+= t.lifo_freed
      @@stats.list_frees &+= t.list_frees
      @@stats.list_freed &+= t.list_freed
      @@stats.list_reuses &+= t.list_reuses
      @@stats.list_reused &+= t.list_reused
      @@stats.realloc_moves &+= t.realloc_moves
      @@stats.freed_explicitly &+= t.lifo_freed &+ t.list_freed
      state.value.lifo_frees = state.value.lifo_freed = state.value.list_frees = 0_u64
      state.value.list_freed = state.value.list_reuses = state.value.list_reused = 0_u64
      state.value.realloc_moves = 0_u64
    end

    @[AlwaysInline]
    private def self.free_fast(pointer : Void*, state : ThreadState*, moved : Bool) : Bool
      address = pointer.address
      return false unless address &- @@heap_start < @@los_offset
      return false unless address & (GRANULE_SIZE.to_u64 &- 1) == 0
      return false if @@options.no_free? || @@options.free_mode == 0
      ptr = pointer.as(UInt8*)
      state.value.in_alloc = 1_u8
      Atomics.signal_fence
      size = free_small(state, ptr, moved)
      Atomics.signal_fence
      state.value.in_alloc = 0_u8
      Atomics.signal_fence
      Threads.suspend_deferred if state.value.pending != 0
      size != 0
    end

    # The last granule of the small object starting at granule *first*, or -1 if
    # none does. Doesn't need the lock for an object the caller owns.
    @[AlwaysInline]
    private def self.small_object_end(first : UInt64) : Int64
      return -1_i64 unless (first >> BLOCK_GRANULE_SHIFT) < @@space.high_water
      return -1_i64 unless @@space.starts.set?(first)
      @@space.find_end(first, first)
    end

    # Frees the object at *ptr* without the lock if it can, returning its
    # size, else 0 (see `free`); the caller is inside the `in_alloc` window.
    @[AlwaysInline]
    private def self.free_small(state : ThreadState*, ptr : UInt8*, moved : Bool) : UInt64
      first = @@space.granule(ptr)
      last = small_object_end(first)
      return 0_u64 if last < 0
      return 0_u64 if filtered?(first)
      granules = last.to_u64! &- first &+ 1
      size = granules << GRANULE_SHIFT
      atomic = @@space.atomic_block?(first)
      if state.value.allocator(atomic).value.try_free_last(pointerof(@@space), ptr, ptr + size)
        {% if flag?(:gc_free_trace) %}
          FreeTrace.record(ptr.address, size, moved ? FreeTrace::REALLOC : FreeTrace::LIFO)
        {% end %}
        state.value.lifo_frees = state.value.lifo_frees &+ 1
        state.value.lifo_freed = state.value.lifo_freed &+ size
        return size
      end
      return 0_u64 if @@options.free_mode < 2
      if granules > FREE_LIST_CLASSES
        # In an `Active` block, `free_locked` would leave the object to the next
        # collection too: don't take the lock for that in `realloc`. (If the
        # block's owner retires it just now, that is as harmless.)
        return 0_u64 unless moved && @@space.info((first >> BLOCK_GRANULE_SHIFT).to_u32!).value.state.active?
        {% if flag?(:gc_free_trace) %}
          FreeTrace.record(ptr.address, size, FreeTrace::REALLOC)
        {% end %}
        Debug.poison(ptr, size)
        return size
      end
      state.value.list_frees = state.value.list_frees &+ 1
      state.value.list_freed = state.value.list_freed &+ size
      {% if flag?(:gc_free_trace) %}
        FreeTrace.record(ptr.address, size, moved ? FreeTrace::REALLOC : FreeTrace::LIST)
      {% end %}
      push_free(state, atomic, ptr, granules)
      {% if flag?(:gc_debug) %}
        Debug.poison(ptr + 8, size &- 8)
      {% end %}
      size
    end

    # Invalid frees historically return zero (as Boehm's `GC_free` does for
    # many invalid pointers). Keep that behavior, but honor the free-trace
    # diagnostic promise when the debugging ring is enabled.
    @[NoInline]
    private def self.invalid_free(address : UInt64) : UInt64
      {% if flag?(:gc_free_trace) %}
        FreeTrace.report(address)
      {% end %}
      0_u64
    end

    private def self.free_locked(pointer : Void*) : UInt64
      return 0_u64 if @@options.no_free?
      address = pointer.address
      return invalid_free(address) unless in_heap?(address)

      if address &- @@heap_start < @@los_offset
        start, stop = @@space.find_object(address)
        return invalid_free(address) if start < 0 || @@space.granule_address(start.to_u64!) != pointer.as(UInt8*)
        size = (stop &- start &+ 1).to_u64! << GRANULE_SHIFT
        # The bitmap words of a block owned by an allocator may be updated
        # concurrently by its thread's fast path (without atomics), so the
        # object stays recorded until the next collection finds it dead.
        unless @@space.info((start.to_u64! >> BLOCK_GRANULE_SHIFT).to_u32!).value.state.active?
          @@space.forget(start.to_u64!, stop.to_u64!)
        end
        Finalization.unregister(address, size) if filtered?(start.to_u64!)
        @@stats.freed_explicitly &+= size
        Debug.poison(pointer, size)
        size
      elsif address &- @@heap_start < @@huge_offset
        page = @@los.find_object(address)
        return invalid_free(address) if page == 0 || @@los.page_address(page) != pointer.as(UInt8*)
        size = @@los.pages(page).to_u64 << PAGE_SHIFT
        Finalization.unregister(address, size) if @@los.tracked?(page)
        @@stats.freed_explicitly &+= size
        @@los.free(page)
        size
      else
        s = @@huge.find(address)
        return invalid_free(address) if s.null? || s.value.start != address
        size = s.value.size
        Finalization.unregister(address, size) if s.value.flags & HugeSlot::TRACKED != 0
        @@stats.freed_explicitly &+= size
        @@huge.free(s)
        size
      end
    end

    @[AlwaysInline]
    def self.in_heap?(address : UInt64) : Bool
      address &- @@heap_start < @@heap_size
    end

    def self.heap_pointer?(address : UInt64) : Bool
      return false unless @@initialized && in_heap?(address)
      if address &- @@heap_start < @@los_offset
        @@space.find_object(address)[0] >= 0
      elsif address &- @@heap_start < @@huge_offset
        @@los.find_object(address) != 0
      else
        !@@huge.find(address).null?
      end
    end

    # The size of the allocation containing *address* (may be an interior
    # pointer), or 0 if outside any allocated object (like `GC_size`).
    def self.size_of(address : UInt64) : UInt64
      extent_of(address)[1]
    end

    # The start of the allocation containing *address* (may be an interior
    # pointer), or 0 if outside any allocated object (like `GC_base`).
    def self.base_of(address : UInt64) : UInt64
      extent_of(address)[0]
    end

    # The start and size of the allocation containing *address*, or
    # `{0, 0}`.
    def self.extent_of(address : UInt64) : {UInt64, UInt64}
      return {0_u64, 0_u64} unless @@initialized && in_heap?(address)
      Threads.lock
      extent = if address &- @@heap_start < @@los_offset
                 start, stop = @@space.find_object(address)
                 if start < 0
                   {0_u64, 0_u64}
                 else
                   {@@space.granule_address(start.to_u64!).address, (stop &- start &+ 1).to_u64! << GRANULE_SHIFT}
                 end
               elsif address &- @@heap_start < @@huge_offset
                 page = @@los.find_object(address)
                 page == 0 ? {0_u64, 0_u64} : {@@los.page_address(page).address, @@los.pages(page).to_u64 << PAGE_SHIFT}
               else
                 s = @@huge.find(address)
                 s.null? ? {0_u64, 0_u64} : {s.value.start, s.value.size}
               end
      Threads.unlock
      extent
    end

    # Whether the object containing *address* is marked; only meaningful
    # during a collection, after marking.
    def self.live?(address : UInt64) : Bool
      if address &- @@heap_start < @@los_offset
        start, _ = @@space.find_object(address)
        start >= 0 && @@space.marked?(start.to_u64!)
      elsif address &- @@heap_start < @@huge_offset
        page = @@los.find_object(address)
        page != 0 && @@los.marked?(page)
      else
        s = @@huge.find(address)
        !s.null? && s.value.flags & HugeSlot::MARKED != 0
      end
    end

    def self.committed_bytes : UInt64
      @@initialized ? @@space.committed_bytes &+ @@los.committed_bytes &+ @@huge.dirty_bytes : 0_u64
    end

    def self.free_bytes : UInt64
      used = @@stats.live_bytes &+ @@stats.allocated_since_gc
      committed = committed_bytes
      committed > used ? committed &- used : 0_u64
    end

    # Performs a full collection; acquires the allocation lock itself, and
    # `collect_hook` is called while it is held (it must call `collect` with
    # the roots only the runtime knows).
    #
    # With *finalize*, also runs the finalizers that are queued then, outside of
    # the critical section.
    #
    # Returns free memory to the OS at once instead of when it has aged, unless
    # that happened less than `DISCARD_INTERVAL` ago: a program that collects in
    # a loop would fault the same memory in again every time.
    def self.collect_explicitly(finalize : Bool = false) : Nil
      Threads.lock
      init unless @@initialized
      Threads.register_current
      @@release = true
      collect_now
      @@release = false
      claimed = finalize && Finalization.claim
      Threads.unlock
      Finalization.run_pending(UInt64::MAX, claimed) if finalize
      {% if flag?(:quasi_arenas) %}
        GC.trim_arenas
      {% end %}
    end

    # Stops the world and collects; lock must be held by the current,
    # registered thread. The block runs with the world stopped and must
    # report the roots only the runtime knows: the current thread's stack,
    # suspended fibers' stacks (`scan_root_range`), and each other thread's
    # current stack (`ThreadState#scan_bottom`, else its native stack).
    def self.collect(& : ->) : Nil
      return if @@collecting || !@@initialized
      @@collecting = true
      start_time = Heap.monotonic_ns

      Threads.block_switches(wait: false)
      Roots.collect_static
      Markers.prepare(wanted_markers)
      Threads.stop_world

      blocks = most_blocks = 0_u64
      Threads.each do |t|
        taken = t.value.blocks_taken.to_u64
        blocks &+= taken
        most_blocks = taken if taken > most_blocks
        t.value.blocks_taken = 0_u16
        t.value.reset_allocators
        take_free_counts(t)
        t.value.scan_bottom = Pointer(Void).null
      end
      @@space.prepare_collection
      @@stats.pushed_bytes = 0_u64

      t_stopped = Heap.monotonic_ns
      Roots.scan_static
      Finalization.scan_pending
      Threads.each_pending_root { |address| mark_word(address) }
      yield
      scan_other_threads
      drain
      t_marked = Heap.monotonic_ns
      {% if flag?(:gc_debug) %}
        verify_marking if @@options.verify_marking?
      {% end %}

      Finalization.process
      los_live = 0_u64
      # free memory ages at most once per DISCARD_INTERVAL
      aging = t_marked &- @@last_aging >= DISCARD_INTERVAL
      @@last_aging = t_marked if aging
      release = @@release && t_marked &- @@last_release >= DISCARD_INTERVAL
      @@last_release = t_marked if release
      live = Markers.sweep(pointerof(@@space)) { los_live = @@los.sweep &+ @@huge.sweep }
      live &+= los_live
      rebuild_free_filter
      t_swept = Heap.monotonic_ns
      {% if flag?(:gc_debug) %}
        @@space.verify
        @@los.verify
        @@huge.verify
      {% end %}

      Threads.start_world
      Threads.allow_switches
      pause = Heap.monotonic_ns &- start_time

      # The rest only needs the lock, which every thread needs to get its next
      # block. It may return a lot of memory to the OS.
      @@space.rebuild_lists(aging, release)
      @@los.age_free_runs(release) if aging || release

      # The budget follows the cost of marking. Atomic objects aren't scanned, and
      # large ones are so few that their number costs nothing either; the stacks
      # of fibers and threads are scanned.
      small = @@space.atomic_live_granules << GRANULE_SHIFT
      large = @@los.atomic_live_bytes &+ @@huge.atomic_live_bytes
      pointerful = live &- Math.min(live, small &+ large)
      weight = @@options.atomic_weight
      scanned = pointerful &+ small &* weight // 100 &+ large &* weight // (100 * LARGE_ATOMIC_DIVISOR)
      scanned &+= @@stats.pushed_bytes
      # A small heap is filled faster by more threads, and each has to be stopped
      # and scanned, so every collection would leave them little time to run. How
      # many threads allocate a lot: 1 if one does and the others hardly. The
      # blocks taken limit it too, as a few of them don't tell.
      threads = most_blocks == 0 ? 1_u64 : blocks // most_blocks
      extra = Math.min((threads &- 1) &* THREAD_HEAP_SIZE, blocks << BLOCK_SHIFT)
      @@trigger = Math.max(@@options.initial_heap_size &+ extra, Heap.allocation_budget(scanned, @@options.heap_growth))
      # huge memory kept for reuse beyond the next cycle's needs is given back
      @@huge.trim(@@trigger, aging, release)
      t_finished = Heap.monotonic_ns
      @@new_finalizers = 0_u64
      @@resident_after = OS.resident_bytes
      @@stats.collections &+= 1
      @@stats.live_bytes = live
      @@stats.allocated_since_gc = 0_u64
      @@stats.freed_explicitly = 0_u64
      @@stats.last_pause_ns = pause
      @@stats.total_pause_ns &+= pause
      @@stats.max_pause_ns = pause if pause > @@stats.max_pause_ns
      @@stats.total_mark_ns &+= t_marked &- t_stopped
      @@stats.total_pushed_bytes &+= @@stats.pushed_bytes
      Threads.collected
      @@collecting = false

      if @@options.print_stats
        LibC.dprintf(2, "GC #%llu: live %llu KiB, heap %llu KiB (los %llu KiB, huge %llu KiB), blocks taken %llu recycled %llu fresh, %d threads, %d markers, pause %llu us (stop %llu, mark %llu, sweep %llu), then %llu us\n",
          @@stats.collections, live >> 10, committed_bytes >> 10, @@los.committed_bytes >> 10, @@huge.dirty_bytes >> 10,
          @@stats.recycled_blocks, @@stats.fresh_blocks, Threads.count, Markers.phase_markers, pause // 1000,
          (t_stopped &- start_time) // 1000, (t_marked &- t_stopped) // 1000, (t_swept &- t_marked) // 1000,
          (t_finished &- start_time &- pause) // 1000)
        if @@stats.pushed_bytes != 0
          LibC.dprintf(2, "GC #%llu: pushed roots %llu KiB\n", @@stats.collections, @@stats.pushed_bytes >> 10)
        end
        {% if flag?(:gc_mark_stats) %}
          words, found, root_words, root_found = take_mark_counts
          @@total_mark_counts[0] &+= words
          @@total_mark_counts[1] &+= found
          @@total_mark_counts[2] &+= root_words
          @@total_mark_counts[3] &+= root_found
          scan_ns, _ = take_pushed_scan
          @@total_mark_counts[4] &+= scan_ns
          LibC.dprintf(2, "GC #%llu: scanned %llu words, %llu heap pointers; pushed roots %llu words (%llu%%), %llu pointers (%llu%%), dry scan %llu us (%llu%% of mark)\n",
            @@stats.collections, words, found, root_words, percent(root_words, words), root_found, percent(root_found, found),
            scan_ns // 1000, percent(scan_ns, t_marked &- t_stopped))
        {% end %}
      end
      @@stats.recycled_blocks = @@stats.fresh_blocks = 0_u64
    end

    # Totals of `take_mark_counts` (`-Dgc_mark_stats`).
    @@total_mark_counts = uninitialized StaticArray(UInt64, 5)

    # The number of markers for the next collection, going by what the last one
    # found.
    private def self.wanted_markers : Int32
      live = @@stats.live_bytes
      return 1 if live < @@options.parallel_mark_min
      return Markers.count if @@options.markers != 0
      Math.min(Markers.count, Math.max(live // LIVE_PER_MARKER, MIN_PARALLEL_MARKERS).to_i32!)
    end

    private def self.percent(part : UInt64, whole : UInt64) : UInt64
      whole == 0 ? 0_u64 : part &* 100 // whole
    end

    def self.print_summary : Nil
      return unless @@initialized
      Threads.lock
      Threads.each { |t| take_free_counts(t) }
      s = @@stats
      LibC.dprintf(2, "GC summary: %llu collections, pauses %llu ms (mark %llu ms), allocated %llu KiB, pushed roots %llu KiB\n",
        s.collections, s.total_pause_ns // 1_000_000, s.total_mark_ns // 1_000_000, s.total_allocated >> 10, s.total_pushed_bytes >> 10)
      LibC.dprintf(2, "GC summary: frees lifo %llu (%llu KiB), list %llu (%llu KiB), locked %llu (%llu KiB); list reuses %llu (%llu KiB); realloc moves %llu\n",
        s.lifo_frees, s.lifo_freed >> 10, s.list_frees, s.list_freed >> 10, s.locked_frees, s.locked_freed >> 10,
        s.list_reuses, s.list_reused >> 10, s.realloc_moves)
      if s.mark_overflows != 0
        LibC.dprintf(2, "GC summary: recovered from %llu mark stack overflows\n", s.mark_overflows)
      end
      if s.cycle_visits != 0
        LibC.dprintf(2, "GC summary: visited %llu objects to order the finalizers of cycles\n", s.cycle_visits)
      end
      {% if flag?(:gc_mark_stats) %}
        c = @@total_mark_counts
        LibC.dprintf(2, "GC summary: scanned %llu words, %llu heap pointers; pushed roots %llu words (%llu%%), %llu pointers (%llu%%), dry scan %llu ms (%llu%% of mark)\n",
          c[0], c[1], c[2], percent(c[2], c[0]), c[3], percent(c[3], c[1]), c[4] // 1_000_000, percent(c[4], s.total_mark_ns))
      {% end %}
      Threads.unlock
    end

    # :nodoc:
    @[AlwaysInline]
    def self.sweep_block(block : UInt32) : UInt32
      @@space.sweep_block(block)
    end

    private def self.scan_other_threads : Nil
      me = Threads.current
      Threads.each do |t|
        next if t == me
        top = t.value.stack_top.as(UInt8*)
        bottom = t.value.scan_bottom
        bottom = t.value.native_bottom if bottom.null?
        if top >= bottom.as(UInt8*)
          # the thread runs on a stack the runtime didn't report: fall back
          # to its native stack
          bottom = t.value.native_bottom
          Debug.fatal("thread stack pointer %p outside of its stack", top) if top >= bottom.as(UInt8*)
        end
        scan_thread_stack(top, bottom.as(UInt8*))
        scan_root_range(t.value.tls_start, t.value.tls_end, LAZY_ROOT_OTHER_THREAD) unless t.value.tls_start.null?
      end
    end

    # Checks the transitive closure after marking (`GC_DEBUG_VERIFY`): every
    # word of a marked pointerful object pointing into an allocated object
    # must point to a marked one; dangling heap pointers are reported.
    def self.verify_marking : Nil
      @@verify_reports = 0
      each_marked_pointerful { |start, stop| verify_object(start, stop) }
      LibC.dprintf(2, "GC verify: %d problems\n", @@verify_reports) if @@verify_reports > 0
    end

    # Yields the extent of every marked object that is scanned.
    private def self.each_marked_pointerful(& : UInt8*, UInt8* ->) : Nil
      block = 1_u32
      while block < @@space.high_water
        inf = @@space.info(block)
        if !inf.value.state.free? && !inf.value.atomic?
          lower = block.to_u64 << BLOCK_GRANULE_SHIFT
          upper = lower &+ GRANULES_PER_BLOCK
          g = lower
          while (start = @@space.starts.find_next(g, upper)) >= 0
            stop = @@space.ends.find_next(start.to_u64!, upper)
            break if stop < 0
            if @@space.marked?(start.to_u64!)
              yield @@space.granule_address(start.to_u64!), @@space.granule_address(stop.to_u64! &+ 1)
            end
            g = stop.to_u64! &+ 1
          end
        end
        block &+= 1
      end

      page = 1_u32
      while page < @@los.top
        e = @@los.entry(page)
        count = e.value.count
        count = 1_u32 if count == 0
        if e.value.kind.head? && @@los.marked?(page) && !@@los.atomic?(page)
          start = @@los.page_address(page)
          yield start, start + (count.to_u64 << PAGE_SHIFT)
        end
        page &+= e.value.kind.head? || e.value.kind.free? ? count : 1_u32
      end
      @@huge.each_object do |s|
        if s.value.flags & HugeSlot::MARKED != 0 && s.value.flags & HugeSlot::ATOMIC == 0
          start = Pointer(UInt8).new(s.value.start)
          yield start, start + s.value.size
        end
      end
    end

    # A full mark stack drops entries, but only of objects already marked:
    # scanning every marked object again finds what they led to. Repeats
    # until nothing is dropped; each repeat has marked more than the last.
    def self.recover_mark_overflow : Nil
      while Markers.take_overflow
        @@stats.mark_overflows &+= 1
        each_marked_pointerful do |start, stop|
          stack = Markers.main_stack
          stack.value.push!(ScanRange.new(start, stop))
          drain(stack, false)
        end
      end
    end

    def self.count_cycle_visits(objects : UInt64) : Nil
      @@stats.cycle_visits &+= objects
    end

    @@verify_reports = uninitialized Int32

    private def self.committed?(address : UInt64) : Bool
      if address &- @@heap_start < @@los_offset
        @@space.granule(Pointer(UInt8).new(address)) >> BLOCK_GRANULE_SHIFT < @@space.high_water
      elsif address &- @@heap_start < @@huge_offset
        (address &- @@heap_start &- @@los_offset) >> PAGE_SHIFT < @@los.top
      else
        !@@huge.find(address).null?
      end
    end

    private def self.verify_object(start : UInt8*, stop : UInt8*) : Nil
      p = start.as(UInt64*)
      while p < stop.as(UInt64*)
        value = p.value
        if in_heap?(value) && value != @@heap_start && committed?(value)
          problem = if !heap_pointer?(value)
                      "dangling"
                    elsif !live?(value)
                      "unmarked"
                    end
          if problem && @@verify_reports < 20
            LibC.dprintf(2, "GC verify: %s pointer 0x%llx at %p (offset %lld in object %p..%p)\n",
              problem, value, p, p.as(UInt8*) - start, start, stop)
            describe(p.address)
            describe(value)
          end
          @@verify_reports += 1 if problem
        end
        p += 1
      end
    end

    def self.describe(address : UInt64) : Nil
      unless in_heap?(address)
        LibC.dprintf(2, "%p: not in heap\n", address)
        return
      end
      if address &- @@heap_start < @@los_offset
        g = @@space.granule(Pointer(UInt8).new(address))
        block = (g >> BLOCK_GRANULE_SHIFT).to_u32!
        if block >= @@space.high_water
          LibC.dprintf(2, "%p: block %u beyond the high water mark %u\n", address, block, @@space.high_water)
          return
        end
        inf = @@space.info(block)
        start, stop = @@space.find_object(address)
        LibC.dprintf(2, "%p: block %u state %d atomic %d dirty %d live %u holes %u, granule %llu (start %d end %d mark %d), object %lld..%lld\n",
          address, block, inf.value.state.value.to_i32, inf.value.atomic? ? 1 : 0, inf.value.dirty? ? 1 : 0, inf.value.live_granules.to_u32, inf.value.hole_granules.to_u32,
          g & BLOCK_GRANULE_MASK, @@space.starts.set?(g) ? 1 : 0, @@space.ends.set?(g) ? 1 : 0, @@space.marks.set?(g) ? 1 : 0,
          start < 0 ? -1_i64 : start & BLOCK_GRANULE_MASK, stop < 0 ? -1_i64 : stop & BLOCK_GRANULE_MASK)
      elsif address &- @@heap_start < @@huge_offset
        page = @@los.find_object(address)
        LibC.dprintf(2, "%p: los page %u\n", address, page)
      else
        s = @@huge.find(address)
        if s.null?
          LibC.dprintf(2, "%p: huge space, no object\n", address)
        else
          LibC.dprintf(2, "%p: huge object %p size %llu capacity %llu committed %llu dirty %llu flags %d\n", address,
            s.value.start, s.value.size, s.value.capacity, s.value.committed, s.value.dirty, s.value.flags.to_i32)
        end
      end
    end

    def self.monotonic_ns : UInt64
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out ts)
      ts.tv_sec.to_u64! &* 1_000_000_000 &+ ts.tv_nsec.to_u64!
    end
  end
end
