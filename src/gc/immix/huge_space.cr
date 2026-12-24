module GC::Immix
  # A slot of the huge object space: a reserved range that holds one huge
  # object, or none (a free slot, possibly with memory kept for reuse).
  struct HugeSlot
    LIVE   = 1_u8 # holds an object
    MARKED = 2_u8
    ATOMIC = 4_u8
    # has (had) a finalizer or contains a weak link (see `Heap.track_object`)
    TRACKED = 8_u8

    # Address of the object (the slot is aligned to its size, the object
    # starts at a color, see `HugeSpace#add_slot`).
    property start : UInt64
    # Bytes from the start to the end of the slot: the object can grow in
    # place up to this size.
    property capacity : UInt64
    # The object's size (0 in a free slot): the extent that pointers resolve
    # to, and that is scanned.
    property size : UInt64
    # Bytes from the start that are committed (readable and writable).
    property committed : UInt64
    # Bytes from the start that may be resident and non-zero; past them the
    # slot reads as zero.
    property dirty : UInt64
    property flags : UInt8
    # Aging collections (see `DISCARD_INTERVAL`) that a free slot's memory,
    # or the room past a live object, stayed unused.
    property age : UInt8
    # Size class (the slot has `HugeSpace::MIN_CAPACITY << size_class`
    # bytes).
    property size_class : UInt8
    # Next free slot of the same class, as index + 1 (0 = none).
    property next : UInt32

    def initialize
      @start = @capacity = @size = @committed = @dirty = 0_u64
      @flags = @age = @size_class = 0_u8
      @next = 0_u32
    end
  end

  # The huge object space: objects of at least `HUGE_OBJECT_SIZE`, each in
  # its own slot of reserved address space (power of two, >= `HUGE_SLACK`
  # times the object's size, aligned to its size). Growing within a slot only
  # commits memory (nothing moves or copies); past it, the object moves to a
  # bigger slot (`OS.move` where the OS can, else `Heap` copies it). Part of the heap
  # reservation, so `Heap.in_heap?` stays one compare. Slots are never given
  # back: a freed slot keeps its memory for reuse until it ages or exceeds
  # the budget (see `trim`), then is discarded.
  struct HugeSpace
    CHUNK_SHIFT = 21 # one table entry per huge page
    # Memory kept in free slots is trimmed to the next collection's budget,
    # but not below this: discarding a slot the next buffer would reuse makes
    # it fault in again.
    MIN_CACHE = 64_u64 << 20
    # Smallest slot: room for a `HUGE_OBJECT_SIZE` object to grow `HUGE_SLACK`
    # times. (A literal: computed constants initialize lazily, which allocates.)
    MIN_CAPACITY = 8_u64 << 20
    CLASSES      = 32
    MAX_SLOTS    = 1 << 22

    getter base : UInt8*
    getter size : UInt64
    @top : UInt64 # bytes of the space handed out to slots
    @slots : Region
    @count : UInt32
    @table : Region
    @free_heads : StaticArray(UInt32, CLASSES)
    @huge_pages : Bool
    # Sum of `dirty` over all slots (resident memory, as far as we know).
    getter dirty_bytes : UInt64
    # Sum of `dirty` over free slots (memory kept for reuse).
    getter cached_bytes : UInt64
    # Bytes of live atomic objects after the last sweep.
    getter atomic_live_bytes : UInt64

    def initialize
      @base = Pointer(UInt8).null
      @size = @top = 0_u64
      @slots = Region.new
      @count = 0_u32
      @table = Region.new
      @free_heads = StaticArray(UInt32, CLASSES).new(0_u32)
      @huge_pages = false
      @dirty_bytes = @cached_bytes = @atomic_live_bytes = 0_u64
    end

    # Sets the space up on the reserved range [*base*, *base* + *size*),
    # aligned to `MIN_CAPACITY`.
    def setup(base : UInt8*, size : UInt64, huge_pages : Bool = false) : Bool
      initialize
      return false unless base.address.divisible_by?(MIN_CAPACITY)
      @base = base
      @size = size
      # the first slot's worth is never used: the base is in this struct,
      # which is static data, scanned as a root (like Immix block 0)
      @top = MIN_CAPACITY
      @huge_pages = huge_pages
      OS.use_huge_pages(base, size) if huge_pages
      # `find` reads the table up to the top, so its skipped start too
      @slots.reserve(HugeSpace.max_slots(size) &* sizeof(HugeSlot)) &&
        @table.reserve((size >> CHUNK_SHIFT) &* sizeof(UInt32)) &&
        @table.commit((@top >> CHUNK_SHIFT) &* sizeof(UInt32))
    end

    # Every slot takes at least `MIN_CAPACITY` of the space.
    def self.max_slots(size : UInt64) : UInt64
      Math.min(size.unsafe_div(MIN_CAPACITY), MAX_SLOTS.to_u64)
    end

    # The bytes a space of *size* bytes reserves besides it.
    def self.metadata_bytes(size : UInt64) : UInt64
      max_slots(size) &* sizeof(HugeSlot) &+ (size >> CHUNK_SHIFT) &* sizeof(UInt32)
    end

    # Whether an empty space has a slot for an object of *size* bytes: slots
    # are aligned to their size, and the first is never used.
    def fits?(size : UInt64) : Bool
      cls = HugeSpace.size_class(size)
      cls >= 0 && (MIN_CAPACITY << cls) <= @size.unsafe_div(2)
    end

    @[AlwaysInline]
    def slot(index : UInt32) : HugeSlot*
      @slots.base.as(HugeSlot*) + index
    end

    # The address of the table entry for *offset* in the space (for
    # prefetching: it may be unmapped).
    @[AlwaysInline]
    def entry_address(offset : UInt64) : Void*
      (@table.base.as(UInt32*) + (offset >> CHUNK_SHIFT)).as(Void*)
    end

    @[AlwaysInline]
    def find(address : UInt64) : HugeSlot*
      offset = address &- @base.address
      return Pointer(HugeSlot).null unless offset < @top
      index = (@table.base.as(UInt32*) + (offset >> CHUNK_SHIFT)).value
      return Pointer(HugeSlot).null if index == 0
      s = slot(index &- 1)
      if s.value.flags & HugeSlot::LIVE != 0 && address &- s.value.start < s.value.size
        s
      else
        Pointer(HugeSlot).null
      end
    end

    # Marks the object in *s*; false if already marked. Safe against
    # concurrent markers.
    @[AlwaysInline]
    def mark(s : HugeSlot*) : Bool
      flags = pointerof(s.value.@flags)
      return false if Atomics.load_relaxed(flags) & HugeSlot::MARKED != 0
      Atomics.or(flags, HugeSlot::MARKED) & HugeSlot::MARKED == 0
    end

    # The bytes an object of *size* bytes takes (whole huge pages), or 0 if
    # rounding would overflow (zero is not a valid huge object size).
    def self.object_size(size : UInt64) : UInt64
      return 0_u64 if size > UInt64::MAX &- (HUGE_PAGE_SIZE.to_u64 &- 1)
      Immix.align_up(size, HUGE_PAGE_SIZE.to_u64)
    end

    # The slot class for *size*, or -1 if `HUGE_SLACK * size` overflows or no
    # class is large enough.
    def self.size_class(size : UInt64) : Int32
      return -1 if size > UInt64::MAX.unsafe_div(HUGE_SLACK.to_u64)
      wanted = size &* HUGE_SLACK.to_u64
      cls = 0
      while cls < CLASSES && (MIN_CAPACITY << cls) < wanted
        cls += 1
      end
      cls == CLASSES ? -1 : cls
    end

    # Allocates an object of *size* bytes (a multiple of `HUGE_PAGE_SIZE`)
    # without clearing it: returns its slot and how many bytes from its start
    # may be non-zero. The slot is null if the space is exhausted or the *limit*
    # of resident bytes (0 = none) would be exceeded. The object is atomic until
    # `scan` is called.
    def alloc(size : UInt64, limit : UInt64) : {HugeSlot*, UInt64}
      s = take(size, limit)
      return {s, 0_u64} if s.null?
      s.value.flags = HugeSlot::LIVE | HugeSlot::ATOMIC
      s.value.size = size
      s.value.age = 0_u8
      dirty = Math.min(s.value.dirty, size)
      set_dirty(s, Math.max(s.value.dirty, size))
      {s, dirty}
    end

    # Makes the object in *s* pointerful (see `LargeObjectSpace#scan`).
    def scan(s : HugeSlot*) : Nil
      s.value.flags = s.value.flags & ~HugeSlot::ATOMIC
    end

    # Grows the object in *s* in place to *size* bytes (a multiple of
    # `HUGE_PAGE_SIZE`). Returns whether that fits its slot (and the *limit*),
    # and how many bytes of the growth, from its start, may be non-zero.
    def try_grow(s : HugeSlot*, size : UInt64, limit : UInt64) : {Bool, UInt64}
      return {false, 0_u64} if size == 0
      old = s.value.size
      return {true, 0_u64} if size <= old
      return {false, 0_u64} if size > s.value.capacity
      return {false, 0_u64} unless within_limit?(s, size, limit)
      return {false, 0_u64} unless commit(s, size)
      dirty = Math.max(Math.min(s.value.dirty, size), old) &- old
      s.value.size = size
      s.value.age = 0_u8
      set_dirty(s, Math.max(s.value.dirty, size))
      {true, dirty}
    end

    # Moves the object in *s* to a slot for *size* bytes by moving its pages
    # (`OS.can_move?` must be true) and frees *s*. Returns the new slot and how
    # many bytes of the growth may be non-zero; the slot is null if there is
    # none (the object then stays put).
    def relocate(s : HugeSlot*, size : UInt64, limit : UInt64) : {HugeSlot*, UInt64}
      old = s.value.size
      target = take(size, limit)
      return {target, 0_u64} if target.null?
      target.value.flags = s.value.flags & ~(HugeSlot::MARKED | HugeSlot::TRACKED)
      target.value.size = size
      target.value.age = 0_u8

      from = Pointer(UInt8).new(s.value.start)
      to = Pointer(UInt8).new(target.value.start)
      target_dirty = target.value.dirty
      if target_dirty > 0 && size &+ old <= target.value.capacity
        # The target's memory is resident: exchange it with the object's
        # pages instead of letting the move drop it, so the old slot stays
        # resident too (moved-from memory reads as zero and faults back in
        # on reuse).
        OS.swap(from, to, to + size, old)
        # the scratch range is mapped
        target.value.committed = Math.max(target.value.committed, size &+ old)
        # the old slot has the target's pages, as far as they were dirty
        set_dirty(s, Math.min(target_dirty, old)) if s.value.dirty <= old
      else
        OS.move(from, to, old)
        # the moved-from range reads as zero
        set_dirty(s, 0_u64) if s.value.dirty <= old
      end
      set_dirty(target, Math.max(target_dirty, size))

      # (no poisoning: the memory isn't the object's any more)
      free(s, poison: false)
      {target, Math.max(Math.min(target_dirty, size), old) &- old}
    end

    # Frees the object in *s*: the slot keeps its memory for reuse.
    def free(s : HugeSlot*, poison : Bool = true) : Nil
      Debug.poison(Pointer(UInt8).new(s.value.start), s.value.size) if poison
      s.value.flags = 0_u8
      s.value.size = 0_u64
      s.value.age = 0_u8
      @cached_bytes &+= s.value.dirty
      push_free(s)
    end

    def sweep : UInt64
      live = 0_u64
      @atomic_live_bytes = 0_u64
      i = 0_u32
      while i < @count
        s = slot(i)
        flags = s.value.flags
        if flags & HugeSlot::LIVE != 0
          if flags & HugeSlot::MARKED != 0
            s.value.flags = flags & ~HugeSlot::MARKED
            live &+= s.value.size
            @atomic_live_bytes &+= s.value.size if flags & HugeSlot::ATOMIC != 0
          else
            free(s)
          end
        end
        i &+= 1
      end
      live
    end

    # Discards memory kept for reuse that stayed unused for `DISCARD_AGE`
    # aging collections (if *aging*), and as much more as needed to stay
    # within *budget* bytes (the allocation volume until the next collection)
    # or `MIN_CACHE`. With *release*, discards all of it.
    def trim(budget : UInt64, aging : Bool, release : Bool = false) : Nil
      budget = Math.max(budget, MIN_CACHE)
      i = 0_u32
      while i < @count
        s = slot(i)
        room = s.value.dirty &- s.value.size # past the object (all if free)
        if room > 0 && release
          discard(s)
        elsif room > 0 && aging
          age = s.value.age
          age &+= 1 if age < UInt8::MAX
          s.value.age = age
          discard(s) if age >= DISCARD_AGE
        end
        i &+= 1
      end
      # over budget: discard the biggest classes first (least likely to be
      # reused)
      cls = CLASSES
      while @cached_bytes > budget && cls > 0
        cls -= 1
        link = @free_heads[cls]
        while link != 0 && @cached_bytes > budget
          s = slot(link &- 1)
          link = s.value.next
          discard(s) if s.value.dirty > 0
        end
      end
    end

    def verify : Nil
      i = 0_u32
      cached = dirty = 0_u64
      while i < @count
        s = slot(i)
        f = s.value.flags
        Debug.fatal("verify: huge slot %u still marked", i) if f & HugeSlot::MARKED != 0
        if f & HugeSlot::LIVE != 0
          unless s.value.size <= s.value.committed && s.value.size <= s.value.dirty && s.value.committed <= s.value.capacity
            Debug.fatal("verify: huge slot %u: size %llu committed %llu dirty %llu capacity %llu", i,
              s.value.size, s.value.committed, s.value.dirty, s.value.capacity)
          end
        else
          Debug.fatal("verify: free huge slot %u has size %llu", i, s.value.size) if s.value.size != 0
          cached &+= s.value.dirty
        end
        dirty &+= s.value.dirty
        i &+= 1
      end
      Debug.fatal("verify: huge cached %llu, counted %llu", @cached_bytes, cached) if cached != @cached_bytes
      Debug.fatal("verify: huge dirty %llu, counted %llu", @dirty_bytes, dirty) if dirty != @dirty_bytes
    end

    def each_object(&) : Nil
      i = 0_u32
      while i < @count
        s = slot(i)
        yield s if s.value.flags & HugeSlot::LIVE != 0
        i &+= 1
      end
    end

    # Takes a slot for an object of *size* bytes with at least *size* bytes
    # committed: preferably a free one whose memory is still resident (no page
    # faults), of the right class or bigger (the rest is room to grow); then
    # a same-class free slot regardless of residency; else a new one. Returns
    # null if the size class is invalid or the reservation limit is reached.
    private def take(size : UInt64, limit : UInt64) : HugeSlot*
      return Pointer(HugeSlot).null if size == 0
      cls = HugeSpace.size_class(size)
      return Pointer(HugeSlot).null if cls < 0
      s = Pointer(HugeSlot).null
      c = cls
      while c < CLASSES && s.null?
        link = @free_heads[c]
        while link != 0
          candidate = slot(link &- 1)
          if candidate.value.dirty >= size && candidate.value.capacity >= size
            s = candidate
            break
          end
          link = candidate.value.next
        end
        c &+= 1
      end
      if s.null?
        link = @free_heads[cls]
        s = slot(link &- 1) if link != 0
      end
      if s.null?
        s = new_slot(cls)
        return s if s.null?
      else
        unlink_free(s)
        @cached_bytes &-= s.value.dirty
      end
      unless within_limit?(s, size, limit) && commit(s, size)
        free(s, poison: false)
        return Pointer(HugeSlot).null
      end
      s
    end

    private def within_limit?(s : HugeSlot*, size : UInt64, limit : UInt64) : Bool
      return true if limit == 0 || size <= s.value.dirty
      @dirty_bytes &+ (size &- s.value.dirty) <= limit
    end

    private def commit(s : HugeSlot*, size : UInt64) : Bool
      committed = s.value.committed
      return true if size <= committed
      return false unless OS.commit(Pointer(UInt8).new(s.value.start &+ committed), size &- committed)
      s.value.committed = size
      true
    end

    # Returns the memory past the object in *s* (all of it if free) to the
    # OS; it reads as zero.
    private def discard(s : HugeSlot*) : Nil
      keep = s.value.size
      return unless s.value.dirty > keep
      stop = OS::DECOMMITS ? s.value.committed : s.value.dirty
      return unless OS.decommit(Pointer(UInt8).new(s.value.start &+ keep), stop &- keep)
      s.value.committed = keep if OS::DECOMMITS
      @cached_bytes &-= s.value.dirty if s.value.flags & HugeSlot::LIVE == 0
      set_dirty(s, keep)
      s.value.age = 0_u8
    end

    private def set_dirty(s : HugeSlot*, dirty : UInt64) : Nil
      @dirty_bytes = @dirty_bytes &- s.value.dirty &+ dirty
      s.value.dirty = dirty
    end

    # A new slot of class *cls*, carved from the unused part of the space;
    # the part skipped to align it becomes free slots of smaller classes.
    private def new_slot(cls : Int32) : HugeSlot*
      capacity = MIN_CAPACITY << cls
      start = Immix.align_up(@top, capacity)
      return Pointer(HugeSlot).null if start &+ capacity > @size
      while @top < start
        c = cls &- 1
        while c > 0 && (!@top.divisible_by?(MIN_CAPACITY << c) || @top &+ (MIN_CAPACITY << c) > start)
          c &-= 1
        end
        gap = add_slot(@top, c)
        return Pointer(HugeSlot).null if gap.null?
        push_free(gap)
      end
      add_slot(start, cls)
    end

    # Records a slot of class *cls* at *offset* (which must be `@top`).
    private def add_slot(offset : UInt64, cls : Int32) : HugeSlot*
      capacity = MIN_CAPACITY << cls
      return Pointer(HugeSlot).null if @count >= MAX_SLOTS
      return Pointer(HugeSlot).null unless @slots.commit((@count.to_u64 &+ 1) &* sizeof(HugeSlot))
      first = offset >> CHUNK_SHIFT
      chunks = capacity >> CHUNK_SHIFT
      return Pointer(HugeSlot).null unless @table.commit((first &+ chunks) &* sizeof(UInt32))
      index = @count
      @count &+= 1
      s = slot(index)
      s.value = HugeSlot.new
      # Objects start at a "color": an offset of whole huge pages (at most a
      # quarter of the slot), varied per slot. Slots are aligned to their
      # size, so objects in big slots would otherwise differ only in high
      # address bits and evict each other from the L1 cache (way predictors
      # tag lines with a hash of address bits).
      steps = (capacity >> 2) >> CHUNK_SHIFT
      color = ((index &* 0x9E3779B9_u32) >> 16).to_u64.unsafe_mod(steps &+ 1)
      s.value.start = @base.address &+ offset &+ (color << CHUNK_SHIFT)
      s.value.capacity = capacity &- (color << CHUNK_SHIFT)
      s.value.size_class = cls.to_u8!
      table = @table.base.as(UInt32*) + first
      i = 0_u64
      while i < chunks
        table[i] = index &+ 1
        i &+= 1
      end
      @top = offset &+ capacity
      s
    end

    private def push_free(s : HugeSlot*) : Nil
      cls = s.value.size_class.to_i32
      s.value.next = @free_heads[cls]
      @free_heads[cls] = index_of(s) &+ 1
    end

    private def unlink_free(s : HugeSlot*) : Nil
      cls = s.value.size_class.to_i32
      target = index_of(s) &+ 1
      if @free_heads[cls] == target
        @free_heads[cls] = s.value.next
        return
      end
      link = @free_heads[cls]
      while link != 0
        p = slot(link &- 1)
        if p.value.next == target
          p.value.next = s.value.next
          return
        end
        link = p.value.next
      end
    end

    private def index_of(s : HugeSlot*) : UInt32
      ((s.address &- @slots.base.address).unsafe_div(sizeof(HugeSlot))).to_u32!
    end
  end
end
