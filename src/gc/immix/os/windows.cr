# Windows 10 or later, like Crystal.
#
# Memory is reserved and committed with `VirtualAlloc`. Committed memory counts
# against the system's commit limit from the start, whether it is used or not, so
# free memory is decommitted (`OS.decommit`).
#
# What fails here must not change the calling code's `GetLastError`: an
# allocation can come between a failed call and the look at its error.
require "c/errhandlingapi"
require "c/fileapi"
require "c/handleapi"
require "c/memoryapi"
require "c/processenv"
require "c/processthreadsapi"
require "c/profileapi"
require "c/synchapi"
require "c/sysinfoapi"
require "c/winbase"
require "./copying"

lib LibC
  fun getenv(name : Char*) : Char*
end

lib LibGCImmix
  PAGE_NOACCESS    =       0x01
  PAGE_READWRITE   =       0x04
  STD_ERROR_HANDLE = 0xfffffff4 # (DWORD) -12
  ALL_PROCESSORS   =     0xffff # ALL_PROCESSOR_GROUPS
  INFINITE         = 0xffffffff

  struct MemoryStatusEx
    length : UInt32
    memory_load : UInt32
    total_phys : UInt64
    avail_phys : UInt64
    total_page_file : UInt64
    avail_page_file : UInt64
    total_virtual : UInt64
    avail_virtual : UInt64
    avail_extended_virtual : UInt64
  end

  struct ProcessMemoryCounters
    cb : UInt32
    page_fault_count : UInt32
    peak_working_set_size : LibC::SizeT
    working_set_size : LibC::SizeT
    quota_peak_paged_pool_usage : LibC::SizeT
    quota_paged_pool_usage : LibC::SizeT
    quota_peak_non_paged_pool_usage : LibC::SizeT
    quota_non_paged_pool_usage : LibC::SizeT
    pagefile_usage : LibC::SizeT
    peak_pagefile_usage : LibC::SizeT
  end

  fun DiscardVirtualMemory(address : Void*, size : LibC::SizeT) : UInt32
  fun GlobalMemoryStatusEx(status : MemoryStatusEx*) : Int32
  fun K32GetProcessMemoryInfo(process : Void*, counters : ProcessMemoryCounters*, size : UInt32) : Int32
  fun GetProcessAffinityMask(process : Void*, process_mask : LibC::SizeT*, system_mask : LibC::SizeT*) : Int32
  fun GetActiveProcessorCount(group : UInt16) : UInt32
  fun TryAcquireSRWLockExclusive(lock : Void**) : UInt8
  fun AcquireSRWLockExclusive(lock : Void**) : Void
  fun ReleaseSRWLockExclusive(lock : Void**) : Void
  fun CreateThread(attributes : Void*, stack_size : LibC::SizeT, start : Void* -> UInt32, arg : Void*, flags : UInt32, id : UInt32*) : Void*
end

