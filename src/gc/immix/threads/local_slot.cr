# The state of each thread is allocated with `malloc`, and a slot of the system
# for thread-specific data points to it. For systems where a native thread-local
# variable doesn't work:
#
# - Darwin frees them before our destructor runs at the end of a thread
#   (destructors run in the order of their keys, and dyld has created its key
#   first), and a thread's variables take a call to find.
# - OpenBSD has none (compilers emulate them).
# - With MinGW they aren't reliable.
#
# Darwin and Windows keep the slots at a fixed offset from a register, so reading
# one takes two instructions (what mimalloc and Go do too).
{% if flag?(:win32) %}
  lib LibGCImmix
    TEB_TLS_SLOTS      =         0x1480 # of x86_64 and ARM64, for the first 64 indices
    FLS_OUT_OF_INDEXES = 0xffffffff_u32

    fun FlsAlloc(callback : Void* -> Void) : UInt32
    fun FlsSetValue(index : UInt32, value : Void*) : Int32
    fun RtlDllShutdownInProgress : UInt8
  end
{% else %}
  require "./pthread_key"
{% end %}

module GC::Immix
  module Threads
    STATE_ALIGNMENT = 128_u64

    # Whether the slot exists: 0 = no, 1 = being created, 2 = yes.
    @@slot_ready = uninitialized Int32
    # Where the slot is, seen from the thread register; 0 = unknown.
    @@slot_offset = uninitialized Int64
    {% if flag?(:win32) %}
      @@slot = uninitialized UInt32
      @@exit_slot = uninitialized UInt32
    {% else %}
      @@slot = uninitialized PthreadKey
    {% end %}

    # The calling thread's state.
    @[AlwaysInline]
    def self.current : ThreadState*
      state = read_slot
      state.null? ? create_state : state
    end

    # `current`, if it needs no call; else calls the block, which must not return
    # here.
    @[AlwaysInline]
    def self.current_or(&) : ThreadState*
      offset = @@slot_offset
      yield if offset == 0
      state = load_at(offset)
      yield if state.null?
      state
    end

    @[AlwaysInline]
    private def self.read_slot : ThreadState*
      offset = @@slot_offset
      offset == 0 ? read_slot_slow : load_at(offset)
    end

    # The slot at *offset*. (Volatile: a fiber can go on on another thread.)
    @[AlwaysInline]
    private def self.load_at(offset : Int64) : ThreadState*
      value = 0_u64
      {% if (flag?(:win32) || flag?(:darwin)) && flag?(:x86_64) %}
        asm("movq %gs:($1), $0" : "=r"(value) : "r"(offset) :: "volatile")
      {% elsif flag?(:win32) && flag?(:aarch64) %}
        asm("ldr $0, [x18, $1]" : "=r"(value) : "r"(offset) :: "volatile")
      {% elsif flag?(:darwin) && flag?(:aarch64) %}
        base = 0_u64
        asm("mrs $0, tpidrro_el0" : "=r"(base) ::: "volatile")
        # (the low bits once held the number of the CPU)
        value = Pointer(UInt64).new((base & ~7_u64) &+ offset).value
      {% elsif flag?(:win32) || flag?(:darwin) %}
        {% raise "gc: unsupported architecture" %}
      {% end %}
      # (elsewhere, the offset stays unknown)
      Pointer(ThreadState).new(value)
    end

    @[NoInline]
    private def self.read_slot_slow : ThreadState*
      return Pointer(ThreadState).null if Atomics.load(pointerof(@@slot_ready)) != 2
      {% if flag?(:win32) %}
        OS.keep_error { LibC.TlsGetValue(@@slot) }.as(ThreadState*)
      {% else %}
        LibPthreadKey.pthread_getspecific(@@slot).as(ThreadState*)
      {% end %}
    end

    private def self.write_slot(state : ThreadState*) : Nil
      {% if flag?(:win32) %}
        # (the callback of the second slot runs when the thread ends)
        ok = OS.keep_error do
          LibC.TlsSetValue(@@slot, state.as(Void*)) != 0 &&
            LibGCImmix.FlsSetValue(@@exit_slot, state.as(Void*)) != 0
        end
        Debug.fatal("cannot set thread-specific data") unless ok
      {% else %}
        ret = LibPthreadKey.pthread_setspecific(@@slot, state.as(Void*))
        Debug.fatal("pthread_setspecific failed: %d", ret) if ret != 0
      {% end %}
    end

    # The first use of the collector by the calling thread. An all-zero state
    # isn't registered and owns no memory.
    @[NoInline]
    private def self.create_state : ThreadState*
      create_slot if Atomics.load(pointerof(@@slot_ready)) != 2
      raw = LibC.malloc(LibC::SizeT.new(sizeof(ThreadState) &+ STATE_ALIGNMENT &* 2))
      Debug.fatal("malloc of ThreadState failed") if raw.null?
      address = Immix.align_up(raw.address &+ sizeof(Void*), STATE_ALIGNMENT)
      Pointer(UInt64).new(address &- sizeof(Void*)).value = raw.address
      LibGCImmix.memset(Pointer(Void).new(address), 0, LibC::SizeT.new(sizeof(ThreadState)))
      state = Pointer(ThreadState).new(address)
      write_slot(state)
      state
    end

    private def self.free_state(state : ThreadState*) : Nil
      LibC.free(Pointer(Void).new(Pointer(UInt64).new(state.address &- sizeof(Void*)).value))
    end

    private def self.create_slot : Nil
      unless Atomics.cas(pointerof(@@slot_ready), 0, 1)
        # another thread is at it
        until Atomics.load(pointerof(@@slot_ready)) == 2
          OS.yield
        end
        return
      end
      {% if flag?(:win32) %}
        OS.keep_error do
          @@slot = LibC.TlsAlloc
          @@exit_slot = LibGCImmix.FlsAlloc(->(state : Void*) { Threads.thread_exit(state.as(ThreadState*)) })
          if @@slot == LibC::TLS_OUT_OF_INDEXES || @@exit_slot == LibGCImmix::FLS_OUT_OF_INDEXES
            Debug.fatal("no slot for thread-specific data left")
          end
        end
        offset = @@slot < 64 ? LibGCImmix::TEB_TLS_SLOTS.to_i64 &+ @@slot.to_i64 &* 8 : 0_i64
      {% else %}
        ret = LibPthreadKey.pthread_key_create(pointerof(@@slot), ->(state : Void*) { Threads.thread_exit(state.as(ThreadState*)) })
        Debug.fatal("pthread_key_create failed: %d", ret) if ret != 0
        {% if flag?(:darwin) %} offset = @@slot.unsafe_as(UInt64).to_i64! &* 8 {% end %}
      {% end %}
      Atomics.store(pointerof(@@slot_ready), 2)

      # Neither place is documented, so look whether the value arrives there.
      {% if flag?(:win32) || flag?(:darwin) %}
        if offset != 0
          probe = pointerof(@@slot_ready).as(ThreadState*)
          write_slot(probe)
          @@slot_offset = offset if load_at(offset) == probe
          write_slot(Pointer(ThreadState).null)
        end
      {% end %}
    end

    # :nodoc:
    #
    # Called when a thread ends, for whatever is in its slot. A destructor that
    # allocates later gets a new state, and this is called again.
    def self.thread_exit(state : ThreadState*) : Nil
      return if state.null?
      {% if flag?(:win32) %}
        # At the end of the process, the other threads are gone and may have held
        # our lock.
        return if LibGCImmix.RtlDllShutdownInProgress != 0
      {% end %}
      write_slot(state) # the system has emptied the slot, but `lock` needs it
      # If a collection runs, this thread is still registered and can be stopped
      # while it waits here.
      if state.value.registered?
        lock
        unlink(state)
        unlock
      end
      write_slot(Pointer(ThreadState).null)
      free_state(state)
    end

    # The slot does both.
    private def self.watch_exit(state : ThreadState*) : Nil
    end

    private def self.unwatch_exit : Nil
    end
  end
end
