# The state of each thread is a native thread-local variable (ELF).
require "./pthread_key"

module GC::Immix
  module Threads
    @[ThreadLocal]
    @@current = uninitialized ThreadState

    @@exit_key = uninitialized PthreadKey
    @@exit_key_ready = uninitialized Bool

    # The offset of `@@current` from the thread pointer, the same in every
    # thread if this code belongs to the executable, whose TLS variables sit at
    # fixed offsets from it. 0 = not known yet, or not fixed.
    @@current_offset = uninitialized Int64
    # This code is in a shared library: the TLS variables of one loaded with
    # `dlopen` are allocated separately for each thread.
    @@in_library = uninitialized Bool

    # The calling thread's state, read via the thread pointer: Crystal's TLS
    # accessor is a non-inlined call that returns the address through memory,
    # and that reload stalled the allocation fast path by up to 8%.
    @[AlwaysInline]
    def self.current : ThreadState*
      offset = @@current_offset
      offset = current_offset if offset == 0
      Pointer(ThreadState).new(thread_pointer &+ offset)
    end

    # `current`, if it needs no call; else calls the block, which must not return
    # here.
    @[AlwaysInline]
    def self.current_or(&) : ThreadState*
      yield if @@current_offset == 0
      Pointer(ThreadState).new(thread_pointer &+ @@current_offset)
    end

    @[AlwaysInline]
    private def self.thread_pointer : UInt64
      tp = 0_u64
      {% if flag?(:x86_64) %}
        asm("movq %fs:0, $0" : "=r"(tp) ::: "volatile")
      {% elsif flag?(:aarch64) %}
        asm("mrs $0, tpidr_el0" : "=r"(tp) ::: "volatile")
      {% end %}
      tp
    end

    # The slow path of `current`, for the calling thread. Caches the offset on
    # the first call if every thread has the same.
    @[NoInline]
    private def self.current_offset : Int64
      state = pointerof(@@current)
      offset = state.address.to_i64! &- thread_pointer.to_i64!
      unless @@in_library
        if Roots.in_executable?(pointerof(@@current_offset).address)
          @@current_offset = offset
        else
          @@in_library = true
        end
      end
      offset
    end

    private def self.ensure_exit_key : Nil
      return if @@exit_key_ready
      ret = LibPthreadKey.pthread_key_create(pointerof(@@exit_key), ->(data : Void*) {
        Threads.unregister_exiting(data.as(ThreadState*))
      })
      Debug.fatal("pthread_key_create failed: %d", ret) if ret != 0
      @@exit_key_ready = true
    end

    # Makes the thread unregister itself when it ends.
    private def self.watch_exit(state : ThreadState*) : Nil
      ensure_exit_key
      ret = LibPthreadKey.pthread_setspecific(@@exit_key, state.as(Void*))
      Debug.fatal("pthread_setspecific failed: %d", ret) if ret != 0
    end

    # The thread unregisters itself.
    private def self.unwatch_exit : Nil
      return unless @@exit_key_ready
      ret = LibPthreadKey.pthread_setspecific(@@exit_key, Pointer(Void).null)
      Debug.fatal("pthread_setspecific failed: %d", ret) if ret != 0
    end

    # :nodoc:
    def self.unregister_exiting(state : ThreadState*) : Nil
      # glibc clears the value before calling the destructor and runs destructors
      # before TLS teardown. Clear it explicitly for the other pthread
      # implementations and to prevent another destructor iteration.
      unwatch_exit
      # The collector serializes registry changes with this same lock. If it
      # holds the lock, this thread stays registered and can be suspended while
      # waiting here, so stop_world cannot be left waiting for an exited thread.
      lock
      unlink(state)
      unlock
    end
  end
end
