module GC::Immix
  module OS
    @@page_size = uninitialized UInt64

    # The size of the system's pages: 4 KiB, or 16 or 64 KiB on some aarch64
    # kernels. Every mapping starts at a multiple of it.
    def self.page_size : UInt64
      size = @@page_size
      size = @@page_size = LibC.sysconf(LibGCImmix::SC_PAGESIZE).to_u64! if size == 0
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

    # The limit on the address space (`ulimit -v`), `UInt64::MAX` if none.
    def self.address_space_limit : UInt64
      limit = uninitialized LibC::Rlimit
      return UInt64::MAX unless LibC.getrlimit(LibGCImmix::RLIMIT_AS, pointerof(limit)) == 0
      limit.rlim_cur.to_u64!
    end

    # The address space in use, which counts against the limit; a guess if
    # `/proc` isn't there.
    def self.mapped_bytes : UInt64
      bytes = process_bytes(0)
      bytes == 0 ? 64_u64 << 20 : bytes
    end

    # The physical memory in use (RSS), 0 if unknown.
    def self.resident_bytes : UInt64
      process_bytes(1)
    end

    # The number at *index* in `/proc/self/statm`, in bytes; 0 on failure.
    private def self.process_bytes(index : Int32) : UInt64
      buffer = uninitialized StaticArray(UInt8, 64)
      length = read_file("/proc/self/statm".to_unsafe, buffer.to_unsafe, buffer.size)
      i = 0
      index.times do
        parse_number(buffer.to_unsafe, length, pointerof(i))
        i &+= 1
      end
      parse_number(buffer.to_unsafe, length, pointerof(i)) &* page_size
    end

    # The start of the mapped memory that ends at *stop*, at most down to *limit*.
    def self.lowest_mapped(stop : UInt64, limit : UInt64) : UInt64
      residency = uninitialized StaticArray(UInt8, 512)
      page = Immix.align_down(stop, page_size)
      size = residency.size.to_u64! &* page_size
      while size >= page_size
        if size <= page &- limit && LibGCImmix.mincore(Pointer(Void).new(page &- size), size, residency.to_unsafe) == 0
          page &-= size
        else
          size >>= 1
        end
      end
      page
    end

    # The CPUs' worth of time per second that the process may use, rounded up:
    # the lowest quota of its control group (v2) and the groups above it.
    # `UInt64::MAX` without one.
    def self.cpu_quota : UInt64
      path = uninitialized StaticArray(UInt8, 1024)
      prefix = "/sys/fs/cgroup"
      LibGCImmix.memcpy(path.to_unsafe, prefix.to_unsafe, prefix.bytesize)
      # "0::/path of the group\n"; the path is relative to the container's group
      # in a container
      group = path.to_unsafe + prefix.bytesize
      room = path.size - prefix.bytesize - 16 # for the file name
      length = read_file("/proc/self/cgroup".to_unsafe, group, room)
      if length > 4 && group[0] == '0'.ord && group[1] == ':'.ord && group[2] == ':'.ord && group[length - 1] == '\n'.ord
        length -= 4
        LibGCImmix.memmove(group, group + 3, length)
      else
        length = 0
      end

      quota = UInt64::MAX
      loop do
        length -= 1 if length > 0 && group[length - 1] == '/'.ord
        name = "/cpu.max"
        LibGCImmix.memcpy(group + length, name.to_unsafe, name.bytesize + 1)
        quota = Math.min(quota, read_quota(path.to_unsafe))
        return quota if length == 0
        while length > 0 && group[length - 1] != '/'.ord
          length -= 1
        end
      end
    end

    # The quota in a file like `cpu.max` ("max 100000" or "150000 100000": the
    # time in microseconds in each period), in CPUs, rounded up.
    def self.read_quota(path : UInt8*) : UInt64
      buffer = uninitialized StaticArray(UInt8, 64)
      length = read_file(path, buffer.to_unsafe, buffer.size)
      i = 0
      quota = parse_number(buffer.to_unsafe, length, pointerof(i))
      return UInt64::MAX if i == 0 || i >= length || buffer.to_unsafe[i] != ' '.ord
      i += 1
      period = parse_number(buffer.to_unsafe, length, pointerof(i))
      return UInt64::MAX if period == 0
      Math.max((quota &+ period &- 1) // period, 1_u64)
    end

    # Reads up to *size* bytes; 0 if that fails.
    private def self.read_file(path : UInt8*, buffer : UInt8*, size : Int32) : Int32
      fd = LibC.open(path, LibC::O_RDONLY)
      return 0 if fd < 0
      length = LibC.read(fd, buffer.as(Void*), size)
      LibC.close(fd)
      length < 0 ? 0 : length.to_i32!
    end

    # The number at *index*, which is moved behind its digits.
    private def self.parse_number(buffer : UInt8*, length : Int32, index : Int32*) : UInt64
      number = 0_u64
      while index.value < length && buffer[index.value] >= '0'.ord && buffer[index.value] <= '9'.ord
        number = number &* 10 &+ (buffer[index.value] &- '0'.ord)
        index.value += 1
      end
      number
    end

    def self.physical_memory : UInt64
      pages = LibC.sysconf(LibGCImmix::SC_PHYS_PAGES)
      pages > 0 ? pages.to_u64! &* page_size : 0_u64
    end

    # Whether *size* bytes of address space can be reserved now.
    def self.reservable?(size : UInt64) : Bool
      ptr = reserve(size)
      return false if ptr.null?
      release(ptr, size)
      true
    end

    # Reserves *size* bytes of address space without committing; null on failure.
    def self.reserve(size : UInt64) : UInt8*
      ptr = LibC.mmap(nil, size, LibC::PROT_NONE,
        LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS | LibGCImmix::MAP_NORESERVE, -1, 0)
      ptr.address == UInt64::MAX ? Pointer(UInt8).null : ptr.as(UInt8*)
    end

    # Makes reserved memory accessible; fresh pages read as zero. Commits whole
    # system pages: the spaces never use their first page or block, so their
    # first commit may start inside one.
    def self.commit(ptr : UInt8*, size : UInt64) : Bool
      start = Immix.align_down(ptr.address, page_size)
      size = Immix.align_up(ptr.address &+ size, page_size) &- start
      return false unless LibC.mprotect(Pointer(Void).new(start), size, LibC::PROT_READ | LibC::PROT_WRITE) == 0
      Atomics.add(obtained_from_os_counter, size)
      true
    end

    # Returns the physical memory of the whole system pages in the range to the
    # OS and zeroes the rest, so that all of it reads as zero; it stays
    # accessible. False means the range must still be treated as dirty (it has
    # no whole page, or the OS refused) and the discard retried later.
    def self.discard(ptr : UInt8*, size : UInt64) : Bool
      # inward: the kernel rejects a start inside a page, but rounds the length
      # up, which would zero what follows the range
      start = Immix.align_up(ptr.address, page_size)
      stop = Immix.align_down(ptr.address &+ size, page_size)
      return false if start >= stop
      return false unless LibC.madvise(Pointer(Void).new(start), stop &- start, LibC::MADV_DONTNEED) == 0
      head = start &- ptr.address
      tail = ptr.address &+ size &- stop
      LibGCImmix.memset(ptr, 0, head) if head > 0
      LibGCImmix.memset(Pointer(Void).new(stop), 0, tail) if tail > 0
      true
    end

    # Asks for transparent huge pages (best effort, fails silently without THP);
    # cuts the TLB misses of marking, which touches heap and bitmaps at random.
    # Only with 4 KiB pages: huge pages have 32 MiB with 16 KiB pages and
    # 512 MiB with 64 KiB ones, far more than the collector commits at a time.
    def self.use_huge_pages(ptr : UInt8*, size : UInt64) : Nil
      return if page_size != PAGE_SIZE
      LibC.madvise(ptr, size, LibC::MADV_HUGEPAGE)
    end

    # Undoes `use_huge_pages`. The kernel fills huge pages up in the background
    # as soon as one of their pages is in use, so without this it would bring
    # most discarded memory back within minutes.
    def self.avoid_huge_pages(ptr : UInt8*, size : UInt64) : Nil
      return if page_size != PAGE_SIZE
      LibC.madvise(ptr, size, LibGCImmix::MADV_NOHUGEPAGE)
    end

    # The answer of `can_move?`: 0 = not known yet, 1 = yes, 2 = no.
    @@can_move = uninitialized Int32

    # Whether the OS can move pages and leave the source mapped (Linux 5.7).
    # Probes with an unmapped source: a kernel that knows `MREMAP_DONTUNMAP`
    # looks for its mapping (`EFAULT`), others already reject the flags. So a
    # move that fails later, for want of memory or mappings, isn't mistaken
    # for a missing feature. (The target is only a hint and stays untouched,
    # but it must not overlap the source. musl passes 0 instead without
    # `MREMAP_FIXED`, so the source is the second page, which isn't mapped either.)
    def self.can_move? : Bool
      return @@can_move == 1 if @@can_move != 0
      flags = LibGCImmix::MREMAP_MAYMOVE | LibGCImmix::MREMAP_DONTUNMAP
      result = LibGCImmix.mremap(Pointer(Void).new(page_size), page_size, page_size, flags, Pointer(Void).new(1_u64 << 30))
      error = result.address == UInt64::MAX ? LibGCImmix.__errno_location.value : 0
      # out of mappings: says nothing about the feature, ask again next time
      return false if error == LibGCImmix::ENOMEM
      @@can_move = error == LibGCImmix::EFAULT ? 1 : 2
      @@can_move == 1
    end

    # Moves the contents of [*from*, *from* + *size*) to *to*; *from* stays
    # mapped and reads as zero. Both are aligned to `HUGE_PAGE_SIZE`.
    #
    # Moves one huge page at a time: pages keep the mapping they came with, so
    # an object that grew after a move spans several, and before Linux 6.17
    # `mremap` rejects a source that does. Since objects grow and move in whole
    # huge pages, a single one never spans two. A call takes about 2 us,
    # 1-2% of copying the page.
    #
    # A part that can't be moved is copied, so this always succeeds.
    def self.move(from : UInt8*, to : UInt8*, size : UInt64) : Nil
      flags = LibGCImmix::MREMAP_MAYMOVE | LibGCImmix::MREMAP_FIXED | LibGCImmix::MREMAP_DONTUNMAP
      offset = 0_u64
      while offset < size
        part = Math.min(size &- offset, HUGE_PAGE_SIZE.to_u64)
        if LibGCImmix.mremap(from + offset, part, part, flags, to + offset).address == UInt64::MAX
          copy_part(from + offset, to + offset, part)
        end
        offset &+= part
      end
    end

    # The failed `mremap` left the source alone, but may have unmapped the
    # target.
    @[NoInline]
    private def self.copy_part(from : UInt8*, to : UInt8*, size : UInt64) : Nil
      ptr = LibC.mmap(to, size, LibC::PROT_READ | LibC::PROT_WRITE,
        LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS | LibC::MAP_FIXED | LibGCImmix::MAP_NORESERVE, -1, 0)
      Debug.fatal("mmap of %p (%zu bytes) failed after mremap failed", to, size) if ptr != to.as(Void*)
      LibGCImmix.memcpy(to, from, size)
      LibGCImmix.memset(from, 0, size) unless discard(from, size)
    end

    # Exchanges the contents of [*a*, *a* + *size*) and [*b*, *b* + *size*) via
    # *scratch* (must be reserved for the purpose), which reads as zero after.
    def self.swap(a : UInt8*, b : UInt8*, scratch : UInt8*, size : UInt64) : Nil
      move(b, scratch, size)
      move(a, b, size)
      move(scratch, a, size)
    end

    # Sleeps until `wake` is called for *word*, unless its value isn't *value*
    # (any more). May return early.
    def self.wait(word : UInt32*, value : UInt32) : Nil
      LibGCImmix.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAIT, value, Pointer(Void).null)
    end

    # Wakes up to *count* threads sleeping on *word*.
    def self.wake(word : UInt32*, count : Int32) : Nil
      LibGCImmix.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAKE, count)
    end

    def self.release(ptr : UInt8*, size : UInt64) : Nil
      LibC.munmap(ptr, size)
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
    def reserve(size : UInt64, align : UInt64 = PAGE_SIZE.to_u64) : Bool
      size = Immix.align_up(size, PAGE_SIZE.to_u64)
      raw = OS.reserve(size + align)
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

module GC::Immix::OS
  # Maps *size* bytes of zeroed, committed memory outside the heap.
  def self.map(size : UInt64) : UInt8*
    ptr = try_map(size)
    Debug.fatal("mmap of %zu bytes failed", size) if ptr.null?
    ptr
  end

  # Like `map`, but null on failure.
  def self.try_map(size : UInt64) : UInt8*
    ptr = LibC.mmap(nil, size, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANONYMOUS, -1, 0)
    ptr.address == UInt64::MAX ? Pointer(UInt8).null : ptr.as(UInt8*)
  end
end
