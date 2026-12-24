# What the Unix systems share: `mmap`, POSIX threads and `sysconf`.
require "c/fcntl"
require "c/pthread"
require "c/sched"
require "c/signal"
require "c/sys/mman"
require "c/sys/resource"
require "c/time"
require "c/unistd"

lib LibGCImmix
  {% if flag?(:linux) %}
    MAP_NORESERVE = 0x4000
    SIG_BLOCK     =      0
    SIG_UNBLOCK   =      1
    SC_PAGESIZE   =     30
    SC_PHYS_PAGES =     85
    RLIMIT_AS     =      9
  {% else %}
    # (OpenBSD defines it as 0, FreeBSD and DragonFly don't have it.)
    MAP_NORESERVE = {{ flag?(:darwin) || flag?(:netbsd) ? 0x40 : 0 }}
    SIG_BLOCK     = 1
    SIG_UNBLOCK   = 2
    {% if flag?(:darwin) %}
      SC_PAGESIZE         =  29
      SC_PHYS_PAGES       = 200
      SC_NPROCESSORS_ONLN =  58
    {% elsif flag?(:openbsd) %}
      SC_PAGESIZE         =  28
      SC_PHYS_PAGES       = 500
      SC_NPROCESSORS_ONLN = 503
    {% elsif flag?(:netbsd) %}
      SC_PAGESIZE         =   28
      SC_PHYS_PAGES       =  121
      SC_NPROCESSORS_ONLN = 1002
      RLIMIT_AS           =   10
    {% else %}
      SC_PAGESIZE         =  47
      SC_PHYS_PAGES       = 121
      SC_NPROCESSORS_ONLN =  58
      RLIMIT_AS           =  10
    {% end %}
  {% end %}
end

