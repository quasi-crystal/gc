# Linux: memory that `madvise` returns, moving pages, huge pages, futexes and
# `/proc`.

lib LibGCImmix
  MADV_NOHUGEPAGE  = 15
  MREMAP_MAYMOVE   =  1
  MREMAP_FIXED     =  2
  MREMAP_DONTUNMAP =  4
  ENOMEM           = 12
  EFAULT           = 14
  SYS_FUTEX        = {{ flag?(:aarch64) ? 98 : 202 }}
  FUTEX_WAIT       = 128 # FUTEX_PRIVATE_FLAG
  FUTEX_WAKE       = 129

  fun errno_location = __errno_location : LibC::Int*
  fun mincore(address : Void*, size : LibC::SizeT, vec : UInt8*) : LibC::Int
  fun syscall(number : LibC::Long, ...) : LibC::Long
  fun sched_getaffinity(pid : LibC::PidT, size : LibC::SizeT, mask : Void*) : LibC::Int
  fun mremap(old_address : Void*, old_size : LibC::SizeT, new_size : LibC::SizeT, flags : LibC::Int, ...) : Void*
end

module GC::Immix
  module OS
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

    # The CPUs that the process may run on.
    def self.available_cpus : UInt64
      mask = uninitialized StaticArray(UInt64, 16) # 1024 CPUs
      return 1_u64 unless LibGCImmix.sched_getaffinity(0, sizeof(typeof(mask)), mask.to_unsafe.as(Void*)) == 0
      count = 0_u64
      mask.each { |word| count &+= word.popcount.to_u64! }
      count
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
      Math.max((quota &+ period &- 1).unsafe_div(period), 1_u64)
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

    # Returns the physical memory of the whole system pages in the range to the
    # OS and zeroes the rest, so that all of it reads as zero; it stays
    # accessible. False means the range must still be treated as dirty (it has
    # no whole page, or the OS refused) and the discard retried later.
    def self.discard(ptr : UInt8*, size : UInt64) : Bool
      start, stop = whole_pages(ptr, size)
      return false if start >= stop
      return false unless LibC.madvise(Pointer(Void).new(start), stop &- start, LibC::MADV_DONTNEED) == 0
      clear_edges(ptr, size, start, stop)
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
      error = result.address == UInt64::MAX ? LibGCImmix.errno_location.value : 0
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

    # Sleeps until `wake` is called for *word*, unless its value isn't *value*
    # (any more). May return early.
    def self.wait(word : UInt32*, value : UInt32) : Nil
      LibGCImmix.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAIT, value, Pointer(Void).null)
    end

    # Wakes up to *count* threads sleeping on *word*.
    def self.wake(word : UInt32*, count : Int32) : Nil
      LibGCImmix.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAKE, count)
    end
  end
end