module GC::Immix
  module OS
    # Calls the block and restores the thread's last error.
    @[AlwaysInline]
    def self.keep_error(&)
      error = LibC.GetLastError
      result = yield
      LibC.SetLastError(error)
      result
    end

    private def self.query_page_size : UInt64
      LibC.GetNativeSystemInfo(out info)
      info.dwPageSize.to_u64!
    end

    def self.physical_memory : UInt64
      status = LibGCImmix::MemoryStatusEx.new
      status.length = sizeof(LibGCImmix::MemoryStatusEx).to_u32!
      LibGCImmix.GlobalMemoryStatusEx(pointerof(status)) != 0 ? status.total_phys : 0_u64
    end

    # (The limits of job objects are on committed memory.)
    def self.address_space_limit : UInt64
      UInt64::MAX
    end

    # The address space in use. (Only asked for if it is limited.)
    def self.mapped_bytes : UInt64
      0_u64
    end

    # The physical memory in use (the working set), 0 if unknown.
    def self.resident_bytes : UInt64
      keep_error do
        counters = LibGCImmix::ProcessMemoryCounters.new
        counters.cb = sizeof(LibGCImmix::ProcessMemoryCounters).to_u32!
        LibGCImmix.K32GetProcessMemoryInfo(LibC.GetCurrentProcess, pointerof(counters), counters.cb)
        counters.working_set_size.to_u64!
      end
    end

    def self.available_cpus : UInt64
      keep_error do
        # both masks are 0 if the process uses more than one processor group
        if LibGCImmix.GetProcessAffinityMask(LibC.GetCurrentProcess, out mask, out _) != 0 && mask != 0
          mask.popcount.to_u64!
        else
          Math.max(LibGCImmix.GetActiveProcessorCount(LibGCImmix::ALL_PROCESSORS.to_u16!), 1_u32).to_u64!
        end
      end
    end

    # (The CPU limits of job objects aren't looked at.)
    def self.cpu_quota : UInt64
      UInt64::MAX
    end

    # Reserves *size* bytes of address space without committing, at *address* if that
    # is free (0: anywhere); null on failure.
    def self.reserve(size : UInt64, address : UInt64 = 0_u64) : UInt8*
      keep_error do
        LibC.VirtualAlloc(Pointer(Void).new(address), size, LibC::MEM_RESERVE, LibGCImmix::PAGE_NOACCESS).as(UInt8*)
      end
    end

    # Makes reserved memory accessible; fresh pages read as zero, and those that
    # are committed already keep their contents.
    def self.commit(ptr : UInt8*, size : UInt64) : Bool
      start = Immix.align_down(ptr.address, page_size)
      size = Immix.align_up(ptr.address &+ size, page_size) &- start
      return false unless commit_pages(start, size)
      Atomics.add(obtained_from_os_counter, size)
      true
    end

    private def self.commit_pages(start : UInt64, size : UInt64) : Bool
      keep_error do
        !LibC.VirtualAlloc(Pointer(Void).new(start), size, LibC::MEM_COMMIT, LibGCImmix::PAGE_READWRITE).null?
      end
    end

    # See `os.cr`.
    def self.decommit(ptr : UInt8*, size : UInt64) : Bool
      Immix.assert (ptr.address | size) & (page_size &- 1) == 0
      keep_error { LibC.VirtualFree(ptr.as(Void*), size, LibC::MEM_DECOMMIT) } != 0
    end

    def self.recommit(ptr : UInt8*, size : UInt64) : Bool
      commit_pages(ptr.address, size)
    end

    def self.discard_contents(ptr : UInt8*, size : UInt64) : Nil
      start, stop = whole_pages(ptr, size)
      keep_error { LibGCImmix.DiscardVirtualMemory(Pointer(Void).new(start), stop &- start) } if start < stop
    end

    # Returns the physical memory of the whole system pages in the range to the
    # OS and zeroes the rest, so that all of it reads as zero; it stays
    # accessible. False means the range must still be treated as dirty.
    # (Only `OS.move` and the specs use this: the spaces decommit.)
    def self.discard(ptr : UInt8*, size : UInt64) : Bool
      start, stop = whole_pages(ptr, size)
      return false if start >= stop
      return false unless decommit(Pointer(UInt8).new(start), stop &- start)
      Debug.fatal("cannot commit %zu bytes again", stop &- start) unless commit_pages(start, stop &- start)
      clear_edges(ptr, size, start, stop)
      true
    end

    # Unmaps what `reserve` or `try_map` returned, all of it.
    def self.release(ptr : UInt8*, size : UInt64) : Nil
      keep_error { LibC.VirtualFree(ptr.as(Void*), 0, LibC::MEM_RELEASE) }
    end

    # Like `map`, but null on failure.
    def self.try_map(size : UInt64) : UInt8*
      keep_error do
        LibC.VirtualAlloc(nil, size, LibC::MEM_RESERVE | LibC::MEM_COMMIT, LibGCImmix::PAGE_READWRITE).as(UInt8*)
      end
    end

    @@ticks_per_second = uninitialized Int64

    def self.monotonic_ns : UInt64
      if @@ticks_per_second == 0
        LibC.QueryPerformanceFrequency(out frequency)
        @@ticks_per_second = frequency
      end
      LibC.QueryPerformanceCounter(out ticks)
      per_second = @@ticks_per_second.to_u64!
      seconds = ticks.to_u64!.unsafe_div(per_second)
      rest = ticks.to_u64!.unsafe_mod(per_second)
      # (split up, as the product would overflow after some days)
      seconds &* 1_000_000_000 &+ (rest &* 1_000_000_000).unsafe_div(per_second)
    end

    @[AlwaysInline]
    def self.yield : Nil
      LibC.SwitchToThread
    end

    # A semaphore, instead of `WaitOnAddress`: that keeps its waiters in lists in
    # user space, behind locks that a stopped thread may hold.
    #
    # There is only one, so *word* must be the same one everywhere: the epoch that
    # helpers wait for (`Markers`).
    @@semaphore = uninitialized Void*

    # Called by `Threads` before there are any helpers.
    def self.create_semaphore : Nil
      return unless @@semaphore.null?
      @@semaphore = LibC.CreateSemaphoreA(nil, 0, Int32::MAX, nil).as(Void*)
      Debug.fatal("CreateSemaphore failed: %u", LibC.GetLastError) if @@semaphore.null?
    end

    # Sleeps until `wake` is called, unless the value of *word* isn't *value* (any
    # more). May return early: a `wake` counts even if nobody was asleep.
    def self.wait(word : UInt32*, value : UInt32) : Nil
      return if Atomics.load(word) != value
      LibC.WaitForSingleObject(@@semaphore, LibGCImmix::INFINITE)
    end

    # Wakes up to *count* threads.
    def self.wake(word : UInt32*, count : Int32) : Nil
      LibC.ReleaseSemaphore(@@semaphore, count, nil) if count > 0
    end

    # Starts a thread that runs `Markers.worker_main(index)` and that the collector
    # doesn't know.
    def self.spawn_helper(index : Int32) : Bool
      keep_error do
        handle = LibGCImmix.CreateThread(nil, LibC::SizeT.new(0), ->(arg : Void*) {
          Markers.worker_main(arg.address.to_i32!)
          0_u32
        }, Pointer(Void).new(index.to_u64), 0, nil)
        LibC.CloseHandle(handle.as(LibC::HANDLE)) unless handle.null?
        !handle.null?
      end
    end

    # Past the C library, whose locks a stopped thread may hold.
    def self.write_error(ptr : UInt8*, size : Int32) : Nil
      keep_error do
        LibC.WriteFile(LibC.GetStdHandle(LibGCImmix::STD_ERROR_HANDLE), ptr.as(Void*), size, out _, nil)
      end
    end

    # Exits with the status of the C library's `abort`.
    def self.abort : NoReturn
      exit(3)
    end

    # Ends the process at once, without running `at_exit` handlers.
    def self.exit(status : Int32) : NoReturn
      LibC.TerminateProcess(LibC.GetCurrentProcess, status)
      LibC._exit(status)
    end

    struct Mutex
      @lock : Void* # SRWLOCK

      def initialize
        @lock = Pointer(Void).null
      end

      @[AlwaysInline]
      def try_lock : Bool
        LibGCImmix.TryAcquireSRWLockExclusive(pointerof(@lock)) != 0
      end

      @[AlwaysInline]
      def lock : Nil
        LibGCImmix.AcquireSRWLockExclusive(pointerof(@lock))
      end

      @[AlwaysInline]
      def unlock : Nil
        LibGCImmix.ReleaseSRWLockExclusive(pointerof(@lock))
      end
    end
  end
end
