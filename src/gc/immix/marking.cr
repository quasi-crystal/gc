module GC::Immix
  # A marker's stack of objects to scan, in a reserved region outside the
  # heap. The owner can remove the *oldest* entries to give to other markers:
  # in a depth-first traversal those root the largest unexplored subgraphs.
  struct MarkStack
    @region : Region
    @bottom : UInt64
    @top : UInt64
    # Counts of `drain` (`-Dgc_mark_stats`) since `Heap.take_mark_counts`:
    # words scanned and heap pointers found, in all ranges and in pushed
    # root ranges.
    property scanned_words : UInt64
    property found_pointers : UInt64
    property root_words : UInt64
    property root_pointers : UInt64
    # Set when a push found the stack full (see `Heap.recover_mark_overflow`).
    @overflowed : UInt64
    # Pads markers' stacks to separate cache lines (`@top` changes with every
    # push/pop), including the adjacent prefetched line.
    @padding : StaticArray(UInt64, 6)

    def initialize
      @region = Region.new
      @bottom = @top = 0_u64
      @scanned_words = @found_pointers = @root_words = @root_pointers = @overflowed = 0_u64
      @padding = StaticArray(UInt64, 6).new(0_u64)
    end

    def setup(max_bytes : UInt64) : Bool
      initialize
      @region.reserve(max_bytes)
    end

    # False if the stack is full; the entry is then dropped.
    @[AlwaysInline]
    def push(value : ScanRange) : Bool
      top = @top
      if (top &+ 1) &* sizeof(ScanRange) > @region.committed
        return false unless grow
        top = @top
      end
      (@region.base.as(ScanRange*) + top.to_i64!).value = value
      @top = top &+ 1
      true
    end

    # Pushes an entry that must not be lost.
    def push!(value : ScanRange) : Nil
      Debug.fatal("GC mark stack: cannot commit memory") unless push(value)
    end

    # Makes room for one more entry.
    @[NoInline]
    private def grow : Bool
      return true if @region.commit((@top &+ 1) &* sizeof(ScanRange))
      if @bottom > 0
        compact
        return true
      end
      @overflowed = 1_u64
      false
    end

    # Moves the entries down over those taken from the bottom.
    private def compact : Nil
      entries = @region.base.as(ScanRange*)
      LibGCImmix.memmove(entries.as(Void*), (entries + @bottom).as(Void*), size &* sizeof(ScanRange))
      @top = size
      @bottom = 0_u64
    end

    # Whether the stack overflowed since the last call.
    def take_overflow : Bool
      overflowed = @overflowed != 0
      @overflowed = 0_u64
      overflowed
    end

    @[AlwaysInline]
    def empty? : Bool
      @top == @bottom
    end

    @[AlwaysInline]
    def size : UInt64
      @top &- @bottom
    end

    # Pops the newest entry; the stack must not be empty.
    @[AlwaysInline]
    def pop : ScanRange
      top = @top &- 1
      value = (@region.base.as(ScanRange*) + top.to_i64!).value
      top = @bottom = 0_u64 if top == @bottom
      @top = top
      value
    end

    # Removes the *n* oldest entries (at most `size`), yielding each.
    def take_oldest(n : UInt64, & : ScanRange ->) : Nil
      entries = @region.base.as(ScanRange*)
      stop = Math.min(@bottom &+ n, @top)
      while @bottom < stop
        yield entries[@bottom]
        @bottom &+= 1
      end
      if @bottom == @top
        @bottom = @top = 0_u64
      elsif @bottom > size && @bottom >= 4096
        # the unused space below the entries exceeds their size: move them
        # down (amortized constant cost per entry)
        compact
      end
    end

    def clear : Nil
      @bottom = @top = 0_u64
    end
  end

  module Heap
    def self.scan_range(start : UInt8*, stop : UInt8*) : Nil
      stack = Markers.main_stack
      p = Pointer(UInt64).new(Immix.align_up(start.address, WORD_SIZE.to_u64))
      last = stop.as(UInt64*)
      while p + 1 <= last
        mark_word(stack, p.value)
        p += 1
      end
    end

    # Scans the stack of running code, with its registers spilled to it (see
    # `mark_running_word`).
    def self.scan_running_stack(start : UInt8*, stop : UInt8*) : Nil
      stack = Markers.main_stack
      p = Pointer(UInt64).new(Immix.align_up(start.address, WORD_SIZE.to_u64))
      last = stop.as(UInt64*)
      while p + 1 <= last
        mark_running_word(stack, p.value)
        p += 1
      end
    end

    # Set in the start address of a pushed range (which is aligned to words) that
    # is the stack of running code.
    RUNNING = 1_u64

    # Pushes `[start, stop)` onto the mark stack, to be scanned like an object
    # in chunks idle markers can take (parallel root scanning). The memory
    # must stay mapped and unchanged until marking ends. *running*: it is the
    # stack of running code.
    def self.push_range(start : UInt8*, stop : UInt8*, running : Bool = false) : Nil
      first = Pointer(UInt8).new(Immix.align_up(start.address, WORD_SIZE.to_u64))
      last = Pointer(UInt8).new(stop.address & ~(WORD_SIZE.to_u64 &- 1))
      return unless first < last
      # roots would be lost if dropped: scan them now if the stack is full
      tagged = running ? first + RUNNING : first
      unless Markers.main_stack.value.push(ScanRange.new(tagged, last))
        running ? scan_running_stack(first, last) : scan_range(first, last)
      end
      @@stats.pushed_bytes &+= (last - first).to_u64!
      {% if flag?(:gc_mark_stats) %}
        # time a scan of the range alone, without marking: what scanning costs
        # on its own (it warms the cache for `drain`, lowering mark times)
        t0 = Heap.monotonic_ns
        p = first.as(UInt64*)
        found = 0_u64
        while p < last.as(UInt64*)
          found &+= 1 if p.value &- @@heap_start < @@heap_size
          p += 1
        end
        @@pushed_scan_ns &+= Heap.monotonic_ns &- t0
        @@pushed_found &+= found
      {% end %}
    end

    LAZY_ROOT_FIBER_STACK  = 1_u64
    LAZY_ROOT_OTHER_THREAD = 2_u64
    LAZY_ROOT_DIRECT_SCAN  = 3_u64

    # Scans `[start, stop)` eagerly, or pushes it for parallel scanning when
    # several markers take part and lazy roots are enabled for *kind*. A
    # pushed range must stay mapped and unchanged until marking ends (the
    # sweep runs after marking); ranges the collector may write while marking
    # stay eager.
    def self.scan_root_range(start : UInt8*, stop : UInt8*, kind : UInt64) : Nil
      if @@options.lazy_roots >= kind && Markers.phase_markers > 1
        push_range(start, stop)
      else
        @@stats.pushed_bytes &+= (stop - start).to_u64!
        scan_range(start, stop)
      end
    end

    # Scans or pushes the stack of a stopped thread, like `scan_root_range`.
    def self.scan_thread_stack(start : UInt8*, stop : UInt8*) : Nil
      if @@options.lazy_roots >= LAZY_ROOT_OTHER_THREAD && Markers.phase_markers > 1
        push_range(start, stop, running: true)
      else
        @@stats.pushed_bytes &+= (stop - start).to_u64!
        scan_running_stack(start, stop)
      end
    end

    # Time spent in, and heap pointers found by, the dry scans of pushed
    # ranges (`-Dgc_mark_stats`) since the last collection.
    @@pushed_scan_ns = uninitialized UInt64
    @@pushed_found = uninitialized UInt64

    def self.take_pushed_scan : {UInt64, UInt64}
      r = {@@pushed_scan_ns, @@pushed_found}
      @@pushed_scan_ns = @@pushed_found = 0_u64
      r
    end

    def self.mark_word(value : UInt64) : Nil
      mark_word(Markers.main_stack, value)
    end

    # Marks the object *value* points into, if any, and pushes it onto *stack*
    # if it has to be scanned and wasn't marked before.
    @[AlwaysInline]
    def self.mark_word(stack : MarkStack* | TracedObjects*, value : UInt64) : Nil
      offset = value &- @@heap_start
      mark_offset(stack, offset) if offset < @@heap_size
    end

    # `mark_word` for a pointer to heap offset *offset*.
    @[AlwaysInline]
    private def self.mark_offset(stack : MarkStack* | TracedObjects*, offset : UInt64) : Nil
      if offset < @@los_offset
        mark_small_object(stack, offset)
      else
        mark_large_object(stack, @@heap_start &+ offset)
      end
    end

    # Marks what a word of running code refers to (of the stacks and registers of
    # threads): the object it points into, and the one that ends exactly there.
    # An optimized loop may hold nothing but a pointer just past the object it
    # walks. Where another object starts at that address, there is no telling
    # which of the two is meant. Every object ends on a granule boundary: a
    # requested size that isn't a multiple of the granule (or page) size leaves
    # its end inside the object.
    #
    # Heap objects and static data hold what the program stored, not what the
    # compiler derived, so there such a pointer doesn't keep the object alive. Nor
    # does it on the stack of a suspended fiber, which is a gap: a loop may hold
    # nothing else across a fiber switch. No compiled code was seen to do so, and
    # closing the gap cost `fibers` 12-16% cycles: allocated back to back, most
    # objects end where another one starts, and get retained by its references.
    @[AlwaysInline]
    private def self.mark_running_word(stack : MarkStack*, value : UInt64) : Nil
      # one compare for most words; the last object may end where the heap does
      return if value &- @@heap_start > @@heap_size
      mark_word(stack, value)
      mark_word(stack, value &- 1) if value & (GRANULE_SIZE.to_u64 &- 1) == 0
    end

    # Resolves an object and its scannable extent without consulting or changing
    # mark bits. A null stop denotes an atomic object; a zero base is invalid.
    def self.finalizer_object(value : UInt64) : FinalizerObject
      invalid = FinalizerObject.new(0_u64, Pointer(UInt8).null, Pointer(UInt8).null)
      offset = value &- @@heap_start
      return invalid unless offset < @@heap_size
      if offset < @@los_offset
        start, stop = @@space.find_object(value)
        return invalid if start < 0
        first = start.to_u64!
        base = @@space.granule_address(first)
        stop_pointer = @@space.atomic_block?(first) ? Pointer(UInt8).null : @@space.granule_address(stop.to_u64! &+ 1)
        FinalizerObject.new(base.address, base, stop_pointer)
      elsif offset < @@huge_offset
        page = @@los.find_object(value)
        return invalid if page == 0
        base = @@los.page_address(page)
        stop = @@los.atomic?(page) ? Pointer(UInt8).null : base + (@@los.pages(page).to_u64 << PAGE_SHIFT)
        FinalizerObject.new(base.address, base, stop)
      else
        slot = @@huge.find(value)
        return invalid if slot.null?
        base = Pointer(UInt8).new(slot.value.start)
        stop = slot.value.flags & HugeSlot::ATOMIC != 0 ? Pointer(UInt8).null : base + slot.value.size
        FinalizerObject.new(slot.value.start, base, stop)
      end
    end

    # Traces the outgoing closure of a finalizable object without marking the
    # object itself. If a path leads back to the start, the normal edge marking
    # marks it and the caller detects a cycle.
    #
    # Objects are scanned in the order they are found, so the record of them in
    # *traced* is the queue as well: no mark stack, which could overflow. Runs
    # on the collecting thread only (the helper markers are asleep).
    def self.trace_finalizer(address : UInt64, traced : TracedObjects*) : Nil
      object = finalizer_object(address)
      return if object.stop.null?
      # found pointers wait with their metadata prefetched, as in `drain`
      pointer_buffer = uninitialized StaticArray(UInt64, PREFETCH_DISTANCE)
      pointers = pointer_buffer.to_unsafe
      pointer_head = pointer_count = 0_u32
      mask = PREFETCH_DISTANCE.to_u32 &- 1

      queued = traced.value.size
      p = object.start.as(UInt64*)
      stop = object.stop.as(UInt64*)
      loop do
        while p < stop
          value = p.value
          p += 1
          offset = value &- @@heap_start
          next unless offset < @@heap_size
          LibGCImmix.prefetch(metadata_address(offset), 1, 3, 1)
          if pointer_count == PREFETCH_DISTANCE
            mark_word(traced, pointers[pointer_head.to_i64!])
            pointers[pointer_head.to_i64!] = value
            pointer_head = (pointer_head &+ 1) & mask
          else
            pointers[((pointer_head &+ pointer_count) & mask).to_i64!] = value
            pointer_count &+= 1
          end
        end

        if queued == traced.value.size
          while pointer_count > 0
            mark_word(traced, pointers[pointer_head.to_i64!])
            pointer_head = (pointer_head &+ 1) & mask
            pointer_count &-= 1
          end
          break if queued == traced.value.size
        end
        ahead = queued &+ PREFETCH_DISTANCE
        LibGCImmix.prefetch(traced.value[ahead].start, 0, 3, 1) if ahead < traced.value.size
        range = traced.value[queued]
        queued &+= 1
        p = range.start.as(UInt64*)
        stop = range.stop.as(UInt64*)
      end

      unless traced.value.complete?
        # what didn't fit went to the mark stack
        drain(Markers.main_stack, false)
        recover_mark_overflow
      end
    end

    # Marks an object without pushing its scan range. Fast-path callers have
    # already traced the closure; the SCC fallback uses this to pin each object
    # it discovers.
    def self.mark_finalizer_root(address : UInt64) : Nil
      offset = address &- @@heap_start
      return unless offset < @@heap_size
      if offset < @@los_offset
        start, _ = @@space.find_object(address)
        @@space.mark(start.to_u64!) if start >= 0
      elsif offset < @@huge_offset
        page = @@los.find_object(address)
        @@los.mark(page) if page != 0
      else
        slot = @@huge.find(address)
        @@huge.mark(slot) unless slot.null?
      end
    end

    # Marks the object containing heap offset *offset*; written against the
    # bitmap group of the object's start (the innermost code of marking).
    @[AlwaysInline]
    private def self.mark_small_object(stack : MarkStack* | TracedObjects*, offset : UInt64) : Nil
      g = offset >> GRANULE_SHIFT
      return if (g >> BLOCK_GRANULE_SHIFT) >= @@space.high_water
      group = @@space.bits_address(g)
      s = g
      if group.value & (1_u64 << (g & 63)) == 0
        start = @@space.starts.find_prev(g, g & ~(GRANULES_PER_BLOCK.to_u64 &- 1))
        return if start < 0
        s = start.to_u64!
        group = @@space.bits_address(s)
      end
      marks = group + 2
      bit = 1_u64 << (s & 63)
      # Most pointers lead to marked objects: skip finding the end (if *g* is
      # past the end of a marked object, there's nothing to do either).
      return if Atomics.load_relaxed(marks) & bit != 0
      if group[3] != 0
        # atomic, so not scanned: the end only matters to check an interior
        # pointer
        return if s != g && @@space.find_end(s, g) < 0
        Atomics.or(marks, bit)
        return
      end
      stop = @@space.find_end(s, g)
      return if stop < 0
      # If another marker marks the object just now, both scan it: harmless, rare,
      # and cheaper than finding out who was first (a compare-and-swap loop).
      Atomics.or(marks, bit)
      stack.value.push(ScanRange.new(
        Pointer(UInt8).new(@@heap_start &+ (s << GRANULE_SHIFT)),
        Pointer(UInt8).new(@@heap_start &+ ((stop.to_u64! &+ 1) << GRANULE_SHIFT))))
    end

    private def self.mark_large_object(stack : MarkStack* | TracedObjects*, value : UInt64) : Nil
      if value &- @@heap_start >= @@huge_offset
        mark_huge_object(stack, value)
        return
      end
      page = @@los.find_object(value)
      return if page == 0
      return unless @@los.mark(page)
      unless @@los.atomic?(page)
        start = @@los.page_address(page)
        stack.value.push(ScanRange.new(start, start + (@@los.pages(page).to_u64 << PAGE_SHIFT)))
      end
    end

    private def self.mark_huge_object(stack : MarkStack* | TracedObjects*, value : UInt64) : Nil
      s = @@huge.find(value)
      return if s.null?
      return unless @@huge.mark(s)
      if s.value.flags & HugeSlot::ATOMIC == 0
        start = Pointer(UInt8).new(s.value.start)
        stack.value.push(ScanRange.new(start, start + s.value.size))
      end
    end

    # Objects popped from the mark stack wait in a FIFO of this many entries
    # (memory prefetched) before being scanned; found heap pointers likewise
    # wait with their metadata prefetched before being marked.
    # Must be a power of two: used as a ring-buffer mask (`& (PREFETCH_DISTANCE - 1)`).
    PREFETCH_DISTANCE = 8

    # How much of an object is prefetched.
    PREFETCH_BYTES = 256

    # Objects larger than this are scanned in chunks of this size; the rest
    # goes back onto the mark stack, where other markers can take it.
    SCAN_CHUNK_SIZE = 32 << 10

    def self.drain : Nil
      Markers.drain
    end

    # Scans a pushed root range directly (`GC_LAZY_ROOTS` mode 3), without the
    # pointer FIFO and metadata prefetches root ranges barely benefit from
    # (most words aren't heap pointers). Only for ranges outside the heap. Always
    # used for the stacks of running code (see `mark_running_word`).
    private def self.scan_root_words(stack : MarkStack*, range : ScanRange) : Nil
      running = range.start.address & RUNNING != 0
      start = Pointer(UInt64).new(range.start.address & ~RUNNING)
      stop = range.stop.as(UInt64*)
      found = 0_u64 # (counted with -Dgc_mark_stats)
      p = start
      # a loop of its own: fibers' stacks shouldn't pay for this
      if running
        while p < stop
          {% if flag?(:gc_mark_stats) %}
            found &+= 1 if p.value &- @@heap_start < @@heap_size
          {% end %}
          mark_running_word(stack, p.value)
          p += 1
        end
      end
      while p < stop
        value = p.value
        p += 1
        {% if flag?(:gc_mark_stats) %}
          found &+= 1 if value &- @@heap_start < @@heap_size
        {% end %}
        mark_word(stack, value)
      end
      {% if flag?(:gc_mark_stats) %}
        words = (stop.address &- start.address) >> 3
        stack.value.scanned_words = stack.value.scanned_words &+ words
        stack.value.found_pointers = stack.value.found_pointers &+ found
        stack.value.root_words = stack.value.root_words &+ words
        stack.value.root_pointers = stack.value.root_pointers &+ found
      {% end %}
    end

    # Scans objects on *stack* until it is empty; with *share*, gives work to
    # idle markers (see `Markers`).
    def self.drain(stack : MarkStack*, share : Bool) : Nil
      object_buffer = uninitialized StaticArray(ScanRange, PREFETCH_DISTANCE)
      pointer_buffer = uninitialized StaticArray(UInt64, PREFETCH_DISTANCE)
      objects = object_buffer.to_unsafe
      pointers = pointer_buffer.to_unsafe # (as heap offsets)
      object_head = object_count = 0_u32
      pointer_head = pointer_count = 0_u32
      mask = PREFETCH_DISTANCE.to_u32 &- 1
      heap_start = @@heap_start
      heap_size = @@heap_size
      direct_roots = @@options.lazy_roots >= LAZY_ROOT_DIRECT_SCAN

      loop do
        while object_count < PREFETCH_DISTANCE && !stack.value.empty?
          range = stack.value.pop
          split = range.stop.address &- range.start.address > SCAN_CHUNK_SIZE
          if split
            stack.value.push(ScanRange.new(range.start + SCAN_CHUNK_SIZE, range.stop))
            range = ScanRange.new(range.start, range.start + SCAN_CHUNK_SIZE)
          end
          # the lines the object spans (the hardware prefetches those further on)
          line = range.start
          LibGCImmix.prefetch(line, 0, 3, 1)
          last = Math.min(range.stop - 1, line + PREFETCH_BYTES)
          while (line += CACHE_LINE_SIZE) < last
            LibGCImmix.prefetch(line, 0, 3, 1)
          end
          LibGCImmix.prefetch(last, 0, 3, 1)
          objects[((object_head &+ object_count) & mask).to_i64!] = range
          object_count &+= 1
          # leave the rest on the stack, where it sinks below the objects
          # the chunk references and can be given to other markers
          break if split
        end

        Markers.share(stack) if share && Markers.hungry?(stack)

        if object_count == 0
          break if pointer_count == 0
          while pointer_count > 0
            mark_offset(stack, pointers[pointer_head.to_i64!])
            pointer_head = (pointer_head &+ 1) & mask
            pointer_count &-= 1
          end
          next
        end

        range = objects[object_head.to_i64!]
        object_head = (object_head &+ 1) & mask
        object_count &-= 1

        if range.start.address &- heap_start >= heap_size &&
           (direct_roots || range.start.address & RUNNING != 0)
          scan_root_words(stack, range)
          next
        end

        p = range.start.as(UInt64*)
        stop = range.stop.as(UInt64*)
        found = 0_u64 # (counted with -Dgc_mark_stats)
        while p < stop
          offset = p.value &- heap_start
          p += 1
          next unless offset < heap_size
          {% if flag?(:gc_mark_stats) %}
            found &+= 1
          {% end %}
          LibGCImmix.prefetch(metadata_address(offset), 1, 3, 1)
          if pointer_count == PREFETCH_DISTANCE
            mark_offset(stack, pointers[pointer_head.to_i64!])
            pointers[pointer_head.to_i64!] = offset
            pointer_head = (pointer_head &+ 1) & mask
          else
            pointers[((pointer_head &+ pointer_count) & mask).to_i64!] = offset
            pointer_count &+= 1
          end
        end
        {% if flag?(:gc_mark_stats) %}
          words = (range.stop.address &- range.start.address) >> 3
          stack.value.scanned_words = stack.value.scanned_words &+ words
          stack.value.found_pointers = stack.value.found_pointers &+ found
          unless range.start.address &- heap_start < heap_size
            stack.value.root_words = stack.value.root_words &+ words
            stack.value.root_pointers = stack.value.root_pointers &+ found
          end
        {% end %}
      end
    end

    # Sums and resets the `drain` counts (`-Dgc_mark_stats`).
    def self.take_mark_counts : {UInt64, UInt64, UInt64, UInt64}
      words = found = root_words = root_found = 0_u64
      Markers.count.times do |i|
        s = Markers.stack(i)
        words &+= s.value.scanned_words
        found &+= s.value.found_pointers
        root_words &+= s.value.root_words
        root_found &+= s.value.root_pointers
        s.value.scanned_words = s.value.found_pointers = s.value.root_words = s.value.root_pointers = 0_u64
      end
      {words, found, root_words, root_found}
    end

    # The address of the metadata that resolving and marking the heap
    # offset *offset* reads first (for prefetching; it may be unmapped).
    @[AlwaysInline]
    private def self.metadata_address(offset : UInt64) : Void*
      if offset < @@los_offset
        @@space.bits_address(offset >> GRANULE_SHIFT).as(Void*)
      elsif offset < @@huge_offset
        @@los.entry(((offset &- @@los_offset) >> PAGE_SHIFT).to_u32!).as(Void*)
      else
        @@huge.entry_address(offset &- @@huge_offset)
      end
    end
  end

  # Parallel marking. Marker 0 is the collecting thread; markers 1+ are helper
  # threads (raw pthreads, never registered: they don't allocate, their stacks
  # hold no roots), each with its own mark stack. Work spreads through a shared
  # pool (dry markers become *hungry*; busy ones move half their stack over).
  # Marking claims an object's mark bit atomically; it ends when no marker is
  # active and the pool is empty. Shared state lives in three 128-byte structs
  # aligned in `@@shared`, on no cache line with anything else.
  #
  # Between phases helpers sleep on a futex (`Counters#epoch`). A phase doesn't
  # wait for them: each joins when it gets to run, as long as the phase is open,
  # and the collecting thread only waits for those that did (`join`, `close_phase`).
  #
  # When the pool sat next to `Heap.@@heap_start`, which `drain` reads for every
  # pointer, 8 markers marked `live_heap` twice as slowly as 4 (the official
  # compiler happened to put them apart, quasicrystal didn't).
  module Markers
    # Read by busy markers for every scanned object (`hungry?`), written
    # rarely: when a marker runs dry or finds work, and when marking ends.
    struct Polled
      @hungry : Int32
      @done : Int32
      @pool_size : UInt64
      @padding : StaticArray(UInt64, 14)

      def initialize
        @hungry = @done = 0
        @pool_size = 0_u64
        @padding = StaticArray(UInt64, 14).new(0_u64)
      end

      def hungry : Int32*
        pointerof(@hungry)
      end

      def done : Int32*
        pointerof(@done)
      end

      def pool_size : UInt64*
        pointerof(@pool_size)
      end
    end

    # PthreadMutexT is 40 bytes on x86-64 and 48 on aarch64. Keep Pool at
    # 128 bytes on both: 40 + 32 + 4 + 6 words + tail padding there, and
    # 48 + 32 + 4 + 5 words + tail padding on aarch64. The compile-time size
    # assertions turn a padding change that reintroduces overlap into an error.
    POOL_PADDING_WORDS_X86_64  = 6
    POOL_PADDING_WORDS_AARCH64 = 5
    {% if flag?(:aarch64) %}
      alias PoolPadding = StaticArray(UInt64, POOL_PADDING_WORDS_AARCH64)
      {% unless 48 + 32 + 4 + 4 + POOL_PADDING_WORDS_AARCH64 * 8 == 128 %}
        {% raise "Markers::Pool layout must total 128 bytes on aarch64" %}
      {% end %}
    {% else %}
      alias PoolPadding = StaticArray(UInt64, POOL_PADDING_WORDS_X86_64)
      {% unless 40 + 32 + 4 + 4 + POOL_PADDING_WORDS_X86_64 * 8 == 128 %}
        {% raise "Markers::Pool layout must total 128 bytes on x86-64" %}
      {% end %}
    {% end %}

    # The work pool and the number of active markers, under `lock`.
    struct Pool
      @lock : LibC::PthreadMutexT
      @pool : Stack(ScanRange)
      @active : Int32
      @padding : PoolPadding

      def initialize
        @lock = uninitialized LibC::PthreadMutexT
        @pool = Stack(ScanRange).new
        @active = 0
        @padding = PoolPadding.new(0_u64)
      end

      def lock : LibC::PthreadMutexT*
        pointerof(@lock)
      end

      def pool : Stack(ScanRange)*
        pointerof(@pool)
      end

      def active : Int32*
        pointerof(@active)
      end
    end

    # The counters of the sweep phase and of the helpers in a phase,
    # updated atomically by every marker.
    struct Counters
      @sweep_next : UInt32 # next block to claim
      @joined : Int32      # helpers in the current phase, and `OPEN`
      @sweep_live : UInt64 # live granules found
      @epoch : UInt32      # phases started; what idle helpers sleep on
      @padding : StaticArray(UInt32, 27)

      def initialize
        @sweep_next = 0_u32
        @joined = 0
        @sweep_live = 0_u64
        @epoch = 0_u32
        @padding = StaticArray(UInt32, 27).new(0_u32)
      end

      def sweep_next : UInt32*
        pointerof(@sweep_next)
      end

      def joined : Int32*
        pointerof(@joined)
      end

      def epoch : UInt32*
        pointerof(@epoch)
      end

      def sweep_live : UInt64*
        pointerof(@sweep_live)
      end
    end

    # Entries moved to the pool at once (at most).
    SHARE_MAX = 512

    # How often a helper checks for the sweep after marking before it sleeps
    # (about 10 us; waking up takes longer).
    SWEEP_SPINS = 1000

    # Blocks claimed at once by a sweeping thread.
    SWEEP_CHUNK = 32_u32

    # Phase kinds (`@@phase`).
    PHASE_MARK  = 0
    PHASE_SWEEP = 1

    # Set in `Counters#joined` while helpers may join the phase.
    OPEN = 1 << 16

    @@count = uninitialized Int32         # markers available (0 = not initialized)
    @@phase_markers = uninitialized Int32 # markers taking part in the current collection
    class_getter phase_markers, count
    @@workers = uninitialized Int32 # helper threads created
    # one spare entry, to align them (see `stack`)
    @@stacks = uninitialized StaticArray(MarkStack, 33) # MAX_MARKERS + 1

    @@phase = uninitialized Int32
    @@sweep_stop = uninitialized UInt32 # end of the sweep phase's blocks

    # `Polled`, `Pool` and `Counters` (384 bytes), aligned to 128 bytes (see
    # `polled`): 512 bytes leave room for the alignment
    @@shared = uninitialized StaticArray(UInt64, 64)

    # The marker count for the `GC_MARKERS` value *requested* (0: unset).
    def self.default_count(requested : UInt64) : UInt64
      return Math.min(requested, MAX_MARKERS.to_u64) if requested != 0
      count = Math.min(available_cpus, DEFAULT_MAX_MARKERS.to_u64)
      # markers beyond the quota use it up in a burst, and then the whole
      # program waits for the next period
      count = Math.min(count, OS.cpu_quota) if count > 1
      Math.max(count, 1_u64)
    end

    def self.setup(count : UInt64, stack_size : UInt64) : Bool
      @@count = count.to_i32!
      return false unless pool.value.pool.value.setup(stack_size)
      i = 0
      while i < @@count
        return false unless stack(i).value.setup(stack_size)
        i += 1
      end
      true
    end

    # The mark stack of marker *index*. Stacks are padded to 128 bytes so
    # markers don't share cache lines, which needs the array aligned too
    # (unaligned, `live_heap` marked 12% slower with 8 markers).
    @[AlwaysInline]
    def self.stack(index : Int32) : MarkStack*
      base = Immix.align_up(pointerof(@@stacks).address, 128_u64)
      Pointer(MarkStack).new(base) + index
    end

    @[AlwaysInline]
    private def self.shared_base : UInt64
      Immix.align_up(pointerof(@@shared).address, 128_u64)
    end

    @[AlwaysInline]
    def self.polled : Polled*
      Pointer(Polled).new(shared_base)
    end

    @[AlwaysInline]
    def self.pool : Pool*
      Pointer(Pool).new(shared_base &+ sizeof(Polled))
    end

    @[AlwaysInline]
    def self.counters : Counters*
      Pointer(Counters).new(shared_base &+ sizeof(Polled) &+ sizeof(Pool))
    end

    @[AlwaysInline]
    def self.main_stack : MarkStack*
      stack(0)
    end

    private def self.available_cpus : UInt64
      mask = uninitialized StaticArray(UInt64, 16) # 1024 CPUs
      return 1_u64 unless LibGCImmix.sched_getaffinity(0, sizeof(typeof(mask)), mask.to_unsafe.as(Void*)) == 0
      count = 0_u64
      mask.each { |word| count &+= word.popcount.to_u64! }
      count
    end

    # Prepares a collection with *wanted* markers (at most `count`); must be
    # called before the world stops: creating threads takes locks a suspended
    # thread may hold.
    def self.prepare(wanted : Int32) : Nil
      main_stack.value.clear
      while @@workers < wanted - 1
        break unless spawn_worker(@@workers + 1)
        @@workers += 1
      end
      @@phase_markers = Math.min(wanted, @@workers + 1)
    end

    # Called in the child of a `fork`, which has no helper threads (the next
    # parallel collection creates new ones). No phase was running, so nothing
    # they share needs repair.
    def self.forget_workers : Nil
      @@workers = 0
    end

    private def self.spawn_worker(index : Int32) : Bool
      # helpers must not handle signals: block all of them, so the new
      # thread inherits the mask
      all = uninitialized LibC::SigsetT
      old = uninitialized LibC::SigsetT
      LibC.sigfillset(pointerof(all))
      LibC.pthread_sigmask(LibGCImmix::SIG_BLOCK, pointerof(all), pointerof(old))
      thread = uninitialized LibC::PthreadT
      ret = LibC.pthread_create(pointerof(thread), nil, ->(arg : Void*) {
        Markers.worker_main(arg.address.to_i32!)
        Pointer(Void).null
      }, Pointer(Void).new(index.to_u64))
      LibC.pthread_sigmask(LibC::SIG_SETMASK, pointerof(old), nil)
      return false unless ret == 0
      LibC.pthread_detach(thread)
      true
    end

    # :nodoc:
    def self.worker_main(index : Int32) : Nil
      stack = stack(index)
      loop do
        epoch = Atomics.load(counters.value.epoch)
        spins = 0
        if join
          if @@phase == PHASE_SWEEP
            sweep_chunks
          else
            participate(stack, false)
            # the sweep usually follows at once
            spins = SWEEP_SPINS
          end
          # publish this marker's mark bits (or swept blocks) to the
          # collecting thread
          Atomics.sub_release(counters.value.joined, 1)
        end
        while Atomics.load(counters.value.epoch) == epoch
          if spins > 0
            spins -= 1
            Intrinsics.pause
          else
            OS.wait(counters.value.epoch, epoch)
          end
        end
      end
    end

    # Joins the current phase, if it is open and has room for another helper.
    private def self.join : Bool
      joined = counters.value.joined
      loop do
        n = Atomics.load(joined)
        return false if n & OPEN == 0 || n & (OPEN - 1) >= @@phase_markers - 1
        return true if Atomics.cas(joined, n, n + 1)
      end
    end

    def self.drain : Nil
      drain_stacks
      Heap.recover_mark_overflow
    end

    # Whether any marker's stack overflowed since the last call.
    def self.take_overflow : Bool
      overflowed = false
      i = 0
      while i < @@count
        overflowed = true if stack(i).value.take_overflow
        i += 1
      end
      overflowed
    end

    private def self.drain_stacks : Nil
      stack = main_stack
      if @@phase_markers <= 1 || stack.value.empty?
        Heap.drain(stack, false)
        return
      end

      pool.value.active.value = 1
      polled.value.hungry.value = 0
      polled.value.done.value = 0
      polled.value.pool_size.value = 0_u64
      open_phase(PHASE_MARK)
      participate(stack, true)
      close_phase
      Immix.assert pool.value.pool.value.empty?
    end

    # Sweeps the blocks of the Immix space with all markers; the collecting
    # thread first runs the block (sweeping the large object space
    # concurrently). Returns the bytes covered by live objects.
    def self.sweep(space : ImmixSpace*, &) : UInt64
      counters.value.sweep_next.value = 1_u32
      @@sweep_stop = space.value.high_water
      counters.value.sweep_live.value = 0_u64
      # waking the helpers isn't worth it for a few chunks
      parallel = @@phase_markers > 1 && @@sweep_stop > SWEEP_CHUNK &* 4
      open_phase(PHASE_SWEEP) if parallel
      yield
      sweep_chunks
      close_phase if parallel
      counters.value.sweep_live.value << GRANULE_SHIFT
    end

    private def self.sweep_chunks : Nil
      live = 0_u64
      stop = @@sweep_stop
      loop do
        block = Atomics.add(counters.value.sweep_next, SWEEP_CHUNK)
        break if block >= stop
        last = Math.min(block &+ SWEEP_CHUNK, stop)
        while block < last
          live &+= Heap.sweep_block(block)
          block &+= 1
        end
      end
      Atomics.add(counters.value.sweep_live, live)
    end

    # Lets up to `phase_markers - 1` helpers join the phase, whose state must be
    # set up, and wakes them.
    private def self.open_phase(kind : Int32) : Nil
      @@phase = kind
      Atomics.store(counters.value.joined, OPEN)
      Atomics.add(counters.value.epoch, 1_u32)
      OS.wake(counters.value.epoch, @@phase_markers - 1)
    end

    # Keeps further helpers out and waits for those that joined.
    private def self.close_phase : Nil
      Atomics.sub(counters.value.joined, OPEN)
      spins = 0
      until Atomics.load(counters.value.joined) == 0
        spins += 1
        spins < 100 ? Intrinsics.pause : LibC.sched_yield
      end
    end

    # Marks until marking is complete. The collecting thread counts as active
    # from the start; a helper that joins has no work yet.
    private def self.participate(stack : MarkStack*, active : Bool) : Nil
      loop do
        Heap.drain(stack, true) if active
        return unless acquire(stack, active)
        active = true
      end
    end

    @[AlwaysInline]
    def self.hungry?(stack : MarkStack*) : Bool
      state = polled
      Atomics.load_relaxed(state.value.hungry) != 0 &&
        Atomics.load_relaxed(state.value.pool_size) == 0 &&
        stack.value.size >= 2
    end

    # Moves the oldest half of *stack* (at most `SHARE_MAX` entries) to the
    # pool.
    def self.share(stack : MarkStack*) : Nil
      shared = pool
      LibC.pthread_mutex_lock(shared.value.lock)
      n = Math.min(stack.value.size // 2, SHARE_MAX.to_u64)
      work = shared.value.pool
      # a full pool keeps the work where it is
      stack.value.take_oldest(n) { |range| work.value.push(range) } if work.value.room?(n)
      Atomics.store(polled.value.pool_size, work.value.size)
      LibC.pthread_mutex_unlock(shared.value.lock)
    end

    # Moves a fair share of the pool to *stack*; pool lock must be held.
    private def self.take(stack : MarkStack*) : Bool
      work = pool.value.pool
      size = work.value.size
      return false if size == 0
      n = Math.max(size // (polled.value.hungry.value &+ 1).to_u64, 1_u64)
      n.times do |i|
        range = work.value.pop
        if i == 0
          stack.value.push!(range) # the stack is empty
        elsif !stack.value.push(range)
          work.value.push(range)
          break
        end
      end
      Atomics.store(polled.value.pool_size, work.value.size)
      true
    end

    # Waits for work after *stack* ran empty; false when marking is complete.
    # *active*: the marker counts as active until now.
    private def self.acquire(stack : MarkStack*, active : Bool) : Bool
      shared = pool
      state = polled
      count = shared.value.active
      LibC.pthread_mutex_lock(shared.value.lock)
      if take(stack)
        count.value += 1 unless active
        LibC.pthread_mutex_unlock(shared.value.lock)
        return true
      end
      count.value -= 1 if active
      if count.value == 0
        Atomics.store(state.value.done, 1)
        LibC.pthread_mutex_unlock(shared.value.lock)
        return false
      end
      Atomics.store(state.value.hungry, state.value.hungry.value + 1)
      LibC.pthread_mutex_unlock(shared.value.lock)

      spins = 0
      loop do
        return false if Atomics.load(state.value.done) != 0
        if Atomics.load_relaxed(state.value.pool_size) != 0
          LibC.pthread_mutex_lock(shared.value.lock)
          if take(stack)
            count.value += 1
            Atomics.store(state.value.hungry, state.value.hungry.value - 1)
            LibC.pthread_mutex_unlock(shared.value.lock)
            return true
          end
          LibC.pthread_mutex_unlock(shared.value.lock)
        end
        spins += 1
        spins < 100 ? Intrinsics.pause : LibC.sched_yield
      end
    end
  end
end
