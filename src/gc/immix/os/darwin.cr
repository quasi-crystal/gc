# macOS: Mach for the process' size and threads, `__ulock` for sleeping.
#
# (`mach_vm_remap` could move pages, but it isn't tried yet: a huge object that
# outgrows its slot is copied.)
require "c/dlfcn"
require "./copying"

lib LibGCImmix
  # `__ulock` isn't documented, but libc++ and the runtimes of other languages
  # depend on it. The public `os_sync_wait_on_address` needs macOS 14.4.
  UL_COMPARE_AND_WAIT  =          1
  ULF_WAKE_ALL         =      0x100
  ULF_NO_ERRNO         = 0x01000000
  KERN_SUCCESS         =          0
  MACH_TASK_BASIC_INFO =         20

  struct MachTaskBasicInfo
    virtual_size : UInt64
    resident_size : UInt64
    resident_size_max : UInt64
    user_time : UInt32[2]
    system_time : UInt32[2]
    policy : Int32
    suspend_count : Int32
  end

  $mach_task_self_ : UInt32

  fun __ulock_wait(operation : UInt32, address : Void*, value : UInt64, timeout : UInt32) : LibC::Int
  fun __ulock_wake(operation : UInt32, address : Void*, wake_value : UInt64) : LibC::Int
  fun os_unfair_lock_lock(lock : UInt32*) : Void
  fun os_unfair_lock_trylock(lock : UInt32*) : Bool
  fun os_unfair_lock_unlock(lock : UInt32*) : Void
  fun task_info(task : UInt32, flavor : UInt32, info : Void*, count : UInt32*) : Int32
end

module GC::Immix
  module OS
    # Sleeps until `wake` is called for *word*, unless its value isn't *value*
    # (any more). May return early.
    def self.wait(word : UInt32*, value : UInt32) : Nil
      LibGCImmix.__ulock_wait(LibGCImmix::UL_COMPARE_AND_WAIT | LibGCImmix::ULF_NO_ERRNO, word.as(Void*), value.to_u64, 0)
    end

    # Wakes at least *count* threads sleeping on *word*, if there are that many
    # (there is no call for a number between one and all).
    def self.wake(word : UInt32*, count : Int32) : Nil
      return if count <= 0
      operation = LibGCImmix::UL_COMPARE_AND_WAIT | LibGCImmix::ULF_NO_ERRNO
      operation |= LibGCImmix::ULF_WAKE_ALL if count > 1
      LibGCImmix.__ulock_wake(operation, word.as(Void*), 0_u64)
    end

    private def self.task_info : LibGCImmix::MachTaskBasicInfo
      info = LibGCImmix::MachTaskBasicInfo.new
      count = (sizeof(LibGCImmix::MachTaskBasicInfo).unsafe_div(4)).to_u32!
      LibGCImmix.task_info(LibGCImmix.mach_task_self_, LibGCImmix::MACH_TASK_BASIC_INFO, pointerof(info).as(Void*), pointerof(count))
      info
    end

    # The address space in use. (Only asked for if it is limited.)
    def self.mapped_bytes : UInt64
      task_info.virtual_size
    end

    # The physical memory in use (RSS), 0 if unknown.
    def self.resident_bytes : UInt64
      task_info.resident_size
    end

    def self.available_cpus : UInt64
      online_cpus
    end

    def self.cpu_quota : UInt64
      UInt64::MAX
    end

    # `pthread_mutex_t` must not be all zero here.
    struct Mutex
      @lock : UInt32 # os_unfair_lock

      def initialize
        @lock = 0_u32
      end

      @[AlwaysInline]
      def try_lock : Bool
        LibGCImmix.os_unfair_lock_trylock(pointerof(@lock))
      end

      @[AlwaysInline]
      def lock : Nil
        LibGCImmix.os_unfair_lock_lock(pointerof(@lock))
      end

      @[AlwaysInline]
      def unlock : Nil
        LibGCImmix.os_unfair_lock_unlock(pointerof(@lock))
      end

      # Makes it free again, whoever held it (after `fork`).
      def reset : Nil
        @lock = 0_u32
      end
    end
  end
end

lib LibGCImmix
  fun errno_location = __error : LibC::Int*
end
