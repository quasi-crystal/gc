module GC::Immix
  enum PageKind : UInt8
    # Not a meaningful object/run endpoint; may be beyond top or stale
    # metadata in a released range.
    Unused
    # First or last page of a free run. `count` is the run's length.
    Free
    # First page of an object. `count` is the object's length in pages.
    Head
    # Other page of an object. `count` is the distance to the head page.
    Body
  end

  struct PageEntry
    MARKED = 1_u8
    ATOMIC = 2_u8
    CLEAN  = 4_u8 # free run whose memory reads as zero
    # has (had) a finalizer or contains a weak link (see `Heap.track_object`)
    TRACKED = 8_u8
    # free run with pages that need `OS.recommit` (only if `OS::DECOMMITS`). It
    # can be dirty: free runs are merged.
    DECOMMITTED = 16_u8

    property kind : PageKind
    property flags : UInt8
    # Collections a free run has stayed dirty (see `age_free_runs`).
    property age : UInt8
    # Whether huge pages were requested for the huge page that starts here (see
    # `LargeObjectSpace#request_huge_pages`).
    property? huge : Bool
    property count : UInt32
    # Free list links, as page index + 1 (0 = none).
    property next : UInt32
    property prev : UInt32

    def initialize
      @kind = PageKind::Unused
      @flags = 0_u8
      @age = 0_u8
      @huge = false
      @count = @next = @prev = 0_u32
    end
  end

  # The large object space: objects larger than `MAX_SMALL_OBJECT_SIZE`,
  # allocated as runs of 4 KiB pages; free runs are coalesced in
  # size-segregated lists, and runs free for `DISCARD_AGE` collections
  # return to the OS. Page 0 is never used, for the same reason as Immix
  # block 0.
  struct LargeObjectSpace
    # Exact free lists for runs of 1..EXACT_CLASSES pages, then eight per power
    # of two up to 512 MiB (with a single one, a run taken was up to twice as
    # long as needed, and what splitting left over fragmented the space).
    EXACT_CLASSES =  32
    CLASSES       = 128 # EXACT_CLASSES + 12 * 8 (literal: used as a type argument)

    # Free runs at least this large (and with a whole system page) return to
    # the OS once free for `DISCARD_AGE` collections (discarding at once made
    # the next allocations fault the same pages back in).
    DISCARD_PAGES = 16_u32

    # Objects of at least this many pages (128 KiB) request huge pages. Smaller
    # ones are often I/O buffers whose memory is hardly touched: with 1000 idle
    # connections, huge pages would make all of it resident.
    HUGE_PAGE_OBJECT_PAGES = 32_u32
    PAGES_PER_HUGE_PAGE    = HUGE_PAGE_SIZE >> PAGE_SHIFT

    getter base : UInt8*
    getter max_pages : UInt32
    getter top : UInt32
    # Bytes of live atomic objects after the last sweep.
    getter atomic_live_bytes : UInt64

    @huge_pages : Bool
    @committed_pages : UInt32
    @entries : Region
    @free_heads : StaticArray(UInt32, CLASSES)

    def initialize
      @base = Pointer(UInt8).null
      @max_pages = 0_u32
      @top = 1_u32
      @atomic_live_bytes = 0_u64
      @huge_pages = false
      @committed_pages = 1_u32
      @entries = Region.new
      @free_heads = StaticArray(UInt32, CLASSES).new(0_u32)
    end

    def setup(base : UInt8*, size : UInt64, huge_pages : Bool = false) : Bool
      initialize
      @huge_pages = huge_pages
      @base = base
      @max_pages = (size >> PAGE_SHIFT).to_u32!
      # page 0 (never used) must have a readable entry
      @entries.reserve(@max_pages.to_u64 &* sizeof(PageEntry)) && @entries.commit(1)
    end

    @[AlwaysInline]
    def contains?(address : UInt64) : Bool
      address &- @base.address < (@max_pages.to_u64 << PAGE_SHIFT)
    end

    @[AlwaysInline]
    def entry(page : UInt32) : PageEntry*
      @entries.base.as(PageEntry*) + page
    end

    @[AlwaysInline]
    def page_address(page : UInt32) : UInt8*
      @base + (page.to_u64 << PAGE_SHIFT)
    end

    def committed_bytes : UInt64
      @top.to_u64 << PAGE_SHIFT
    end

    # Resolves *address* to the head page of the object containing it, or
    # returns 0.
    def find_object(address : UInt64) : UInt32
      page = ((address &- @base.address) >> PAGE_SHIFT).to_u32!
      return 0_u32 if page >= @top
      e = entry(page)
      case e.value.kind
      when .head?
        page
      when .body?
        head = page &- e.value.count
        h = entry(head)
        h.value.kind.head? && page < head &+ h.value.count ? head : 0_u32
      else
        0_u32
      end
    end

    # Allocates *pages* pages without clearing them. Returns the head page and
    # whether the memory reads as zero (*clean*), or `{0, false}` if the space
    # is exhausted or the *limit* of committed bytes (0 = none) would be
    # exceeded. The object is atomic until `scan` is called.
    def alloc(pages : UInt32, limit : UInt64) : {UInt32, Bool}
      page, clean = take_free(pages)
      if page == 0
        page, clean = take_top(pages, limit)
        return {0_u32, false} if page == 0
      end

      head = entry(page)
      head.value.kind = PageKind::Head
      head.value.count = pages
      head.value.flags = PageEntry::ATOMIC
      i = 1_u32
      while i < pages
        e = entry(page &+ i)
        e.value.kind = PageKind::Body
        e.value.count = i
        i &+= 1
      end
      request_huge_pages(page, pages) if @huge_pages && pages >= HUGE_PAGE_OBJECT_PAGES
      {page, clean}
    end

    # Makes the object at *page*, which only the caller knows so far, a
    # pointerful one, once its memory holds nothing stale. Needs no lock: only
    # collections change the flags of others' objects, and they leave this bit
    # as it is.
    def scan(page : UInt32) : Nil
      e = entry(page)
      e.value.flags = e.value.flags & ~PageEntry::ATOMIC
    end

    # Grows the object at *page* in place to *pages* pages (more than it has),
    # using the following free run or the top of the space. Returns whether that
    # was possible, and whether the growth is *clean* (else the caller may have
    # to zero it).
    def try_grow(page : UInt32, pages : UInt32, limit : UInt64) : {Bool, Bool}
      head = entry(page)
      current = head.value.count
      Immix.assert pages > current
      extra = pages &- current
      after = page &+ current

      if after == @top
        return {false, false} if extend_top(extra, limit) == 0
        clean = true
      else
        next_entry = entry(after)
        return {false, false} unless next_entry.value.kind.free?
        run = next_entry.value.count
        flags = next_entry.value.flags
        return {false, false} unless recommit(after, Math.min(run, extra), flags)
        if run < extra
          return {false, false} unless after &+ run == @top && extend_top(extra &- run, limit) != 0
        end
        clean = flags & PageEntry::CLEAN != 0
        age = next_entry.value.age
        unlink(after)
        insert_free(after &+ extra, run &- extra, flags, age) if run > extra
      end

      i = current
      while i < pages
        e = entry(page &+ i)
        e.value.kind = PageKind::Body
        e.value.count = i
        i &+= 1
      end
      head.value.count = pages
      request_huge_pages(page, pages) if @huge_pages && pages >= HUGE_PAGE_OBJECT_PAGES

      {true, clean}
    end

    # Requests huge pages for the memory around the object at *page*, once for
    # each huge page (more often if the top of the space was given back since).
    private def request_huge_pages(page : UInt32, pages : UInt32) : Nil
      first = Math.max(page & ~(PAGES_PER_HUGE_PAGE &- 1), (HUGE_PAGE_START >> PAGE_SHIFT).to_u32!)
      while first < page &+ pages
        e = entry(first)
        unless e.value.huge?
          e.value.huge = true
          OS.use_huge_pages(page_address(first), HUGE_PAGE_SIZE.to_u64)
        end
        first &+= PAGES_PER_HUGE_PAGE
      end
    end

    def free(page : UInt32) : Nil
      pages = entry(page).value.count
      Debug.poison(page_address(page), pages.to_u64 << PAGE_SHIFT)
      release_run(page, pages)
    end

    # Marks the object whose head page is *page*; false if already marked.
    # Safe against concurrent markers.
    @[AlwaysInline]
    def mark(page : UInt32) : Bool
      flags = pointerof(entry(page).value.@flags)
      return false if Atomics.load_relaxed(flags) & PageEntry::MARKED != 0
      Atomics.or(flags, PageEntry::MARKED) & PageEntry::MARKED == 0
    end

    @[AlwaysInline]
    def marked?(page : UInt32) : Bool
      entry(page).value.flags & PageEntry::MARKED != 0
    end

    @[AlwaysInline]
    def atomic?(page : UInt32) : Bool
      entry(page).value.flags & PageEntry::ATOMIC != 0
    end

    def tracked?(page : UInt32) : Bool
      entry(page).value.flags & PageEntry::TRACKED != 0
    end

    # Flags the object at *page* until it is freed or moved; not to be called
    # while marking.
    def track(page : UInt32) : Nil
      e = entry(page)
      e.value.flags = e.value.flags | PageEntry::TRACKED
    end

    @[AlwaysInline]
    def pages(page : UInt32) : UInt32
      entry(page).value.count
    end

    # Frees unmarked objects and clears marks. Returns the live bytes.
    def sweep : UInt64
      live = 0_u64
      @atomic_live_bytes = 0_u64
      page = 1_u32
      while page < @top
        e = entry(page)
        count = e.value.count
        count = 1_u32 if count == 0
        following = page &+ count
        if e.value.kind.head?
          if e.value.flags & PageEntry::MARKED != 0
            e.value.flags = e.value.flags & ~PageEntry::MARKED
            live &+= count.to_u64 << PAGE_SHIFT
            @atomic_live_bytes &+= count.to_u64 << PAGE_SHIFT if e.value.flags & PageEntry::ATOMIC != 0
          else
            # freeing coalesces with a following free run, whose first page
            # becomes the merged run's tail (or is reset if given back): skip
            # that run now
            if following < @top && (n = entry(following)).value.kind.free?
              following &+= n.value.count
            end
            free(page)
          end
        end
        page = following
      end
      live
    end

    # Ages the dirty free runs, discards those that stayed free for
    # `DISCARD_AGE` collections (with *release*, all of them), and gives a clean
    # run at the top back. Needs the lock, but not a stopped world.
    def age_free_runs(release : Bool = false) : Nil
      cls = 0
      while cls < CLASSES
        link = @free_heads[cls]
        while link != 0
          page = link &- 1
          e = entry(page)
          link = e.value.next
          next if e.value.flags & PageEntry::CLEAN != 0
          pages = e.value.count
          age = e.value.age
          age &+= 1 if age < UInt8::MAX
          if (age < DISCARD_AGE && !release) || pages < DISCARD_PAGES
            e.value.age = age
            next
          end
          if OS.decommit(page_address(page), pages.to_u64 << PAGE_SHIFT)
            flags = OS::DECOMMITS ? PageEntry::CLEAN | PageEntry::DECOMMITTED : PageEntry::CLEAN
            e.value.flags = flags
            entry(page &+ pages &- 1).value.flags = flags
          end
        end
        cls += 1
      end

      # the run below the top, if free, is the only one that can end there
      if @top > 1 && (t = entry(@top &- 1)).value.kind.free? && t.value.flags & PageEntry::CLEAN != 0
        first = @top &- t.value.count
        unlink(first)
        clear_run_endpoints(first, @top &- first)
        @top = first
        @committed_pages = first if OS::DECOMMITS && first < @committed_pages
      end
    end

    # Checks that object and free runs tile the space and that no mark is
    # left after sweeping (debug builds).
    def verify : Nil
      page = 1_u32
      while page < @top
        e = entry(page)
        count = e.value.count
        Debug.fatal("verify: LOS page %u has count 0", page) if count == 0
        case e.value.kind
        when .head?
          Debug.fatal("verify: LOS page %u still marked after sweep", page) if e.value.flags & PageEntry::MARKED != 0
          i = 1_u32
          while i < count
            b = entry(page &+ i)
            unless b.value.kind.body? && b.value.count == i
              Debug.fatal("verify: LOS page %u (body %u of head %u) has kind %d count %u", page &+ i, i, page, b.value.kind.value.to_i32, b.value.count)
            end
            i &+= 1
          end
        when .free?
          tail = entry(page &+ count &- 1)
          unless tail.value.kind.free? && tail.value.count == count
            Debug.fatal("verify: LOS free run %u (+%u) has a bad tail", page, count)
          end
        else
          Debug.fatal("verify: LOS page %u has kind %d at a run start (top %u)", page, e.value.kind.value.to_i32, @top)
        end
        page &+= count
      end
    end

    # Takes *pages* pages at the top, starting with the free run ending there
    # if any (too small, or `take_free` would have found it). Returns
    # `{page, clean}` or `{0, false}`.
    private def take_top(pages : UInt32, limit : UInt64) : {UInt32, Bool}
      if @top > 1 && (t = entry(@top &- 1)).value.kind.free?
        run = t.value.count
        first = @top &- run
        # (`take_free` only leaves a sufficient one if it can't be committed)
        return {0_u32, false} if run >= pages
        flags = entry(first).value.flags
        return {0_u32, false} unless recommit(first, run, flags)
        return {0_u32, false} if extend_top(pages &- run, limit) == 0
        unlink(first)
        {first, flags & PageEntry::CLEAN != 0}
      else
        {extend_top(pages, limit), true}
      end
    end

    # Makes the first *pages* pages of a free run with *flags* usable. The run
    # stays as it is: committing them again later does no harm.
    @[AlwaysInline]
    private def recommit(page : UInt32, pages : UInt32, flags : UInt8) : Bool
      flags & PageEntry::DECOMMITTED == 0 || OS.recommit(page_address(page), pages.to_u64 << PAGE_SHIFT)
    end

    private def extend_top(pages : UInt32, limit : UInt64) : UInt32
      page = @top
      stop = page.to_u64 &+ pages
      return 0_u32 if stop > @max_pages
      return 0_u32 if limit != 0 && (stop << PAGE_SHIFT) > limit
      return 0_u32 unless @entries.commit(stop &* sizeof(PageEntry))
      if stop > @committed_pages
        target = Math.min(Immix.align_up(stop << PAGE_SHIFT, COMMIT_CHUNK.to_u64) >> PAGE_SHIFT, @max_pages.to_u64)
        return 0_u32 unless OS.commit(page_address(@committed_pages), (target &- @committed_pages) << PAGE_SHIFT)
        @committed_pages = target.to_u32!
      end
      @top = stop.to_u32!
      page
    end

    # Returns a run of dirty pages to the free lists, coalescing with neighbouring
    # free runs. (One at the top is given back once it has aged, see
    # `age_free_runs`.)
    private def release_run(page : UInt32, pages : UInt32) : Nil
      # invalidate the head so that stale body entries can't resolve to it
      entry(page).value.kind = PageKind::Unused
      flags = 0_u8

      after = page &+ pages
      if after < @top && (n = entry(after)).value.kind.free?
        flags |= n.value.flags & PageEntry::DECOMMITTED
        pages &+= n.value.count
        unlink(after)
      end

      # coalesce with the preceding run (its last page holds the run's length)
      if page > 1 && (p = entry(page &- 1)).value.kind.free?
        first = page &- p.value.count
        flags |= entry(first).value.flags & PageEntry::DECOMMITTED
        pages &+= entry(first).value.count
        unlink(first)
        page = first
      end
      insert_free(page, pages, flags)
    end

    # Resets only the two endpoint entries of a run; interior entries are
    # deliberately left stale since only free-run endpoints are interpreted.
    private def clear_run_endpoints(page : UInt32, pages : UInt32) : Nil
      entry(page).value = PageEntry.new
      entry(page &+ pages &- 1).value = PageEntry.new
    end

    private def size_class(pages : UInt32) : Int32
      return (pages &- 1).to_i32! if pages <= EXACT_CLASSES
      # 33..35 -> 32, 36..39 -> 33, ..., 60..63 -> 39, 64..71 -> 40, ...
      log = 31 - pages.leading_zeros_count.to_i32!
      Math.min(EXACT_CLASSES &+ ((log &- 5) << 3) &+ ((pages >> (log &- 3)) & 7).to_i32!, CLASSES - 1)
    end

    private def insert_free(page : UInt32, pages : UInt32, flags : UInt8, age : UInt8 = 0_u8) : Nil
      head = entry(page)
      head.value.kind = PageKind::Free
      head.value.count = pages
      head.value.flags = flags
      head.value.age = age
      tail = entry(page &+ pages &- 1)
      tail.value.kind = PageKind::Free
      tail.value.count = pages
      tail.value.flags = flags

      cls = size_class(pages)
      first = @free_heads[cls]
      head.value.prev = 0_u32
      head.value.next = first
      entry(first &- 1).value.prev = page &+ 1 if first != 0
      @free_heads[cls] = page &+ 1
    end

    private def unlink(page : UInt32) : Nil
      e = entry(page)
      prev, nxt = e.value.prev, e.value.next
      if prev == 0
        @free_heads[size_class(e.value.count)] = nxt
      else
        entry(prev &- 1).value.next = nxt
      end
      entry(nxt &- 1).value.prev = prev if nxt != 0
      tail = entry(page &+ e.value.count &- 1)
      tail.value.kind = PageKind::Unused
      e.value.kind = PageKind::Unused
    end

    # Takes a free run of at least *pages* pages (first fit), splitting off
    # the remainder. Returns `{page, clean}` or `{0, false}`.
    private def take_free(pages : UInt32) : {UInt32, Bool}
      cls = size_class(pages)
      while cls < CLASSES
        link = @free_heads[cls]
        while link != 0
          page = link &- 1
          e = entry(page)
          run = e.value.count
          flags = e.value.flags
          if run >= pages && recommit(page, pages, flags)
            age = e.value.age
            unlink(page)
            insert_free(page &+ pages, run &- pages, flags, age) if run > pages
            return {page, flags & PageEntry::CLEAN != 0}
          end
          link = e.value.next
        end
        cls += 1
      end
      {0_u32, false}
    end
  end
end
