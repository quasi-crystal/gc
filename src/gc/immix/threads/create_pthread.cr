# POSIX threads, and what `fork` does to them.
lib LibGCImmix
  fun pthread_atfork(prepare : ->, parent : ->, child : ->) : LibC::Int
  {% if flag?(:darwin) %}
    fun pthread_mach_thread_np(thread : LibC::PthreadT) : UInt32
  {% end %}
end

module GC::Immix
  # :nodoc:
  record ThreadStart, start : Void* -> Void*, arg : Void*

  module Threads
    @@fork_hook = uninitialized Proc(Nil)

    # Creates a thread that registers itself with the collector.
    def self.create(thread : LibC::PthreadT*, attr : LibC::PthreadAttrT*, start : Void* -> Void*, arg : Void*) : LibC::Int
      data = LibC.malloc(sizeof(ThreadStart)).as(ThreadStart*)
      Debug.fatal("malloc of ThreadStart failed") if data.null?
      data.value = ThreadStart.new(start, arg)
      add_pending_root(arg)

      ret = LibC.pthread_create(thread, attr, ->(data : Void*) {
        info = data.as(ThreadStart*).value
        LibC.free(data)
        Threads.run_registered(info.arg) { info.start.call(info.arg) }
      }, data.as(Void*))

      if ret != 0
        lock
        remove_pending_root(arg)
        unlock
        LibC.free(data.as(Void*))
      end
      ret
    end

    private def self.identify_thread(state : ThreadState*) : Nil
      state.value.handle = LibC.pthread_self
      {% if flag?(:darwin) %}
        # Asked for once, for the thread itself: for any other, libpthread takes
        # the lock of its list of threads, which a stopped thread may hold.
        state.value.port = LibGCImmix.pthread_mach_thread_np(LibC.pthread_self)
      {% end %}
    end

    private def self.release_thread(state : ThreadState*) : Nil
    end

    # Called once, when the heap is initialized.
    def self.setup : Nil
      install_signal_handlers
      install_fork_handlers
    end

    # Sets the procedure that makes the runtime forget the threads that a
    # `fork` didn't copy; it runs in the child and must not allocate or lock.
    def self.fork_hook=(hook : Proc(Nil)) : Nil
      @@fork_hook = hook
    end

    # `fork` copies all memory, but only the calling thread. Without these
    # handlers, a lock held by another thread stays locked in the child, and
    # its collections wait for threads that don't exist. (`posix_spawn` and
    # `vfork` don't run them.)
    def self.install_fork_handlers : Nil
      ret = LibGCImmix.pthread_atfork(-> { Threads.before_fork }, -> { Threads.after_fork_in_parent },
        -> { Threads.after_fork_in_child })
      Debug.fatal("pthread_atfork failed: %d", ret) if ret != 0
    end

    # :nodoc:
    #
    # Takes the locks of a collection, in the same order: no collection is
    # running then, no thread is suspended, what the lock protects is
    # consistent, and no thread is halfway through a fiber switch. The C
    # library takes its own locks for the fork after this, as when the
    # collector calls it.
    def self.before_fork : Nil
      state = current
      # Waiting would deadlock if this thread already holds the lock (it
      # stopped the world itself, or forks in a signal handler) or if a signal
      # handler interrupted its fast path, which a collection waits for.
      return if Atomics.load_relaxed(pointerof(@@lock.@owner)) == state || state.value.in_alloc != 0
      lock
      block_switches(wait: true)
      state.value.forking = true
    end

    # :nodoc:
    def self.after_fork_in_parent : Nil
      state = current
      return unless state.value.forking?
      state.value.forking = false
      allow_switches
      unlock
    end

    # :nodoc:
    #
    # The states of the other threads are gone with their TLS. Their blocks
    # stay `Active` until the next collection sweeps them, which also finds
    # the objects of their free lists.
    def self.after_fork_in_child : Nil
      state = current
      held = @@lock.owner == state && !state.value.forking? # locked before the fork
      state.value.forking = false
      @@lock.mutex.value.reset
      @@lock.owner = Pointer(ThreadState).null
      @@lock.waiting = 0
      @@switches_blocked = 0
      forget_suspension unless held

      identify_thread(state)

      count = state.value.registered? ? 1 : 0
      threads_lost = @@count > count
      @@count = count
      @@head = count == 1 ? state : Pointer(ThreadState).null
      state.value.next = Pointer(ThreadState).null
      @@pending_roots.clear unless @@pending_roots.empty?
      Markers.forget_workers
      Finalization.after_fork(threads_lost)
      @@fork_hook.call unless @@fork_hook.pointer.null?
      lock if held
    end
  end
end
