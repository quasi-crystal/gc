module GC::Immix
  enum BlockState : UInt8
    # Contains no live object; in a free list (or beyond the high water
    # mark). Its memory may be dirty, see `BlockInfo#dirty`.
    Free
    # Has free granules; in the recyclable list of its kind.
    Recyclable
    # Has (almost) no free granules, or was fully used since the last
    # collection.
    Full
    # Owned by an allocator.
    Active
  end

  # Per-block metadata, stored in a side table indexed by block number.
  struct BlockInfo
    property state : BlockState
    # Whether the block holds pointer-free (`malloc_atomic`) objects only.
    property? atomic : Bool
    # Whether the memory may contain non-zero bytes.
    property? dirty : Bool
    # Granules covered by live objects after the last sweep.
    property live_granules : UInt16
    # Free granules in holes of at least `MIN_HOLE_GRANULES` (those the
    # allocator hands out) after the last sweep, if the block is recyclable.
    property hole_granules : UInt16
    # The class of the block's largest hole, if it is recyclable (see
    # `HOLE_CLASSES`).
    property hole_class : UInt8
    # Number of collections a free block has stayed free, or a recyclable one
    # untouched (saturating).
    property free_age : UInt8
    # Whether memory of the block went back to the OS since it was last used.
    property? discarded : Bool
    # In the first block of a huge page: whether it opted out of huge pages
    # (see `ImmixSpace#advise_huge_page`).
    property? small_pages : Bool
    # Next block in the free/recyclable list, as index + 1 (0 = end).
    property next : UInt32

    def initialize
      @state = BlockState::Free
      @atomic = false
      @dirty = false
      @live_granules = 0_u16
      @hole_granules = 0_u16
      @hole_class = 0_u8
      @free_age = 0_u8
      @discarded = false
      @small_pages = false
      @next = 0_u32
    end
  end

  # Counts the holes of a block while it is swept, from the free granules in its
  # bitmap words, in order. A hole can have any length and span words, so this
  # doesn't look at each: `@run2` has a bit for every granule that is at least the
  # second in its hole, `@run4` for the fourth and later ones, and so on. The bits
  # that the shifts lose come from the word before. (`MIN_HOLE_GRANULES` and
  # `hole_class_granules` must be 2, 4 and 8, checked by a spec.)
  struct HoleCounter
    # All free granules, and those in holes of at least `MIN_HOLE_GRANULES`.
    getter free : UInt32
    getter granules : UInt32

    def initialize
      @free = @granules = 0_u32
      @word = @run2 = @run4 = 0_u64
      @any4 = @any8 = 0_u64
    end

    @[AlwaysInline]
    def add(word : UInt64) : Nil
      run2 = word & (word << 1 | @word >> 63)
      run4 = run2 & (run2 << 2 | @run2 >> 62)
      @any8 |= run4 & (run4 << 4 | @run4 >> 60)
      @any4 |= run4
      @free &+= word.popcount.to_u32!
      # each hole's first granule isn't in `run2`: count it with its second
      second = run2 & ~(run2 << 1 | @run2 >> 63)
      @granules &+= run2.popcount.to_u32! &+ second.popcount.to_u32!
      @word = word
      @run2 = run2
      @run4 = run4
    end

    # The class of the largest hole (see `HOLE_CLASSES`).
    @[AlwaysInline]
    def hole_class : UInt8
      @any8 != 0 ? 0_u8 : @any4 != 0 ? 1_u8 : 2_u8
    end
  end

  # The Immix space: objects up to `MAX_SMALL_OBJECT_SIZE` in 32 KiB blocks,
  # no headers; metadata lives in side tables indexed by address: `starts`/
  # `ends` (one bit per granule: object extents), `marks` (mark bit at an
  # object's first granule; the sweep derives ends, so marking is one atomic
  # bit set). The bitmaps are interleaved (the words for 64 granules of each,
  # plus a `kinds` word, form a 32-byte group), so marking usually touches one
  # cache line of metadata. No line marks: exact extents make holes the gaps
  # between live objects (line granularity would fragment, which a non-moving
  # collector can't undo). Block 0 is never used: the base address never
  # resolves to an object, so the collector's own state retains nothing.
  struct ImmixSpace
    getter base : UInt8*
    @bits : Region
    @infos : Region
    getter max_blocks : UInt32
    getter high_water : UInt32
    # Granules covered by live objects in atomic blocks after the last sweep.
    getter atomic_live_granules : UInt64
    # The address of the bitmap group of address 0, if there were one: that of an
    # object is found without `@base`.
    @bits_bias : UInt64
    @huge_pages : Bool
    @padding : CachePadding
    # Below: what `pop_free` and `pop_recyclable` write.
    getter free_blocks : UInt32
    # Free lists of dirty and clean (zero) blocks, as index + 1 (0 = end).
    @dirty_head : UInt32
    @clean_head : UInt32
    # Recyclable lists per kind (pointerful, atomic) and hole class.
    @recyclable_head : StaticArray(UInt32, 6)
    @padding_after : CachePadding

    def initialize
      @base = Pointer(UInt8).null
      @bits = Region.new
      @infos = Region.new
      @max_blocks = 0_u32
      @high_water = 1_u32
      @atomic_live_granules = 0_u64
      @bits_bias = 0_u64
      @padding = @padding_after = CachePadding.new(0_u64)
      @free_blocks = 0_u32
      @dirty_head = 0_u32
      @clean_head = 0_u32
      @recyclable_head = StaticArray(UInt32, 6).new(0_u32)
      @huge_pages = false
    end

    # Sets up the space at *base* (huge-page aligned). With *huge_pages*, the
    # bitmaps (read for every marked object) are backed by huge pages too.
    def setup(base : UInt8*, size : UInt64, huge_pages : Bool = false) : Bool
      initialize
      @base = base
      @huge_pages = huge_pages
      @max_blocks = (size >> BLOCK_SHIFT).to_u32!
      blocks = @max_blocks.to_u64
      return false unless @infos.reserve(blocks &* sizeof(BlockInfo)) &&
                          @bits.reserve(blocks &* BITMAP_BYTES_PER_BLOCK, HUGE_PAGE_SIZE.to_u64)
      if huge_pages && @bits.reserved > HUGE_PAGE_SIZE
        OS.use_huge_pages(@bits.base + HUGE_PAGE_SIZE, @bits.reserved &- HUGE_PAGE_SIZE)
      end
      Immix.assert base.address & (GRANULE_SIZE &* 64 &- 1) == 0
      @bits_bias = @bits.base.address &- (base.address >> 5)
      # block 0 (never used) must have readable metadata
      @infos.commit(1) && @bits.commit(1)
    end

    @[AlwaysInline]
    def contains?(address : UInt64) : Bool
      address &- @base.address < (@max_blocks.to_u64 << BLOCK_SHIFT)
    end

    @[AlwaysInline]
    def info(block : UInt32) : BlockInfo*
      @infos.base.as(BlockInfo*) + block
    end

    @[AlwaysInline]
    def block_address(block : UInt32) : UInt8*
      @base + (block.to_u64 << BLOCK_SHIFT)
    end

    @[AlwaysInline]
    def granule(address : UInt8*) : UInt64
      (address.address &- @base.address) >> GRANULE_SHIFT
    end

    @[AlwaysInline]
    def granule_address(granule : UInt64) : UInt8*
      @base + (granule << GRANULE_SHIFT)
    end

    BITMAP_BYTES_PER_BLOCK = BITMAP_WORDS_PER_BLOCK * 32

    @[AlwaysInline]
    def bits_address(granule : UInt64) : UInt64*
      @bits.base.as(UInt64*) + ((granule >> 6) << 2)
    end

    @[AlwaysInline]
    def starts : Bitmap
      Bitmap.new(@bits.base.as(UInt64*), 2)
    end

    @[AlwaysInline]
    def ends : Bitmap
      Bitmap.new(@bits.base.as(UInt64*) + 1, 2)
    end

    @[AlwaysInline]
    def marks : Bitmap
      Bitmap.new(@bits.base.as(UInt64*) + 2, 2)
    end

    # One word per bitmap group: 1 in atomic blocks, else 0 (see above).
    @[AlwaysInline]
    def kinds : Bitmap
      Bitmap.new(@bits.base.as(UInt64*) + 3, 2)
    end

    # The granules covered by objects in a bitmap word, from its *starts* and
    # *ends* bits. *carry*/*inside* carry state over from the previous word
    # (both 0 at a block boundary) and are updated for the next. A granule is
    # covered if an odd number of toggles (each start, and after each end)
    # precede it: a prefix XOR of `starts ^ (ends << 1)`.
    @[AlwaysInline]
    def self.covered(starts : UInt64, ends : UInt64, carry : UInt64*, inside : UInt64*) : UInt64
      x = starts ^ ((ends << 1) | carry.value)
      x ^= x << 1
      x ^= x << 2
      x ^= x << 4
      x ^= x << 8
      x ^= x << 16
      x ^= x << 32
      x ^= inside.value
      carry.value = ends >> 63
      inside.value = 0_u64 &- (x >> 63)
      x
    end

    # The ends of the live objects in a bitmap word, from the starts of live
    # objects (*live_starts*) and the ends of all objects (*ends*); *open*
    # carries a live object over from the previous word. Each live start is
    # added to `~ends`: the carry runs up to the object's end. A carry out of
    # the word means the object continues.
    @[AlwaysInline]
    def self.live_ends(live_starts : UInt64, ends : UInt64, open : UInt64*) : UInt64
      a = live_starts | open.value
      sum = a &+ ~ends
      open.value = sum < a ? 1_u64 : 0_u64
      sum & ends
    end

    # Records a newly allocated object at *address*; *size* is a multiple of
    # the granule size.
    #
    # Another thread can `fork` at any point of this, and the child keeps what
    # was written until then. So a start must never be without its end (the
    # object would extend to the end of the next one), while a second end, or an
    # end without a start, is ignored and swept.
    @[AlwaysInline]
    def record(address : UInt8*, size : UInt64) : Nil
      # (each word is read once, before the fence; the space's base is aligned to
      # more than a bitmap word's granules, so the bit numbers don't need it)
      bits = @bits_bias
      first = address.address
      last = first &+ size &- 1
      word = Pointer(UInt64).new(bits &+ ((last >> 5) & ~31_u64) &+ 8)
      word.value |= 1_u64 << ((last >> GRANULE_SHIFT) & 63)
      Atomics.signal_fence
      word = Pointer(UInt64).new(bits &+ ((first >> 5) & ~31_u64))
      word.value |= 1_u64 << ((first >> GRANULE_SHIFT) & 63)
    end

    # Moves the end of an object from granule *last* to *new_last* (in this
    # order, see `record`). Both are inclusive granule indices.
    @[AlwaysInline]
    def extend(last : UInt64, new_last : UInt64) : Nil
      ends.set(new_last)
      Atomics.signal_fence
      ends.clear(last)
    end

    # Clears the bitmap bits of an object's extent (in this order, see
    # `record`). Both *start* and *last* are inclusive granule indices.
    def forget(start : UInt64, last : UInt64) : Nil
      starts.clear(start)
      Atomics.signal_fence
      ends.clear(last)
    end

    # Resolves *address* (possibly interior) to the object's first and last
    # granule, or `{-1, -1}`. Free blocks need no check: their bitmaps are
    # empty (see `sweep_block`).
    def find_object(address : UInt64) : {Int64, Int64}
      g = (address &- @base.address) >> GRANULE_SHIFT
      start = find_start(g)
      return {-1_i64, -1_i64} if start < 0
      stop = find_end(start.to_u64!, g)
      return {-1_i64, -1_i64} if stop < 0
      {start, stop}
    end

    # The first granule of the last object starting at or before granule *g*
    # in its block, or -1; that object contains *g* only if `find_end` says so.
    @[AlwaysInline]
    def find_start(g : UInt64) : Int64
      return -1_i64 if (g >> BLOCK_GRANULE_SHIFT) >= @high_water
      return g.to_i64! if starts.set?(g) # the common case: a pointer to the start
      starts.find_prev(g, g & ~(GRANULES_PER_BLOCK.to_u64 &- 1))
    end

    # The last granule of the object starting at granule *start*, if the
    # object extends to granule *g*, else -1.
    @[AlwaysInline]
    def find_end(start : UInt64, g : UInt64) : Int64
      # the common case: the object ends in the word it starts in
      word = ends[start >> 6] & (UInt64::MAX << (start & 63))
      if word != 0
        stop = ((start & ~63_u64) | word.trailing_zeros_count.to_u64!).to_i64!
      else
        stop = ends.find_next((start | 63) &+ 1, (start | (GRANULES_PER_BLOCK.to_u64 &- 1)) &+ 1)
      end
      stop < g.to_i64! ? -1_i64 : stop
    end

    # Marks the object starting at granule *start*; false if already marked.
    # Safe against concurrent markers: the start bit is claimed with an atomic
    # OR, so exactly one marker wins (other bits in the word may be set too).
    @[AlwaysInline]
    def mark(start : UInt64) : Bool
      Atomics.or(marks.word_pointer(start >> 6), 1_u64 << (start & 63)) & (1_u64 << (start & 63)) == 0
    end

    @[AlwaysInline]
    def marked?(start : UInt64) : Bool
      Atomics.load_relaxed(marks.word_pointer(start >> 6)) & (1_u64 << (start & 63)) != 0
    end

    @[AlwaysInline]
    def atomic_block?(granule : UInt64) : Bool
      kinds[granule >> 6] != 0
    end

    # Pops a recyclable block of the given kind with a hole of at least
    # *granules*, or 0; prefers the tightest hole class.
    def pop_recyclable(atomic : Bool, granules : UInt32) : UInt32
      kind = atomic ? 1 : 0
      hole_class = HOLE_CLASSES
      while hole_class > 0
        hole_class &-= 1
        next if Immix.hole_class_granules(hole_class) < granules
        index = kind &* HOLE_CLASSES &+ hole_class
        head = @recyclable_head[index]
        next if head == 0
        block = head &- 1
        Immix.assert info(block).value.state.recyclable?
        @recyclable_head[index] = info(block).value.next
        info(block).value.state = BlockState::Active
        info(block).value.discarded = false
        return block
      end
      0_u32
    end

    # Pops a free block (growing within *limit* committed bytes), or 0. Dirty
    # blocks are preferred: their memory is still resident, clean ones were
    # returned to the OS (or never touched).
    def pop_free(atomic : Bool, limit : UInt64) : UInt32
      if @dirty_head == 0 && @clean_head == 0
        return 0_u32 unless grow(limit)
      end
      if @dirty_head != 0
        block = @dirty_head &- 1
        @dirty_head = info(block).value.next
      else
        block = @clean_head &- 1
        if OS::DECOMMITS && info(block).value.discarded?
          return 0_u32 unless OS.recommit(block_address(block), BLOCK_SIZE.to_u64)
        end
        @clean_head = info(block).value.next
      end
      inf = info(block)
      {% if flag?(:gc_debug) %}
        unless inf.value.state.free?
          Debug.fatal("free list block %u has state %d (high water %u, free count %u)", block, inf.value.state.value.to_i32, @high_water, @free_blocks)
        end
      {% end %}
      @free_blocks &-= 1
      inf.value.state = BlockState::Active
      # keep the `kinds` words equal to `atomic?` (both start at zero)
      if inf.value.atomic? != atomic
        kinds = self.kinds
        word = block.to_u64 &* BITMAP_WORDS_PER_BLOCK
        kind = atomic ? 1_u64 : 0_u64
        BITMAP_WORDS_PER_BLOCK.times { |i| kinds[word &+ i] = kind }
      end
      inf.value.atomic = atomic
      inf.value.discarded = false
      inf.value.live_granules = 0_u16
      inf.value.hole_granules = 0_u16
      block
    end

    def committed_bytes : UInt64
      @high_water.to_u64 << BLOCK_SHIFT
    end

    private def grow(limit : UInt64) : Bool
      first = @high_water
      # grow to a multiple of BLOCK_GROWTH so commits fill huge pages
      # (block 0 is never used)
      count = Math.min(BLOCK_GROWTH.to_u32 &- first.unsafe_mod(BLOCK_GROWTH), @max_blocks &- first)
      return false if count == 0
      return false if limit != 0 && committed_bytes &+ (count.to_u64 << BLOCK_SHIFT) > limit

      last = first &+ count
      blocks = last.to_u64
      return false unless OS.commit(block_address(first), count.to_u64 << BLOCK_SHIFT)
      return false unless @infos.commit(blocks &* sizeof(BlockInfo)) &&
                          @bits.commit(blocks &* BITMAP_BYTES_PER_BLOCK)
      @high_water = last

      # push in reverse so that lower addresses are handed out first
      block = last
      while block > first
        block &-= 1
        push_free(block, dirty: false, age: 0_u8)
      end
      true
    end

    private def push_free(block : UInt32, dirty : Bool, age : UInt8) : Nil
      inf = info(block)
      inf.value.state = BlockState::Free
      inf.value.dirty = dirty
      inf.value.free_age = age
      inf.value.live_granules = 0_u16
      inf.value.hole_granules = 0_u16
      if dirty
        inf.value.next = @dirty_head
        @dirty_head = block &+ 1
      else
        inf.value.next = @clean_head
        @clean_head = block &+ 1
      end
      @free_blocks &+= 1
    end

    private def discard(first : UInt32, stop : UInt32) : Nil
      return if first == stop
      return discard_pages(first, stop) if OS.page_size > BLOCK_SIZE
      return if OS.decommit(block_address(first), (stop &- first).to_u64 << BLOCK_SHIFT)
      keep_dirty(first, stop)
    end

    # Lets the huge page starting at *block* opt out of huge pages if *small*:
    # some of its memory went back to the OS and some is in use, so the kernel
    # would fill it up again. It opts in once all its blocks are used again.
    # (The first huge pages are never asked for, see `HUGE_PAGE_START`.)
    private def advise_huge_page(block : UInt32, small : Bool) : Nil
      return if info(block).value.small_pages? == small
      return if !@huge_pages || block < HUGE_PAGE_START >> BLOCK_SHIFT
      info(block).value.small_pages = small
      if small
        OS.avoid_huge_pages(block_address(block), HUGE_PAGE_SIZE.to_u64)
      else
        OS.use_huge_pages(block_address(block), HUGE_PAGE_SIZE.to_u64)
      end
    end

    # Returns the whole pages in the holes of a recyclable block to the OS. After
    # a peak, a few survivors per block would otherwise keep all its memory. The
    # block stays dirty: its holes don't read as zero all over.
    private def discard_holes(block : UInt32) : Nil
      page = OS.page_size
      return if page >= BLOCK_SIZE
      info(block).value.discarded = true
      first = 0_u32
      while (hole = next_hole(block, first, (page >> GRANULE_SHIFT).to_u32!))[0] < GRANULES_PER_BLOCK
        first = hole[1]
        address = block_address(block).address
        start = Immix.align_up(address &+ (hole[0].to_u64 << GRANULE_SHIFT), page)
        stop = Immix.align_down(address &+ (first.to_u64 << GRANULE_SHIFT), page)
        OS.discard_contents(Pointer(UInt8).new(start), stop &- start) if start < stop
      end
    end

    # `discard` for system pages bigger than a block. A block that shares its
    # page with clean blocks only goes together with them. One that shares it
    # with a block in use stays dirty, to be discarded once that one is free
    # and aged too; zeroing it instead would leave its half of the page
    # resident for good, since nothing discards clean blocks.
    @[NoInline]
    private def discard_pages(first : UInt32, stop : UInt32) : Nil
      per_page = (OS.page_size >> BLOCK_SHIFT).to_u32!
      from = first & ~(per_page &- 1)
      from &+= per_page unless clean?(from, first)
      to = (stop &+ per_page &- 1) & ~(per_page &- 1)
      to &-= per_page unless clean?(stop, to)
      if from < to && OS.discard(block_address(from), (to &- from).to_u64 << BLOCK_SHIFT)
        keep_dirty(first, from) if first < from
        keep_dirty(to, stop) if to < stop
      else
        keep_dirty(first, stop)
      end
    end

    # Whether the blocks [*first*, *stop*) are free and read as zero, like
    # block 0, which is never used.
    private def clean?(first : UInt32, stop : UInt32) : Bool
      return false if stop > @high_water
      while first < stop
        inf = info(first)
        return false if !inf.value.state.free? || inf.value.dirty?
        first &+= 1
      end
      true
    end

    # `rebuild_lists` has already put this range on the clean list. Move just
    # these blocks to the dirty list on failure, preserving address order. Only
    # visited blocks are in either list; unvisited ones are added after this
    # splice. Their age stays at the threshold, so the next aging pass retries.
    @[NoInline]
    private def keep_dirty(first : UInt32, stop : UInt32) : Nil
      block = first
      while block < stop
        info(block).value.dirty = true
        info(block).value.discarded = false
        block &+= 1
      end

      previous = 0_u32
      link = @clean_head
      while link != 0 && (link &- 1) < first
        previous = link
        link = info(link &- 1).value.next
      end
      Immix.assert link == (first &+ 1)
      after = info(stop &- 1).value.next
      if previous == 0
        @clean_head = after
      else
        info(previous &- 1).value.next = after
      end

      previous = 0_u32
      link = @dirty_head
      while link != 0 && (link &- 1) < first
        previous = link
        link = info(link &- 1).value.next
      end
      info(stop &- 1).value.next = link
      if previous == 0
        @dirty_head = first &+ 1
      else
        info(previous &- 1).value.next = first &+ 1
      end
    end

    # Checks that no mark bit is set before tracing (debug builds): the sweep
    # clears marks, and free blocks are never marked. Also checks that free
    # blocks contain no object extents.
    def prepare_collection : Nil
      {% if flag?(:gc_debug) %}
        marks = self.marks
        block = 1_u32
        while block < @high_water
          if info(block).value.state.free? && !no_objects_in_range?(block_address(block), BLOCK_SIZE.to_u64)
            Debug.fatal("prepare: free block %u contains objects", block)
          end
          word = block.to_u64 &* BITMAP_WORDS_PER_BLOCK
          BITMAP_WORDS_PER_BLOCK.times do |i|
            Debug.fatal("prepare: block %u has mark bits set", block) if marks[word &+ i] != 0
          end
          block &+= 1
        end
      {% end %}
    end

    # Sweeps one block (the parallel first pass): reclaims unmarked objects,
    # clears mark bits, decides the new state; returns live granules. Blocks
    # depend only on their own metadata, so threads may sweep distinct blocks
    # at once. An empty block keeps its non-free state with `live_granules == 0`
    # so `rebuild_lists` can tell it from already-free blocks.
    def sweep_block(block : UInt32) : UInt32
      inf = info(block)
      return 0_u32 if inf.value.state.free?
      untouched = inf.value.state.recyclable?

      marks = self.marks
      starts = self.starts
      ends = self.ends
      word = block.to_u64 &* BITMAP_WORDS_PER_BLOCK
      carry = inside = open = 0_u64
      holes = HoleCounter.new
      BITMAP_WORDS_PER_BLOCK.times do |i|
        s = starts[word &+ i] & marks[word &+ i]
        e = ImmixSpace.live_ends(s, ends[word &+ i], pointerof(open))
        starts[word &+ i] = s
        ends[word &+ i] = e
        marks[word &+ i] = 0_u64
        holes.add(~ImmixSpace.covered(s, e, pointerof(carry), pointerof(inside)))
      end
      live = GRANULES_PER_BLOCK.to_u32 &- holes.free
      hole_granules = holes.granules
      hole_class = holes.hole_class
      Immix.assert open == 0
      {% if flag?(:gc_debug) %}
        if live != 0
          largest = 0_u32
          check = hole_granules(block, pointerof(largest))
          check_class = 0_u8
          while check_class < HOLE_CLASSES &- 1 && largest < Immix.hole_class_granules(check_class)
            check_class &+= 1
          end
          if check != hole_granules || check_class != hole_class
            Debug.fatal("sweep: block %u holes %u class %d, expected %u and %d", block, hole_granules, hole_class.to_i32, check, check_class.to_i32)
          end
        end
      {% end %}

      # an unused recyclable block ages while nothing in it dies either
      inf.value.free_age = 0_u8 unless untouched && live == inf.value.live_granules
      inf.value.live_granules = live.to_u16!
      if live == 0
        hole_granules = 0_u32
        Debug.poison(block_address(block), BLOCK_SIZE.to_u64)
        # stays non-free, see above
        inf.value.state = BlockState::Full
      elsif hole_granules < MIN_RECYCLE_GRANULES
        hole_granules = 0_u32
        inf.value.state = BlockState::Full
      else
        {% if flag?(:gc_debug) %}
          poison_holes(block)
        {% end %}
        inf.value.state = BlockState::Recyclable
        inf.value.dirty = true
      end
      inf.value.hole_granules = hole_granules.to_u16!
      inf.value.hole_class = hole_class
      live
    end

    # The free granules of *block* in holes; stores the largest hole in
    # *largest*. (The sweep counts these; this checks them in debug builds.)
    private def hole_granules(block : UInt32, largest : UInt32*) : UInt32
      holes = 0_u32
      first = 0_u32
      while (hole = next_hole(block, first))[0] < GRANULES_PER_BLOCK
        size = hole[1] &- hole[0]
        holes &+= size
        largest.value = size if size > largest.value
        first = hole[1]
      end
      holes
    end

    # Rebuilds the free and recyclable lists after the sweep (serial metadata
    # pass; does not walk object bitmaps). Updates block infos and list heads,
    # which other threads only use with the lock: the world may run again.
    # Blocks free for `DISCARD_AGE` collections return to the OS in runs; they
    # read as zero, so needn't be cleared on reuse. So do the pages in the holes
    # of sparse recyclable blocks that weren't used for as long. With *release*,
    # all of these go back now.
    def rebuild_lists(aging : Bool = true, release : Bool = false) : Nil
      @atomic_live_granules = 0_u64
      @dirty_head = 0_u32
      @clean_head = 0_u32
      @free_blocks = 0_u32
      @recyclable_head.size.times { |i| @recyclable_head[i] = 0_u32 }
      discard_first = discard_stop = 0_u32
      discarded = empty = 0 # blocks of the current huge page

      # backwards, so that the lists hand out lower addresses first
      block = @high_water
      while block > 1
        block &-= 1
        inf = info(block)
        state = inf.value.state

        if state.free? || inf.value.live_granules == 0
          age = 0_u8
          dirty = true
          if state.free?
            age = inf.value.free_age
            age &+= 1 if aging && age < UInt8::MAX
            dirty = inf.value.dirty?
          end
          age = DISCARD_AGE.to_u8 if release && age < DISCARD_AGE
          if dirty && age >= DISCARD_AGE
            if discard_first != block &+ 1
              discard(discard_first, discard_stop)
              discard_stop = block &+ 1
            end
            discard_first = block
            dirty = false
            inf.value.discarded = true
          end
          push_free(block, dirty, age)
        else
          @atomic_live_granules &+= inf.value.live_granules if inf.value.atomic?
          if state.recyclable?
            age = inf.value.free_age
            # (the collection that made it recyclable counts as well)
            if release && age <= DISCARD_AGE
              age = DISCARD_AGE.to_u8 &+ 1
            elsif aging && age < UInt8::MAX
              age &+= 1
            end
            if age != inf.value.free_age
              inf.value.free_age = age
              discard_holes(block) if age == DISCARD_AGE &+ 1 && inf.value.hole_granules >= DISCARD_HOLE_GRANULES
            end
            index = (inf.value.atomic? ? HOLE_CLASSES : 0) &+ inf.value.hole_class
            inf.value.next = @recyclable_head[index]
            @recyclable_head[index] = block &+ 1
          end
        end

        if inf.value.discarded?
          discarded &+= 1
          empty &+= 1 if inf.value.state.free?
        end
        if block.unsafe_mod(BLOCKS_PER_HUGE_PAGE) == 0
          advise_huge_page(block, discarded > 0 && empty < BLOCKS_PER_HUGE_PAGE)
          discarded = empty = 0
        end
      end
      discard(discard_first, discard_stop)
    end

    def sweep(aging : Bool = true) : UInt64
      live = 0_u64
      block = 1_u32
      while block < @high_water
        live &+= sweep_block(block)
        block &+= 1
      end
      rebuild_lists(aging)
      live << GRANULE_SHIFT
    end

    private def poison_holes(block : UInt32) : Nil
      address = block_address(block)
      first = 0_u32
      while (hole = next_hole(block, first, 1_u32))[0] < GRANULES_PER_BLOCK
        Debug.poison(address + (hole[0].to_u64 << GRANULE_SHIFT), (hole[1] &- hole[0]).to_u64 << GRANULE_SHIFT)
        first = hole[1]
      end
    end

    # Returns the next hole (run of at least *min* granules covered by no
    # object) at or after granule *from* of *block*, as block-relative
    # `{first, stop}` granules, or `{GRANULES_PER_BLOCK, _}` if none. *from*
    # must not be inside an object.
    def next_hole(block : UInt32, from : UInt32, min : UInt32 = MIN_HOLE_GRANULES.to_u32) : {UInt32, UInt32}
      none = {GRANULES_PER_BLOCK.to_u32, GRANULES_PER_BLOCK.to_u32}
      return none if from >= GRANULES_PER_BLOCK
      # A hole starts at a granule that follows an object's end and isn't a start
      # itself, and extends to the next start. *from* is either in a hole or a
      # start, as if an object ended before it.
      after = 1_u64 << (from & 63)
      mask = UInt64::MAX << (from & 63)
      word = from & ~63_u32 # the first granule of the bitmap group
      group = bits_address((block.to_u64 << BLOCK_GRANULE_SHIFT) &+ from)
      while word < GRANULES_PER_BLOCK
        starts = group[0]
        ends = group[1]
        holes = (after | ((ends & mask) << 1)) & ~starts
        while holes != 0
          bit = holes.trailing_zeros_count.to_u32!
          rest = starts & (UInt64::MAX << bit)
          if rest != 0
            stop = word &+ rest.trailing_zeros_count.to_u32!
          else
            stop = next_start(group, word)
          end
          return {word &+ bit, stop} if stop &- (word &+ bit) >= min
          holes &= holes &- 1
        end
        after = ends >> 63
        mask = UInt64::MAX
        word &+= 64
        group += 4
      end
      none
    end

    # The first start after the bitmap group *group* (whose first granule is
    # *word*) in its block, or the block's end.
    @[AlwaysInline]
    private def next_start(group : UInt64*, word : UInt32) : UInt32
      loop do
        word &+= 64
        return word if word >= GRANULES_PER_BLOCK
        group += 4
        starts = group.value
        return word &+ starts.trailing_zeros_count.to_u32! if starts != 0
      end
    end

    # Whether the range contains no object extents in the bitmaps (derived
    # from metadata, not by reading the memory).
    def no_objects_in_range?(start : UInt8*, size : UInt64) : Bool
      g = granule(start)
      stop = g &+ (size >> GRANULE_SHIFT)
      return true if stop <= g

      # An object can cover the whole query without either endpoint bit being
      # inside it. Objects never cross blocks, so only look for a containing
      # start in this block; find_end also handles starts in earlier words.
      lower = g & ~(GRANULES_PER_BLOCK.to_u64 &- 1)
      previous = starts.find_prev(g, lower)
      return false if previous >= 0 && find_end(previous.to_u64!, g) >= 0

      starts.find_next(g, stop) < 0 && ends.find_next(g, stop) < 0
    end

    def verify : Nil
      starts = self.starts
      ends = self.ends
      marks = self.marks
      kinds = self.kinds
      block = 1_u32
      while block < @high_water
        kind = info(block).value.atomic? ? 1_u64 : 0_u64
        word = block.to_u64 &* BITMAP_WORDS_PER_BLOCK
        BITMAP_WORDS_PER_BLOCK.times do |i|
          if kinds[word &+ i] != kind
            Debug.fatal("verify: kinds word %d of block %u doesn't match its kind", i, block)
          end
          if marks[word &+ i] != 0
            Debug.fatal("verify: mark word %d of block %u is nonzero after sweep", i, block)
          end
        end
        lower = block.to_u64 << BLOCK_GRANULE_SHIFT
        upper = lower &+ GRANULES_PER_BLOCK
        g = lower
        while (start = starts.find_next(g, upper)) >= 0
          stop = ends.find_next(start.to_u64!, upper)
          Debug.fatal("verify: object start without end (block %u)", block) if stop < 0
          after = starts.find_next(start.to_u64! &+ 1, upper)
          Debug.fatal("verify: overlapping objects (block %u)", block) if after >= 0 && after <= stop
          g = stop.to_u64! &+ 1
        end

        # Walk the ends independently as well: every end must consume one
        # start, with no end before the first start, between two objects, or
        # after the last object's end.
        g = lower
        start = starts.find_next(g, upper)
        while (stop = ends.find_next(g, upper)) >= 0
          if start < 0 || stop < start
            Debug.fatal("verify: end without matching start (block %u)", block)
          end
          after = starts.find_next(start.to_u64! &+ 1, upper)
          Debug.fatal("verify: overlapping objects (block %u)", block) if after >= 0 && after <= stop
          start = after
          g = stop.to_u64! &+ 1
        end
        Debug.fatal("verify: object start without end (block %u)", block) if start >= 0
        block &+= 1
      end
    end
  end

  # A thread-local bump allocator into the holes of Immix blocks, with an
  # overflow allocator for medium objects that don't fit the current hole.
  # Holes aren't cleared on acquisition; each is zeroed ahead of the cleared
  # allocations instead: `@zeroed` is the end of the memory past the cursor
  # that reads as zero, and a cleared allocation past it zeroes the next
  # `ZERO_AHEAD` bytes with one `memset`. Allocations the caller overwrites
  # entirely never get their memory written by the allocator.
  struct Allocator
    property cursor : UInt8*
    @limit : UInt8*
    @zeroed : UInt8*
    # The start of the current hole: `try_free` doesn't move the cursor back
    # past it.
    @floor : UInt8*
    @overflow_cursor : UInt8*
    @overflow_limit : UInt8*
    @overflow_zeroed : UInt8*
    @block : UInt32   # index + 1, 0 = none
    @granule : UInt16 # where to look for the next hole in the block
    @atomic : Bool

    def initialize(@atomic = false)
      @cursor = @limit = @zeroed = @floor = Pointer(UInt8).null
      @overflow_cursor = @overflow_limit = @overflow_zeroed = Pointer(UInt8).null
      @block = 0_u32
      @granule = 0_u16
    end

    def setup(atomic : Bool) : Nil
      initialize(atomic)
    end

    # Forgets the current holes (before a collection).
    def reset : Nil
      initialize(@atomic)
    end

    # Where a bump allocation must end. Past the zeroed memory (if *clear*), only
    # `try_alloc` can tell whether it fits.
    @[AlwaysInline]
    def bump_limit(clear : Bool) : UInt8*
      clear ? @zeroed : @limit
    end

    # `try_alloc` without zeroing ahead: null also if the hole has room, but not
    # that much zeroed memory.
    @[AlwaysInline]
    def try_bump(size : UInt64, clear : Bool) : UInt8*
      ptr = @cursor
      stop = ptr + size
      return Pointer(UInt8).null if stop > bump_limit(clear)
      @cursor = stop
      ptr
    end

    # Bump allocates *size* bytes from the current hole, or null; zeroed if
    # *clear*. A cleared allocation fitting below `@zeroed` needs no other
    # check; the others zero ahead out of line.
    @[AlwaysInline]
    def try_alloc(size : UInt64, clear : Bool = false) : UInt8*
      ptr = @cursor
      stop = ptr + size
      if clear
        return Allocator.alloc_zeroing(pointerof(@cursor), pointerof(@zeroed), @limit, size) if stop > @zeroed
      else
        return Pointer(UInt8).null if stop > @limit
      end
      @cursor = stop
      ptr
    end

    @[AlwaysInline]
    def try_alloc_overflow(size : UInt64, clear : Bool = false) : UInt8*
      ptr = @overflow_cursor
      stop = ptr + size
      if clear
        if stop > @overflow_zeroed
          return Allocator.alloc_zeroing(pointerof(@overflow_cursor), pointerof(@overflow_zeroed), @overflow_limit, size)
        end
      else
        return Pointer(UInt8).null if stop > @overflow_limit
      end
      @overflow_cursor = stop
      ptr
    end

    # Bump allocates at *cursor* up to *limit* (or null), past the zeroed
    # memory up to *zeroed*, and zeroes.
    @[NoInline]
    protected def self.alloc_zeroing(cursor : UInt8**, zeroed : UInt8**, limit : UInt8*, size : UInt64) : UInt8*
      ptr = cursor.value
      stop = ptr + size
      return Pointer(UInt8).null if stop > limit
      cursor.value = stop
      zero_ahead(zeroed, ptr, stop, limit)
      ptr
    end

    # Zeroes [*ptr*, *stop*) where it isn't zero yet (below *zeroed*), and up
    # to `ZERO_AHEAD` bytes past it within the hole (up to *limit*).
    protected def self.zero_ahead(zeroed : UInt8**, ptr : UInt8*, stop : UInt8*, limit : UInt8*) : Nil
      from = zeroed.value
      from = ptr if from < ptr
      to = Pointer(UInt8).new((stop.address &+ ZERO_AHEAD) & ~(CACHE_LINE_SIZE.to_u64 &- 1))
      to = limit if to > limit
      LibGCImmix.memset(from, 0, to - from)
      zeroed.value = to
    end

    # Grows the object [*object*, *object_end*) by *extra* bytes if it is the
    # last allocation of the current hole (or overflow block) and the hole has
    # room (used by `realloc`). The object must lie in the hole: one that
    # merely ends at the cursor would grow across a block boundary, putting
    # its end bit in the next block's bitmap, and `find_object` couldn't
    # resolve it.
    def try_extend(object : UInt8*, object_end : UInt8*, extra : UInt64, clear : Bool) : Bool
      stop = object_end + extra
      if object_end == @cursor && object >= @floor && stop <= @limit
        @cursor = stop
        Allocator.zero_ahead(pointerof(@zeroed), object_end, stop, @limit) if clear && stop > @zeroed
        true
      elsif object_end == @overflow_cursor && object >= @overflow_limit - BLOCK_SIZE && stop <= @overflow_limit
        @overflow_cursor = stop
        if clear && stop > @overflow_zeroed
          Allocator.zero_ahead(pointerof(@overflow_zeroed), object_end, stop, @overflow_limit)
        end
        true
      else
        false
      end
    end

    # Frees [*ptr*, *stop*) if it is the last allocation of the current hole
    # (ends at the cursor; the overflow block is left out to keep the
    # allocator in 64 bytes): moves the cursor back for reuse. No lock needed
    # (see `next_hole_in_block`); caller must be inside the `in_alloc` window.
    @[AlwaysInline]
    def try_free_last(space : ImmixSpace*, ptr : UInt8*, stop : UInt8*) : Bool
      return false unless stop == @cursor && ptr >= @floor
      space.value.forget(space.value.granule(ptr), space.value.granule(stop) &- 1)
      size = (@cursor - ptr).to_u64!
      # Keep the memory past the new cursor reading as zero up to `@zeroed`:
      # clear the object (likely still cached) if memory past it is zeroed
      # ahead, else lower `@zeroed`.
      if @zeroed > @cursor
        LibGCImmix.memset(ptr, 0, size)
      else
        @zeroed = ptr if @zeroed > ptr
        Debug.poison(ptr, size)
      end
      @cursor = ptr
      true
    end

    # Leaves the current hole: returns the start and size of what is free in it.
    @[AlwaysInline]
    def take_rest : {UInt8*, UInt64}
      start = @cursor
      @cursor = @limit
      {start, @limit.address &- start.address}
    end

    # Moves to the next hole of the current block; false if none left. No lock
    # needed: the block is owned by this allocator, so only this thread changes
    # its bitmaps (`Heap.free` leaves `Active` blocks alone).
    def next_hole_in_block(space : ImmixSpace*) : Bool
      return false if @block == 0
      block = @block &- 1
      first, stop = space.value.next_hole(block, @granule.to_u32)
      @granule = stop.to_u16!
      return false if first >= GRANULES_PER_BLOCK
      start = space.value.block_address(block) + (first.to_u64 << GRANULE_SHIFT)
      set_hole(space, block, start, (stop &- first).to_u64 << GRANULE_SHIFT)
      true
    end

    # Retires the current block and takes the next recyclable block with a
    # hole for *size* bytes; returns the bytes of its holes, or 0 if none.
    # The lock must be held.
    def take_recyclable_block(space : ImmixSpace*, size : UInt64) : UInt64
      retire_block(space)
      block = space.value.pop_recyclable(@atomic, (size >> GRANULE_SHIFT).to_u32!)
      return 0_u64 if block == 0
      @block = block &+ 1
      @granule = 0_u16
      space.value.info(block).value.hole_granules.to_u64 << GRANULE_SHIFT
    end

    # Uses a fresh free block for the main allocator; false if none available.
    def take_free_block(space : ImmixSpace*, limit : UInt64) : Bool
      block = space.value.pop_free(@atomic, limit)
      return false if block == 0
      retire_block(space)
      @block = block &+ 1
      @granule = GRANULES_PER_BLOCK.to_u16
      set_hole(space, block, space.value.block_address(block), BLOCK_SIZE.to_u64)
      true
    end

    # Uses a fresh free block for the overflow allocator.
    def take_overflow_block(space : ImmixSpace*, limit : UInt64) : Bool
      block = space.value.pop_free(@atomic, limit)
      return false if block == 0
      start = space.value.block_address(block)
      clean = prepare_memory(space, block, start, BLOCK_SIZE.to_u64)
      @overflow_cursor = start
      @overflow_limit = start + BLOCK_SIZE
      @overflow_zeroed = clean ? @overflow_limit : start
      true
    end

    private def retire_block(space : ImmixSpace*) : Nil
      if @block != 0
        space.value.info(@block &- 1).value.state = BlockState::Full
        @block = 0_u32
      end
    end

    private def set_hole(space : ImmixSpace*, block : UInt32, start : UInt8*, size : UInt64) : Nil
      clean = prepare_memory(space, block, start, size)
      @cursor = @floor = start
      @limit = start + size
      @zeroed = clean ? @limit : start
    end

    # Marks the block of a new hole dirty. Returns whether the hole reads as
    # zero, so cleared allocations needn't clear it. (Debug builds poison
    # every hole instead, so a missing clear shows.)
    private def prepare_memory(space : ImmixSpace*, block : UInt32, start : UInt8*, size : UInt64) : Bool
      inf = space.value.info(block)
      clean = !inf.value.dirty?
      inf.value.dirty = true
      {% if flag?(:gc_debug) %}
        unless space.value.no_objects_in_range?(start, size)
          Debug.fatal("hole %p (+%llu) in block %u overlaps objects", start, size, block)
        end
        Debug.poison(start, size)
        clean = false
      {% end %}
      clean
    end
  end
end
