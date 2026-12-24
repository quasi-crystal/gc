# A stand-in for `thread_suspend` and `SuspendThread` on Linux (x86_64), to test
# `suspend_direct.cr`: a signal stops the thread wherever it is, and only the
# registers that the kernel has saved are looked at, not the signal's frame.
module GC::Immix
  module Threads
    SIG_SUSPEND = LibC::SIGPWR

    # `ucontext_t` in 64-bit words: r8 to r15, rdi, rsi, rbp, rbx, rdx, rax, rcx, rsp
    GENERAL_REGISTERS =  5
    REGISTER_COUNT    = 16
    VECTOR_REGISTERS  = 28 # pointer to the `xsave` area
    # Its size, in bytes from the start of the `xsave` area.
    XSTATE_SIZE = 480
    RED_ZONE    = 128

    # `ThreadState#stop_word`
    RUNNING     = 0_u32
    STOP_WANTED = 1_u32
    STOPPED     = 2_u32

    private def self.prepare_suspension : Nil
      action = LibC::Sigaction.new
      action.sa_flags = LibC::SA_SIGINFO | LibC::SA_RESTART
      LibC.sigfillset(pointerof(action.@sa_mask))
      action.sa_sigaction = LibC::SigactionHandlerT.new { |_, _, context| Threads.on_stop_signal(context) }
      Debug.fatal("sigaction(SIG_SUSPEND) failed") unless LibC.sigaction(SIG_SUSPEND, pointerof(action), nil) == 0
    end

    # :nodoc:
    def self.on_stop_signal(context : Void*) : Nil
      errno = LibGCImmix.errno_location.value
      state = current
      word = pointerof(state.value.@stop_word)
      # The collector can want the next stop before this one was left.
      while (value = Atomics.load(word)) != RUNNING
        if value == STOP_WANTED
          state.value.context = context
          Atomics.store(word, STOPPED)
        end
        OS.wait(word, STOPPED)
      end
      LibGCImmix.errno_location.value = errno
    end

    private def self.stop_thread(state : ThreadState*) : Bool
      word = pointerof(state.value.@stop_word)
      Atomics.store(word, STOP_WANTED)
      return false if LibC.pthread_kill(state.value.handle, SIG_SUSPEND) != 0
      until Atomics.load(word) == STOPPED
        LibC.sched_yield
      end
      true
    end

    private def self.resume_thread(state : ThreadState*) : Nil
      Atomics.store(pointerof(state.value.@stop_word), RUNNING)
      OS.wake(pointerof(state.value.@stop_word), 1)
    end

    private def self.capture_thread(state : ThreadState*) : Nil
      general = state.value.context.as(UInt64*) + GENERAL_REGISTERS
      vectors = Pointer(UInt8).new(state.value.context.as(UInt64*)[VECTOR_REGISTERS])
      vectors_size = Immix.align_up((vectors + XSTATE_SIZE).as(UInt32*).value.to_u64, 16_u64)
      sp = general[REGISTER_COUNT &- 1]
      state.value.stack_top = Pointer(Void).new(sp)

      size = REGISTER_COUNT.to_u64 &* 8 &+ vectors_size &+ RED_ZONE
      room = capture_room(size)
      LibGCImmix.memcpy(room, general, REGISTER_COUNT &* 8)
      LibGCImmix.memcpy(room + (REGISTER_COUNT &* 8), vectors, vectors_size)
      LibGCImmix.memcpy(room + (REGISTER_COUNT &* 8 &+ vectors_size), Pointer(Void).new(sp &- RED_ZONE), RED_ZONE)
      keep_captured(size)
    end
  end
end
