# FreeBSD, NetBSD, OpenBSD and DragonFly.
#
# None of them can move pages like `mremap` with `MREMAP_DONTUNMAP`. FreeBSD
# makes superpages by itself; the others have none.
require "c/sysctl"
{% if flag?(:freebsd) %}
  require "c/sys/cpuset"
{% end %}
require "./copying"

lib LibGCImmix
  CTL_KERN      = 1
  KERN_PROC_PID = 1

  {% if flag?(:dragonfly) %}
    fun errno_location = __errno_location : LibC::Int*
    fun umtx_sleep(word : Int32*, value : LibC::Int, timeout : LibC::Int) : LibC::Int
    fun umtx_wakeup(word : Int32*, count : LibC::Int) : LibC::Int
  {% elsif flag?(:freebsd) %}
    UMTX_OP_WAIT_UINT_PRIVATE = 15
    UMTX_OP_WAKE_PRIVATE      = 16
    # `struct kinfo_proc`
    KERN_PROC       =   14
    KINFO_PROC_SIZE = 1088
    KI_SIZE         =  256 # bytes, 64 bits
    KI_RSSIZE       =  264 # pages, 64 bits

    fun errno_location = __error : LibC::Int*
    fun _umtx_op(object : Void*, op : LibC::Int, value : LibC::ULong, address : Void*, address2 : Void*) : LibC::Int
  {% elsif flag?(:netbsd) %}
    SYS_FUTEX  = 166 # since NetBSD 10
    FUTEX_WAIT = 128 # FUTEX_PRIVATE_FLAG
    FUTEX_WAKE = 129
    # `struct kinfo_proc2`
    KERN_PROC       =  47 # KERN_PROC2
    KINFO_PROC_SIZE = 680
    P_VM_RSSIZE     = 432 # pages, 32 bits

    fun errno_location = __errno : LibC::Int*
  {% elsif flag?(:openbsd) %}
    FUTEX_WAIT = 129 # FUTEX_PRIVATE_FLAG
    FUTEX_WAKE = 130
    # `struct kinfo_proc`
    KERN_PROC       =  66
    KINFO_PROC_SIZE = 648
    P_VM_RSSIZE     = 384 # pages, 32 bits

    fun errno_location = __errno : LibC::Int*
    fun futex(word : UInt32*, op : LibC::Int, value : LibC::Int, timeout : Void*, word2 : UInt32*) : LibC::Int
  {% end %}
end

module GC::Immix
  module OS
    # Sleeps until `wake` is called for *word*, unless its value isn't *value*
    # (any more). May return early.
    def self.wait(word : UInt32*, value : UInt32) : Nil
      {% if flag?(:freebsd) %}
        LibGCImmix._umtx_op(word.as(Void*), LibGCImmix::UMTX_OP_WAIT_UINT_PRIVATE, value, nil, nil)
      {% elsif flag?(:dragonfly) %}
        LibGCImmix.umtx_sleep(word.as(Int32*), value.to_i32!, 0)
      {% elsif flag?(:netbsd) %}
        LibC.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAIT, value, Pointer(Void).null, Pointer(Void).null, 0, 0)
      {% elsif flag?(:openbsd) %}
        LibGCImmix.futex(word, LibGCImmix::FUTEX_WAIT, value.to_i32!, nil, nil)
      {% end %}
    end

    # Sleeps for about 50 us (`yield` isn't enough to let other threads run).
    def self.nap : Nil
      time = uninitialized LibC::Timespec
      time.tv_sec = typeof(time.tv_sec).new!(0)
      time.tv_nsec = typeof(time.tv_nsec).new!(50_000)
      LibC.nanosleep(pointerof(time), nil)
    end

    # Wakes up to *count* threads sleeping on *word*.
    def self.wake(word : UInt32*, count : Int32) : Nil
      {% if flag?(:freebsd) %}
        LibGCImmix._umtx_op(word.as(Void*), LibGCImmix::UMTX_OP_WAKE_PRIVATE, count.to_u64!, nil, nil)
      {% elsif flag?(:dragonfly) %}
        # (0 would wake all)
        LibGCImmix.umtx_wakeup(word.as(Int32*), count) if count > 0
      {% elsif flag?(:netbsd) %}
        LibC.syscall(LibGCImmix::SYS_FUTEX, word, LibGCImmix::FUTEX_WAKE, count, Pointer(Void).null, Pointer(Void).null, 0, 0)
      {% elsif flag?(:openbsd) %}
        LibGCImmix.futex(word, LibGCImmix::FUTEX_WAKE, count, nil, nil)
      {% end %}
    end

    {% if flag?(:dragonfly) %}
      # Not implemented: a guess, and "unknown".
      def self.mapped_bytes : UInt64
        64_u64 << 20
      end

      def self.resident_bytes : UInt64
        0_u64
      end
    {% else %}
      # The address space in use, which counts against the limit; a guess if
      # it is unknown.
      def self.mapped_bytes : UInt64
        {% if flag?(:freebsd) %}
          info = uninitialized UInt64[136] # KINFO_PROC_SIZE // 8
          return info.to_unsafe[LibGCImmix::KI_SIZE.unsafe_div(8)] if process_info(info.to_unsafe.as(Void*))
        {% end %}
        64_u64 << 20
      end

      # The physical memory in use (RSS), 0 if unknown.
      def self.resident_bytes : UInt64
        info = uninitialized UInt64[136] # at least KINFO_PROC_SIZE // 8
        return 0_u64 unless process_info(info.to_unsafe.as(Void*))
        {% if flag?(:freebsd) %}
          info.to_unsafe[LibGCImmix::KI_RSSIZE.unsafe_div(8)] &* page_size
        {% else %}
          (info.to_unsafe.as(UInt8*) + LibGCImmix::P_VM_RSSIZE).as(UInt32*).value.to_u64! &* page_size
        {% end %}
      end

      # Fills *info* with what the kernel knows about this process.
      private def self.process_info(info : Void*) : Bool
        mib = uninitialized StaticArray(LibC::Int, 6)
        mib[0] = LibGCImmix::CTL_KERN
        mib[1] = LibGCImmix::KERN_PROC
        mib[2] = LibGCImmix::KERN_PROC_PID
        mib[3] = LibC.getpid
        # OpenBSD and NetBSD: the size and number of the structs
        mib[4] = LibGCImmix::KINFO_PROC_SIZE
        mib[5] = 1
        size = LibC::SizeT.new(LibGCImmix::KINFO_PROC_SIZE)
        LibC.sysctl(mib.to_unsafe, {{ flag?(:freebsd) ? 4 : 6 }}, info, pointerof(size), nil, LibC::SizeT.new(0)) == 0 &&
          size == LibGCImmix::KINFO_PROC_SIZE
      end
    {% end %}

    # The CPUs that the process may run on.
    def self.available_cpus : UInt64
      {% if flag?(:freebsd) %}
        # `cpuset_t`: 1024 CPUs. (If this fails, for want of room for more CPUs, the mask stays
        # empty.)
        mask = StaticArray(UInt64, 16).new(0_u64)
        LibC.cpuset_getaffinity(LibC::CPU_LEVEL_WHICH, LibC::CPU_WHICH_PID, LibC::IdT.new!(-1), sizeof(typeof(mask)), mask.to_unsafe.as(UInt8*))
        count = 0_u64
        mask.each { |word| count &+= word.popcount.to_u64! }
        return count if count > 0
      {% end %}
      online_cpus
    end

    # (Limits of jails and login classes aren't looked at.)
    def self.cpu_quota : UInt64
      UInt64::MAX
    end
  end
end
