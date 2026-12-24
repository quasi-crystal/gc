# Stops threads with Mach calls.
lib LibGCImmix
  KERN_INVALID_ARGUMENT = 4
  KERN_FAILURE          = 5

  RED_ZONE = 128 # bytes below the stack pointer that belong to the running code

  {% if flag?(:aarch64) %}
    THREAD_STATE       =   6 # ARM_THREAD_STATE64: x0 to x28, fp, lr, sp, pc, cpsr
    THREAD_STATE_COUNT =  68 # in 32-bit words, as all counts
    THREAD_STATE_SP    =  31 # index of a 64-bit word
    NEON_STATE         =  17 # ARM_NEON_STATE64: v0 to v31, fpsr, fpcr
    NEON_STATE_COUNT   = 132
  {% else %}
    THREAD_STATE       =   4 # x86_THREAD_STATE64: rax, rbx, rcx, rdx, rdi, rsi, rbp, rsp, ...
    THREAD_STATE_COUNT =  42
    THREAD_STATE_SP    =   7
    AVX512_STATE       =  20
    AVX512_STATE_COUNT = 611
    AVX_STATE          =  17
    AVX_STATE_COUNT    = 211
    FLOAT_STATE        =   5
    FLOAT_STATE_COUNT  = 131
    # Where the upper halves of the ymm registers start; everything from here on
    # is 4 bytes off the alignment of a pointer.
    AVX_STATE_UPPER = 588
  {% end %}

  fun thread_suspend(thread : UInt32) : Int32
  fun thread_resume(thread : UInt32) : Int32
  fun thread_get_state(thread : UInt32, flavor : Int32, state : Void*, count : UInt32*) : Int32
  fun mach_vm_read_overwrite(task : UInt32, address : UInt64, size : UInt64, data : UInt64, out_size : UInt64*) : Int32
end

module GC::Immix
  module Threads
    # (Enough for the biggest state, 2444 bytes, and its shift by 4.)
    VECTOR_STATE_ROOM = 2560_u64

    # How often a query of registers is repeated if it was interrupted.
    STATE_TRIES = 10_000

    # Binds the functions that are first needed while threads are stopped: binding
    # one lazily takes a lock of dyld. The calls fail.
    private def self.prepare_suspension : Nil
      count = 0_u32
      LibGCImmix.thread_suspend(0_u32)
      LibGCImmix.thread_resume(0_u32)
      LibGCImmix.thread_get_state(0_u32, 0, nil, pointerof(count))
      size = 0_u64
      LibGCImmix.mach_vm_read_overwrite(LibGCImmix.mach_task_self_, 0_u64, 0_u64, 0_u64, pointerof(size))
      word = 0_u32
      OS.wake(pointerof(word), 1)
      OS.yield
      OS.monotonic_ns
    end

    # (Waits until the thread has stopped.)
    private def self.stop_thread(state : ThreadState*) : Bool
      LibGCImmix.thread_suspend(state.value.port) == LibGCImmix::KERN_SUCCESS
    end

    private def self.resume_thread(state : ThreadState*) : Nil
      LibGCImmix.thread_resume(state.value.port)
    end

    private def self.capture_thread(state : ThreadState*) : Nil
      general = Immix.align_up(LibGCImmix::THREAD_STATE_COUNT.to_u64 &* 4, 16_u64)
      room = capture_room(general &+ VECTOR_STATE_ROOM &+ LibGCImmix::RED_ZONE)
      LibGCImmix.memset(room.as(Void*), 0, general &+ VECTOR_STATE_ROOM &+ LibGCImmix::RED_ZONE)
      get_state!(state, LibGCImmix::THREAD_STATE, LibGCImmix::THREAD_STATE_COUNT, room)
      sp = room.as(UInt64*)[LibGCImmix::THREAD_STATE_SP]
      state.value.stack_top = Pointer(Void).new(sp)

      vectors = room + general
      {% if flag?(:aarch64) %}
        get_state!(state, LibGCImmix::NEON_STATE, LibGCImmix::NEON_STATE_COUNT, vectors)
      {% else %}
        # The kernel refuses what the CPU doesn't have or the thread hasn't used.
        # If it even refuses the last one, the thread has no valid state: its vector
        # registers start empty when it uses them again.
        if get_state(state, LibGCImmix::AVX512_STATE, LibGCImmix::AVX512_STATE_COUNT, vectors) ||
           get_state(state, LibGCImmix::AVX_STATE, LibGCImmix::AVX_STATE_COUNT, vectors)
          upper = vectors + LibGCImmix::AVX_STATE_UPPER
          LibGCImmix.memmove((upper + 4).as(Void*), upper.as(Void*), LibGCImmix::AVX512_STATE_COUNT &* 4 &- LibGCImmix::AVX_STATE_UPPER)
        else
          get_state(state, LibGCImmix::FLOAT_STATE, LibGCImmix::FLOAT_STATE_COUNT, vectors)
        end
      {% end %}

      # Copied by the kernel, because the page below may be the stack's guard page
      # (then nothing is there to copy).
      size = 0_u64
      LibGCImmix.mach_vm_read_overwrite(LibGCImmix.mach_task_self_, sp &- LibGCImmix::RED_ZONE, LibGCImmix::RED_ZONE.to_u64,
        (vectors + VECTOR_STATE_ROOM).address, pointerof(size))
      keep_captured(general &+ VECTOR_STATE_ROOM &+ LibGCImmix::RED_ZONE)
    end

    # Reads registers of a stopped thread; false if the kernel refuses that kind.
    #
    # The call waits for the thread, and a signal for the collecting thread
    # interrupts that (`KERN_ABORTED`). That must not count as refused.
    private def self.get_state(state : ThreadState*, flavor : Int32, count : Int32, buffer : UInt8*) : Bool
      tries = 0
      loop do
        size = count.to_u32!
        result = LibGCImmix.thread_get_state(state.value.port, flavor, buffer.as(Void*), pointerof(size))
        case result
        when LibGCImmix::KERN_SUCCESS                                    then return true
        when LibGCImmix::KERN_FAILURE, LibGCImmix::KERN_INVALID_ARGUMENT then return false
        end
        tries += 1
        Debug.fatal("cannot read the registers of a thread: error %d", result) if tries == STATE_TRIES
        OS.yield
      end
    end

    private def self.get_state!(state : ThreadState*, flavor : Int32, count : Int32, buffer : UInt8*) : Nil
      Debug.fatal("the system refuses the registers of a thread") unless get_state(state, flavor, count, buffer)
    end
  end
end
