# Stops threads with signals. A thread interrupted in the allocation fast path or
# in a fiber switch defers the suspension until it leaves it.
module GC::Immix
  module Threads
    # Crystal's choice for the Boehm GC, so that programs know to avoid it.
    {% if flag?(:linux) %}
      SIG_SUSPEND = LibC::SIGPWR
    {% elsif LibC.has_constant?(:SIGRTMIN) %}
      SIG_SUSPEND = LibC::SIGRTMIN + 6
    {% else %}
      SIG_SUSPEND = LibC::SIGXFSZ
    {% end %}

    # Address space for `Threads.setup_suspension`.
    CAPTURE_SIZE = 0_u64

    # The epoch of the current `stop_world`, which suspended threads wait on, or
    # 0 if the world runs.
    @@world_stopped = uninitialized UInt32
    @@stop_epoch = uninitialized UInt8 # of the last `stop_world`, 1 to 255
    @@handlers_installed = uninitialized Bool

    def self.setup_suspension : Bool
      true
    end

    # Registers are on the stacks, where the signal's frame holds them.
    @[AlwaysInline]
    def self.each_captured(& : UInt8*, UInt8* ->) : Nil
    end

    # Called in the child of a `fork`.
    private def self.forget_suspension : Nil
      @@world_stopped = 0_u32
    end

    # A thread that blocks the suspend signal makes every collection wait. So it
    # is unblocked when a thread registers (new threads inherit the mask of their
    # creator) and before a thread waits for a collection, as it may have blocked
    # the signal since. That leaves threads that block it and then neither
    # allocate, switch fibers nor unblock it, which isn't supported. Blocking the
    # resume signal does no harm: `suspend` waits with a mask of its own.
    private def self.unblock_suspend_signal : Nil
      mask = uninitialized LibC::SigsetT
      LibC.sigemptyset(pointerof(mask))
      LibC.sigaddset(pointerof(mask), SIG_SUSPEND)
      LibC.pthread_sigmask(LibGCImmix::SIG_UNBLOCK, pointerof(mask), nil)
    end

    private def self.install_signal_handlers : Nil
      return if @@handlers_installed

      action = LibC::Sigaction.new
      action.sa_flags = LibC::SA_SIGINFO | LibC::SA_RESTART
      LibC.sigfillset(pointerof(action.@sa_mask)) # no handler runs while the world is stopped
      action.sa_sigaction = LibC::SigactionHandlerT.new do |_, _, _|
        Threads.on_suspend_signal
      end
      Debug.fatal("sigaction(SIG_SUSPEND) failed") unless LibC.sigaction(SIG_SUSPEND, pointerof(action), nil) == 0

      @@handlers_installed = true
    end

    # :nodoc:
    def self.on_suspend_signal : Nil
      state = current
      if state.value.in_alloc != 0
        state.value.pending = 1_u8
      else
        suspend(state)
      end
    end

    @[NoInline]
    def self.suspend_deferred : Nil
      state = current
      state.value.pending = 0_u8
      mask = uninitialized LibC::SigsetT
      old = uninitialized LibC::SigsetT
      LibC.sigfillset(pointerof(mask))
      LibC.pthread_sigmask(LibGCImmix::SIG_BLOCK, pointerof(mask), pointerof(old))
      suspend(state)
      LibC.pthread_sigmask(LibC::SIG_SETMASK, pointerof(old), nil)
    end

    # Records the stack pointer, acknowledges the suspension and waits until
    # the world restarts; all signals must be blocked.
    #
    # `start_world` doesn't wait for the threads to leave, so the world may stop
    # again before this one has: it then acknowledges that too (nothing on its
    # stack has changed). The signal for it comes when this returns, with nothing
    # left to do.
    @[NoInline]
    private def self.suspend(state : ThreadState*) : Nil
      registers = uninitialized StaticArray(UInt64, Roots::SPILLED_WORDS)
      Roots.spill_registers(registers.to_unsafe)
      state.value.stack_top = registers.to_unsafe.as(Void*)
      Atomics.fence
      # the interrupted code may be about to read it
      errno = LibGCImmix.errno_location.value
      while (epoch = Atomics.load(pointerof(@@world_stopped))) != 0
        Atomics.store(pointerof(state.value.@suspended), epoch.to_u8!)
        OS.wait(pointerof(@@world_stopped), epoch)
      end
      LibGCImmix.errno_location.value = errno
    end

    # Suspends all other registered threads; the lock must be held.
    def self.stop_world : Nil
      me = current
      epoch = @@stop_epoch = @@stop_epoch == 255 ? 1_u8 : @@stop_epoch &+ 1
      # so that the epochs of all threads are at most one behind
      me.value.suspended = epoch
      Atomics.store(pointerof(@@world_stopped), epoch.to_u32)
      each do |t|
        next if t == me
        if LibC.pthread_kill(t.value.handle, SIG_SUSPEND) != 0
          # the thread exited without unregistering (not created by `create`)
          unlink(t)
        end
      end
      each do |t|
        next if t == me
        until Atomics.load(pointerof(t.value.@suspended)) == epoch
          OS.yield
        end
      end
    end

    def self.start_world : Nil
      Atomics.store(pointerof(@@world_stopped), 0_u32)
      OS.wake(pointerof(@@world_stopped), Int32::MAX)
    end
  end
end
