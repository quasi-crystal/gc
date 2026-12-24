# Stops threads from outside, wherever they are: Darwin and Windows have calls for
# this, and their signals don't work for it (Windows has none; on Darwin, threads
# that wait in the kernel may not answer).
#
# A thread must not stay stopped in the allocation fast path or in a fiber switch
# (`ThreadState#in_alloc`), and it can't defer anything here. So the collector
# looks after it has stopped it, and lets it go on if so.
#
# The registers aren't on the thread's stack, as with signals. They are copied to
# memory outside of the heap, and scanned from there.
#
# Threads can be stopped anywhere, also in `malloc`: see `OS` about locks.
#
# The files for each system define:
# - `prepare_suspension`: called once, before the first `stop_thread`
# - `stop_thread(state)`: false if the thread has ended
# - `resume_thread(state)`
# - `capture_thread(state)`: sets `stack_top` and captures all registers that can
#   hold a pointer, vector registers included; the thread is stopped
#
# `-Dgc_direct_suspend` uses this on Linux, with a signal handler that always stops
# at once. It exists to test the protocol.
module GC::Immix
  module Threads
    # Address space for the registers of all threads: up to 11 KiB each with
    # Intel's AMX, 3 KiB with AVX-512, 1 KiB otherwise.
    CAPTURE_SIZE = 64_u64 << 20

    # Tries to stop a thread outside of its critical sections before yielding.
    STOP_SPINS = 10

    @@capture = uninitialized Region
    @@captured = uninitialized UInt64

    def self.setup_suspension : Bool
      @@capture = Region.new
      return false unless @@capture.reserve(CAPTURE_SIZE)
      prepare_suspension
      true
    end

    # Returns *size* bytes for registers. They only count after `keep_captured`.
    private def self.capture_room(size : UInt64) : UInt8*
      Debug.fatal("too many threads to save the registers of") unless @@capture.commit(@@captured &+ size)
      @@capture.base + @@captured
    end

    # Keeps the first *size* bytes of `capture_room` (a multiple of 16).
    private def self.keep_captured(size : UInt64) : Nil
      Immix.assert size & 15 == 0
      @@captured &+= size
    end

    # Yields the memory with the registers of all stopped threads.
    @[AlwaysInline]
    def self.each_captured(& : UInt8*, UInt8* ->) : Nil
      yield @@capture.base, @@capture.base + @@captured
    end

    # Stops all other registered threads; the lock must be held.
    def self.stop_world : Nil
      me = current
      @@captured = 0_u64
      each do |t|
        next if t == me
        tries = 0
        loop do
          # (the first look saves two system calls)
          if Atomics.load(pointerof(t.value.@in_alloc)) == 0
            unless stop_thread(t)
              # the thread ended without unregistering (it was killed)
              unlink(t)
              break
            end
            if Atomics.load(pointerof(t.value.@in_alloc)) == 0
              capture_thread(t)
              break
            end
            resume_thread(t)
          end
          tries += 1
          tries < STOP_SPINS ? Intrinsics.pause : OS.yield
        end
      end
    end

    def self.start_world : Nil
      me = current
      each { |t| resume_thread(t) unless t == me }
    end

    # Only signals are deferred (`pending` is never set) or can be blocked.
    def self.suspend_deferred : Nil
    end

    private def self.unblock_suspend_signal : Nil
    end

    private def self.install_signal_handlers : Nil
    end

    # Called in the child of a `fork`.
    private def self.forget_suspension : Nil
    end
  end
end

{% if flag?(:win32) %}
  require "./stop_windows"
{% elsif flag?(:darwin) %}
  require "./stop_darwin"
{% elsif flag?(:linux) && flag?(:x86_64) %}
  require "./stop_linux"
{% else %}
  {% raise "gc: -Dgc_direct_suspend isn't supported for this target" %}
{% end %}
