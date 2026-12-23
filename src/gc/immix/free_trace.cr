module GC::Immix
  # `-Dgc_free_trace`: ring of the last `SIZE` frees, printed on `realloc`/`free`
  # errors so a double or premature free shows who freed the object (symbolize
  # frames with `addr2line -f -e <binary> <offset>`).
  module FreeTrace
    SIZE        = 65536
    FRAMES      =     8
    SLOT_MASK   = SIZE - 1 # SIZE is a power of two
    MAX_REPORTS = 6

    LIFO    = 1
    LIST    = 2
    LOCKED  = 3
    REALLOC = 4 # the old copy of an object `realloc` moved

    # Storage comes from zero-filled `OS.map`; no constructor runs.
    struct Entry
      @pointer = uninitialized UInt64
      @size = uninitialized UInt64
      @kind = uninitialized UInt64
      @thread = uninitialized UInt64
      # The reservation ticket identifies this use of the slot. It lets a
      # report reject an entry overwritten by ring wraparound while reading.
      @ticket = uninitialized UInt64
      @frames = uninitialized StaticArray(Void*, FRAMES)

      @[AlwaysInline]
      def frames : Void**
        pointerof(@frames).as(Void**)
      end
    end

    # Only this pointer is in static storage. The ring itself is mapped outside
    # the heap and outside every writable PT_LOAD, so its addresses are not roots.
    @@entries = uninitialized Entry*
    # Reservation tickets, not a publication counter: an entry becomes visible
    # only when its pointer is stored after all its other fields.
    @@next_ticket = uninitialized UInt64

    private def self.entries : Entry*
      entries = Atomics.load(pointerof(@@entries))
      return entries unless entries.null?

      bytes = SIZE.to_u64 &* sizeof(Entry)
      mapped = OS.map(bytes).as(Entry*)
      if Atomics.cas(pointerof(@@entries), Pointer(Entry).null, mapped)
        mapped
      else
        OS.release(mapped.as(UInt8*), bytes)
        Atomics.load(pointerof(@@entries))
      end
    end

    def self.record(pointer : UInt64, size : UInt64, kind : Int32) : Nil
      # Reserve first so a report that observes the ticket also joins the same
      # one-time mmap initialization; the CAS in `entries` chooses one ring.
      ticket = Atomics.add(pointerof(@@next_ticket), 1_u64)
      entries = self.entries
      e = entries + (ticket & SLOT_MASK)

      # Invalidate the previous pointer before publishing the new ticket, then
      # touch no payload until both are visible. All payload accesses are atomic
      # because a long report can race with wrap.
      Atomics.store(pointerof(e.value.@pointer), 0_u64)
      Atomics.store(pointerof(e.value.@ticket), ticket)
      frames = uninitialized StaticArray(Void*, FRAMES)
      i = 0
      while i < FRAMES
        frames[i] = Pointer(Void).null
        i += 1
      end
      LibGCImmix.backtrace(pointerof(frames).as(Void**), FRAMES)
      Atomics.store(pointerof(e.value.@size), size)
      Atomics.store(pointerof(e.value.@kind), kind.to_u64)
      Atomics.store(pointerof(e.value.@thread), LibC.pthread_self.to_u64!)
      i = 0
      while i < FRAMES
        Atomics.store(e.value.frames + i, frames[i])
        i += 1
      end

      # Sequential consistency makes this a release publication and pairs with
      # the report's acquire loads. The reservation above remains lock-free.
      Atomics.store(pointerof(e.value.@pointer), pointer)
    end

    # Prints the recorded frees of `[address, address + 1)`'s object, newest first.
    def self.report(address : UInt64) : Nil
      snapshot = Atomics.load(pointerof(@@next_ticket))
      n = snapshot < SIZE ? snapshot : SIZE.to_u64
      LibC.dprintf(2, "GC free trace: %llu frees recorded, looking for 0x%llx\n", snapshot, address)
      return if n == 0
      entries = self.entries
      found = 0
      k = 0_u64
      while k < n
        ticket = snapshot &- 1 &- k
        e = entries + (ticket & SLOT_MASK)
        p = Atomics.load(pointerof(e.value.@pointer))
        if p != 0 && Atomics.load(pointerof(e.value.@ticket)) == ticket
          size = Atomics.load(pointerof(e.value.@size))
          kind = Atomics.load(pointerof(e.value.@kind))
          thread = Atomics.load(pointerof(e.value.@thread))
          if address >= p && address < p &+ Math.max(size, GRANULE_SIZE.to_u64)
            frames = uninitialized StaticArray(Void*, FRAMES)
            i = 0
            while i < FRAMES
              frames[i] = Atomics.load(e.value.frames + i)
              i += 1
            end

            # A writer that wrapped to this slot changes its ticket before its
            # payload. Recheck both publication words before using the snapshot;
            # an overwritten entry is skipped rather than printed half-written.
            if Atomics.load(pointerof(e.value.@ticket)) == ticket &&
               Atomics.load(pointerof(e.value.@pointer)) == p
              LibC.dprintf(2, "-- free #%llu ago: 0x%llx, %llu bytes, %s, thread 0x%llx\n", k, p, size,
                kind_name(kind), thread)
              LibGCImmix.backtrace_symbols_fd(pointerof(frames).as(Void**), FRAMES, 2)
              found += 1
              break if found >= MAX_REPORTS
            end
          end
        end
        k &+= 1
      end
    end

    private def self.kind_name(kind : UInt64) : UInt8*
      case kind
      when LIFO    then "lifo".to_unsafe
      when LIST    then "list".to_unsafe
      when LOCKED  then "locked".to_unsafe
      when REALLOC then "realloc".to_unsafe
      else
        Debug.fatal("unknown free trace kind %llu", kind)
      end
    end
  end
end
