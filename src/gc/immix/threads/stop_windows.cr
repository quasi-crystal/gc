# Stops threads with `SuspendThread`.
lib LibGCImmix
  {% if flag?(:x86_64) %}
    CONTEXT_ALL    = 0x0010001f
    CONTEXT_XSTATE = 0x00100040
    # AVX, and the three parts of AVX-512
    XSTATE_MASK = 0xe4_u64

    fun GetEnabledXStateFeatures : UInt64
    fun InitializeContext(buffer : Void*, flags : UInt32, context : LibC::CONTEXT**, size : UInt32*) : Int32
    fun SetXStateFeaturesMask(context : LibC::CONTEXT*, features : UInt64) : Int32
  {% end %}
end

module GC::Immix
  module Threads
    # Tries to read the registers of a thread before giving up; the later ones are
    # 1 ms apart.
    CONTEXT_TRIES  = 1000
    CONTEXT_YIELDS =  100

    # Where the thread environment block has the bounds of the current stack, which
    # the stdlib changes when it switches fibers.
    TEB_STACK_BASE       =    0x8 # the highest address
    TEB_STACK_LIMIT      =   0x10 # of the memory in use
    TEB_STACK_ALLOCATION = 0x1478 # the lowest address, reserved

    # The size of a `CONTEXT` with the extended registers, or 0 without those.
    @@context_size = uninitialized UInt32

    private def self.prepare_suspension : Nil
      {% if flag?(:x86_64) %}
        OS.keep_error do
          features = LibGCImmix.GetEnabledXStateFeatures & LibGCImmix::XSTATE_MASK
          if features != 0
            size = 0_u32
            # (fails, as there is no buffer)
            LibGCImmix.InitializeContext(nil, LibGCImmix::CONTEXT_ALL | LibGCImmix::CONTEXT_XSTATE, nil, pointerof(size))
            @@context_size = size
          end
        end
      {% end %}
    end

    # `SuspendThread` returns before the thread has stopped; reading its registers
    # waits for that. So they are read here, before anybody looks at `in_alloc`.
    #
    # The stack pointer can be somewhere else than on the thread's stack: with Wine
    # sometimes on the stack of a system call. That passes, so try again.
    private def self.stop_thread(state : ThreadState*) : Bool
      handle = state.value.handle.as(LibC::HANDLE)
      tries = 0
      OS.keep_error do
        loop do
          break false if LibC.SuspendThread(handle) == UInt32::MAX
          read = read_context(state, handle)
          break true if read && on_stack?(state)
          tries += 1
          if tries == CONTEXT_TRIES
            Debug.fatal("GetThreadContext failed: %u", LibC.GetLastError) unless read
            # Scan all of the stack.
            state.value.stack_top = stack_bound(state, TEB_STACK_LIMIT)
            break true
          end
          LibC.ResumeThread(handle)
          break false if LibC.WaitForSingleObject(handle, 0) == 0 # it has ended
          tries < CONTEXT_YIELDS ? LibC.SwitchToThread : LibC.Sleep(1)
        end
      end
    end

    private def self.stack_bound(state : ThreadState*, offset : Int32) : Void*
      (state.value.environment + offset).as(Void**).value
    end

    private def self.on_stack?(state : ThreadState*) : Bool
      stack_bound(state, TEB_STACK_ALLOCATION) <= state.value.stack_top <= stack_bound(state, TEB_STACK_BASE)
    end

    private def self.resume_thread(state : ThreadState*) : Nil
      OS.keep_error { LibC.ResumeThread(state.value.handle.as(LibC::HANDLE)) }
    end

    # (Nothing below the stack pointer is in use: x86_64 has no red zone here, and
    # compilers don't use the 16 bytes that ARM64 has.)
    private def self.capture_thread(state : ThreadState*) : Nil
      keep_captured(context_room)
    end

    private def self.context_room : UInt64
      Immix.align_up(Math.max(@@context_size.to_u64, sizeof(LibC::CONTEXT).to_u64), 64_u64)
    end

    # Reads the whole `CONTEXT` to `capture_room` and sets `stack_top`. (Its other
    # fields hardly look like pointers to the heap.)
    private def self.read_context(state : ThreadState*, handle : LibC::HANDLE) : Bool
      size = context_room
      room = capture_room(size)
      LibGCImmix.memset(room.as(Void*), 0, size)
      context = room.as(LibC::CONTEXT*)
      {% if flag?(:x86_64) %}
        extended = false
        if @@context_size != 0
          length = @@context_size
          extended = LibGCImmix.InitializeContext(room.as(Void*), LibGCImmix::CONTEXT_ALL | LibGCImmix::CONTEXT_XSTATE,
            pointerof(context), pointerof(length)) != 0
          LibGCImmix.SetXStateFeaturesMask(context, LibGCImmix.GetEnabledXStateFeatures & LibGCImmix::XSTATE_MASK) if extended
        end
        unless extended
          context = room.as(LibC::CONTEXT*)
          context.value.contextFlags = LibC::CONTEXT_FULL
        end
      {% else %}
        context.value.contextFlags = LibC::CONTEXT_FULL
      {% end %}
      return false if LibC.GetThreadContext(handle, context) == 0
      sp = {% if flag?(:x86_64) %} context.value.rsp {% else %} context.value.sp {% end %}
      state.value.stack_top = Pointer(Void).new(sp)
      true
    end
  end
end