module GC::Immix
  module OS
    private def self.query_page_size : UInt64
      LibC.sysconf(LibGCImmix::SC_PAGESIZE).to_u64!
    end

    def self.physical_memory : UInt64
      pages = LibC.sysconf(LibGCImmix::SC_PHYS_PAGES)
      pages > 0 ? pages.to_u64! &* page_size : 0_u64
    end

    # The limit on the address space (`ulimit -v`), `UInt64::MAX` if none.
    # Darwin has the limit, but doesn't enforce it. OpenBSD has none: its limit
    # on data (`ulimit -d`) only counts what is committed.
    def self.address_space_limit : UInt64
      {% if flag?(:darwin) || flag?(:openbsd) %}
        UInt64::MAX
      {% else %}
        limit = uninitialized LibC::Rlimit
        return UInt64::MAX unless LibC.getrlimit(LibGCImmix::RLIMIT_AS, pointerof(limit)) == 0
        {% if flag?(:linux) %}
          limit.rlim_cur.to_u64!
        {% else %}
          # the BSDs' infinity is the biggest signed number
          limit.rlim_cur >= Int64::MAX.to_u64! ? UInt64::MAX : limit.rlim_cur.to_u64!
        {% end %}
      {% end %}
    end

    # Reserves *size* bytes of address space without committing, at *address* or
    # above if there is room (0: anywhere); null on failure.
    def self.reserve(size : UInt64, address : UInt64 = 0_u64) : UInt8*
      ptr = LibC.mmap(Pointer(Void).new(address), size, LibC::PROT_NONE,
        LibC::MAP_PRIVATE | LibC::MAP_ANON | LibGCImmix::MAP_NORESERVE, -1, 0)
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

    {% if flag?(:gc_decommit) %}
      # See `os.cr`.
      def self.decommit(ptr : UInt8*, size : UInt64) : Bool
        Immix.assert (ptr.address | size) & (page_size &- 1) == 0
        discard(ptr, size) && LibC.mprotect(ptr, size, LibC::PROT_NONE) == 0
      end

      def self.recommit(ptr : UInt8*, size : UInt64) : Bool
        LibC.mprotect(ptr, size, LibC::PROT_READ | LibC::PROT_WRITE) == 0
      end

      # Fills the memory with a pattern: it may hold anything.
      def self.discard_contents(ptr : UInt8*, size : UInt64) : Nil
        LibGCImmix.memset(ptr, 0xDB, size)
      end
    {% end %}

    # Unmaps what `reserve` or `try_map` returned, all of it.
    def self.release(ptr : UInt8*, size : UInt64) : Nil
      LibC.munmap(ptr, size)
    end

    # Like `map`, but null on failure.
    def self.try_map(size : UInt64) : UInt8*
      ptr = LibC.mmap(nil, size, LibC::PROT_READ | LibC::PROT_WRITE,
        LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0)
      ptr.address == UInt64::MAX ? Pointer(UInt8).null : ptr.as(UInt8*)
    end

    {% unless flag?(:linux) %}
      # Replaces pages with new ones, which read as zero. `MADV_DONTNEED` and its
      # relatives are only advice elsewhere than on Linux: the old contents can
      # come back.
      private def self.remap(start : UInt64, stop : UInt64) : Bool
        ptr = Pointer(Void).new(start)
        LibC.mmap(ptr, stop &- start, LibC::PROT_READ | LibC::PROT_WRITE,
          LibC::MAP_PRIVATE | LibC::MAP_ANON | LibC::MAP_FIXED | LibGCImmix::MAP_NORESERVE, -1, 0) == ptr
      end

      # Returns the physical memory of the whole system pages in the range to the
      # OS and zeroes the rest, so that all of it reads as zero; it stays
      # accessible. False means the range must still be treated as dirty (it has
      # no whole page, or the OS refused) and the discard retried later.
      def self.discard(ptr : UInt8*, size : UInt64) : Bool
        start, stop = whole_pages(ptr, size)
        return false if start >= stop || !remap(start, stop)
        clear_edges(ptr, size, start, stop)
        true
      end

      private def self.online_cpus : UInt64
        cpus = LibC.sysconf(LibGCImmix::SC_NPROCESSORS_ONLN)
        cpus > 0 ? cpus.to_u64! : 1_u64
      end

      # The start of the mapped memory that ends at *stop*, at most down to *limit*.
      # Asks the kernel to read a byte of each page (`mincore` doesn't exist on
      # OpenBSD, and doesn't fail for unmapped memory on Darwin).
      def self.lowest_mapped(stop : UInt64, limit : UInt64) : UInt64
        page = Immix.align_down(stop, page_size)
        fds = uninitialized StaticArray(LibC::Int, 2)
        return page unless LibC.pipe(fds) == 0
        while page >= limit &+ page_size && readable?(fds, page &- page_size)
          page &-= page_size
        end
        LibC.close(fds[0])
        LibC.close(fds[1])
        page
      end

      private def self.readable?(fds : StaticArray(LibC::Int, 2), address : UInt64) : Bool
        return false unless LibC.write(fds[1], Pointer(Void).new(address), 1) == 1
        byte = 0_u8
        LibC.read(fds[0], pointerof(byte).as(Void*), 1)
        true
      end
    {% end %}

    def self.monotonic_ns : UInt64
      LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out ts)
      ts.tv_sec.to_u64! &* 1_000_000_000 &+ ts.tv_nsec.to_u64!
    end

    @[AlwaysInline]
    def self.yield : Nil
      LibC.sched_yield
    end

    # Starts a thread that runs `Markers.worker_main(index)` and that the collector
    # doesn't know. It must not handle signals: all are blocked meanwhile, since a
    # new thread inherits the mask.
    def self.spawn_helper(index : Int32) : Bool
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

    def self.write_error(ptr : UInt8*, size : Int32) : Nil
      LibC.write(2, ptr.as(Void*), size)
    end

    def self.abort : NoReturn
      LibGCImmix.abort
    end

    # Ends the process at once, without running `at_exit` handlers.
    def self.exit(status : Int32) : NoReturn
      LibC._exit(status)
    end

    {% if flag?(:linux) && !flag?(:gc_futex_mutex) %}
      # A lock without spinning.
      struct Mutex
        @mutex : LibC::PthreadMutexT

        def initialize
          @mutex = uninitialized LibC::PthreadMutexT
        end

        @[AlwaysInline]
        def try_lock : Bool
          LibC.pthread_mutex_trylock(pointerof(@mutex)) == 0
        end

        @[AlwaysInline]
        def lock : Nil
          LibC.pthread_mutex_lock(pointerof(@mutex))
        end

        @[AlwaysInline]
        def unlock : Nil
          LibC.pthread_mutex_unlock(pointerof(@mutex))
        end

        # Makes it free again, whoever held it (after `fork`).
        def reset : Nil
          LibC.pthread_mutex_init(pointerof(@mutex), nil)
        end
      end
    {% elsif !flag?(:darwin) %}
      # A lock without spinning. The BSDs' `pthread_mutex_t` isn't usable here: an
      # all-zero one is invalid on NetBSD, and on the others the first use of one
      # calls `malloc`. (From Drepper, "Futexes Are Tricky".)
      struct Mutex
        @state : UInt32 # 0: free, 1: locked, 2: locked, and somebody may be asleep

        def initialize
          @state = 0_u32
        end

        @[AlwaysInline]
        def try_lock : Bool
          Atomics.cas(pointerof(@state), 0_u32, 1_u32)
        end

        @[AlwaysInline]
        def lock : Nil
          lock_slow unless try_lock
        end

        @[NoInline]
        private def lock_slow : Nil
          until Atomics.exchange(pointerof(@state), 2_u32) == 0
            OS.wait(pointerof(@state), 2_u32)
          end
        end

        @[AlwaysInline]
        def unlock : Nil
          OS.wake(pointerof(@state), 1) if Atomics.exchange(pointerof(@state), 0_u32) == 2
        end

        # Makes it free again, whoever held it (after `fork`).
        def reset : Nil
          @state = 0_u32
        end
      end
    {% end %}
  end
end
