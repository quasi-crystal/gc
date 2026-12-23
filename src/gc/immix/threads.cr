require "c/signal"
require "c/sched"

lib LibGCImmix
  fun pthread_key_create(key : UInt32*, destructor : Void* ->) : LibC::Int
  fun pthread_setspecific(key : UInt32, value : Void*) : LibC::Int
  fun pthread_atfork(prepare : ->, parent : ->, child : ->) : LibC::Int
end

module GC::Immix
  # Per-thread collector state (TLS). The allocators come first, 64 bytes each,
  # hot fields first, so each sits in a cache line of its own (straddling two
  # lines cost up to 5%); the state is 8 bytes short of a multiple of 64, so the
  # TLS block is one with the stdlib's `Thread.current_thread` after it.
  struct ThreadState
    # Thread-local allocators (use `#allocator`, a getter would return a copy).
    @normal : Allocator
    @atomic : Allocator
    property next : ThreadState*
    property pthread : LibC::PthreadT
    # Highest address of the thread's native stack.
    property native_bottom : Void*
    # Bottom of the stack the thread currently runs on (e.g. a fiber stack),
    # set by the runtime before scanning; null means `native_bottom`.
    property scan_bottom : Void*
    property stack_top : Void*
    property tls_start : UInt8*
    property tls_end : UInt8*
    # `Heap.free` fast-path counters since the last collection (moved to
    # `Statistics` by each collection): `lifo`/`list` frees and `reused`
    # allocations from the free lists, each a count and bytes.
    property lifo_frees : UInt64
    property lifo_freed : UInt64
    property list_frees : UInt64
    property list_freed : UInt64
    property list_reuses : UInt64
    property list_reused : UInt64
    # Heads of the free lists of explicitly freed objects and rests of holes:
    # pointerful ones by size in granules, then atomic ones (see `Heap.free` and
    # `Heap.keep_rest`). Each object holds the inverted address of the next in
    # its first word; emptied by every collection.
    @free_lists : StaticArray(UInt8*, FREE_LIST_SLOTS)
    # Set while the thread is in the allocation fast path or switches fibers,
    # during which it must not be suspended (see `Threads.on_suspend_signal`).
    property in_alloc : UInt8
    # A suspension was requested while `in_alloc` was set.
    property pending : UInt8
    # The epoch of the last `Threads.stop_world` that this thread is known to
    # have stopped for.
    property suspended : UInt8
    property? registered : Bool
    # `Threads.before_fork` took the locks for a `fork` of this thread.
    property? forking : Bool
    # Blocks taken since the last collection (saturating).
    property blocks_taken : UInt16
    # Small objects moved by `Heap.realloc` without the lock (a counter like
    # `lifo_frees`; the fields above keep their places in the cache lines).
    property realloc_moves : UInt64

    def initialize
      @normal = Allocator.new(false)
      @atomic = Allocator.new(true)
      @next = Pointer(ThreadState).null
      @pthread = uninitialized LibC::PthreadT
      @native_bottom = @scan_bottom = @stack_top = Pointer(Void).null
      @tls_start = @tls_end = Pointer(UInt8).null
      @lifo_frees = @lifo_freed = @list_frees = @list_freed = @list_reuses = @list_reused = 0_u64
      @realloc_moves = 0_u64
      @in_alloc = @pending = @suspended = 0_u8
      @registered = @forking = false
      @blocks_taken = 0_u16
      @free_lists = StaticArray(UInt8*, FREE_LIST_SLOTS).new(Pointer(UInt8).null)
    end

    @[AlwaysInline]
    def free_list(atomic : Bool, granules : UInt64) : UInt8**
      pointerof(@free_lists).as(UInt8**) + ((atomic ? FREE_LIST_CLASSES.to_u64 : 0_u64) &+ granules &- 1)
    end

    @[AlwaysInline]
    def allocator(atomic : Bool) : Allocator*
      atomic ? pointerof(@atomic) : pointerof(@normal)
    end

    def reset_allocators : Nil
      @normal.reset
      @atomic.reset
      @free_lists = StaticArray(UInt8*, FREE_LIST_SLOTS).new(Pointer(UInt8).null)
    end
  end

  # :nodoc:
  record ThreadStart, start : Void* -> Void*, arg : Void*

  # The allocation lock and the thread that holds it, in cache lines of their own.
  struct Lock
    @padding : CachePadding
    @mutex : LibC::PthreadMutexT
    property owner : ThreadState*
    # Threads asleep until the lock is free, and whether its owner has collected
    # (see `Threads.give_way`).
    property waiting : Int32
    property? collected : Bool
    @padding_after : CachePadding

    def initialize
      @padding = @padding_after = CachePadding.new(0_u64)
      @mutex = uninitialized LibC::PthreadMutexT
      @owner = Pointer(ThreadState).null
      @waiting = 0
      @collected = false
    end
  end

  # Thread registry, locking and stop-the-world. Every allocating thread must
  # be registered (`spawn`ed threads self-register, the main thread at heap
  # initialization, others on their first allocation). The world is stopped
  # with signals; a thread interrupted in the allocation fast path defers the
  # suspension until it leaves it.
  module Threads
    SIG_SUSPEND = LibC::SIGPWR

    # Spins before a thread sleeps until the lock is free.
    LOCK_SPINS = 100

    # How often `give_way` yields at most (waking a thread takes about 50 us).
    GIVE_WAY_YIELDS = 200

    @[ThreadLocal]
    @@current = uninitialized ThreadState

    @@head = uninitialized ThreadState*
    @@count = uninitialized Int32
    class_getter count
    @@lock = uninitialized Lock
    # The epoch of the current `stop_world`, which suspended threads wait on, or
    # 0 if the world runs.
    @@world_stopped = uninitialized UInt32
    @@stop_epoch = uninitialized UInt8       # of the last `stop_world`, 1 to 255
    @@switches_blocked = uninitialized Int32 # no thread may start a fiber switch
    @@pending_roots = uninitialized AddressTable(UInt8)
    @@handlers_installed = uninitialized Bool
    @@exit_key = uninitialized UInt32
    @@exit_key_ready = uninitialized Bool
    @@fork_hook = uninitialized Proc(Nil)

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
      {% if flag?(:x86_64) || flag?(:aarch64) %}
        offset = @@current_offset
        offset = current_offset if offset == 0
        Pointer(ThreadState).new(thread_pointer &+ offset)
      {% else %}
        pointerof(@@current)
      {% end %}
    end

    # Whether `current` needs no call.
    @[AlwaysInline]
    def self.offset_known? : Bool
      {% if flag?(:x86_64) || flag?(:aarch64) %}
        @@current_offset != 0
      {% else %}
        true
      {% end %}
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
        if in_executable?(state)
          @@current_offset = offset
        else
          @@in_library = true
        end
      end
      offset
    end

    # Whether *state* is one of the executable's TLS variables.
    private def self.in_executable?(state : ThreadState*) : Bool
      found = state.as(Void*)
      LibC.dl_iterate_phdr(->(info : LibC::DlPhdrInfo*, _size : LibC::SizeT, data : Void*) {
        address = data.as(Void**)
        address.value = Pointer(Void).null if Threads.in_module_tls?(info, address.value.address)
        1 # the executable comes first: stop after it
      }, pointerof(found).as(Void*))
      found.null?
    end

    # The allocation lock: serializes slow paths, collections and all
    # shared heap state.
    @[AlwaysInline]
    def self.lock : Nil
      wait_for_lock if LibC.pthread_mutex_trylock(pointerof(@@lock.@mutex)) != 0
      Atomics.store_relaxed(pointerof(@@lock.@owner), current)
    end

    @[AlwaysInline]
    def self.unlock : Nil
      collected = @@lock.collected?
      @@lock.collected = false if collected
      Atomics.store_relaxed(pointerof(@@lock.@owner), Pointer(ThreadState).null)
      LibC.pthread_mutex_unlock(pointerof(@@lock.@mutex))
      give_way if collected && Atomics.load_relaxed(pointerof(@@lock.@waiting)) != 0
    end

    private def self.ensure_exit_key : Nil
      return if @@exit_key_ready
      ret = LibGCImmix.pthread_key_create(pointerof(@@exit_key), ->(data : Void*) {
        Threads.unregister_exiting(data.as(ThreadState*))
      })
      Debug.fatal("pthread_key_create failed: %d", ret) if ret != 0
      @@exit_key_ready = true
    end

    private def self.arm_exit_key(state : ThreadState*) : Nil
      ret = LibGCImmix.pthread_setspecific(@@exit_key, state.as(Void*))
      Debug.fatal("pthread_setspecific failed: %d", ret) if ret != 0
    end

    private def self.clear_exit_key : Nil
      return unless @@exit_key_ready
      ret = LibGCImmix.pthread_setspecific(@@exit_key, Pointer(Void).null)
      Debug.fatal("pthread_setspecific failed: %d", ret) if ret != 0
    end

    # Registers the current thread (idempotent); the lock must be held.
    def self.register_current : Nil
      state = current
      return if state.value.registered?
      ensure_exit_key
      unblock_suspend_signal
      state.value = ThreadState.new
      state.value.pthread = LibC.pthread_self
      state.value.native_bottom = Roots.current_thread_stack_bottom
      record_tls(state)
      state.value.registered = true
      state.value.next = @@head
      @@head = state
      @@count += 1
      arm_exit_key(state)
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

    # Most critical sections are much shorter than sleeping and waking up, so
    # this spins first. Afterwards, the holder is probably a collection, which
    # may be waiting for this thread to be suspended.
    @[NoInline]
    private def self.wait_for_lock : Nil
      LOCK_SPINS.times do
        Intrinsics.pause
        next unless Atomics.load_relaxed(pointerof(@@lock.@owner)).null?
        return if LibC.pthread_mutex_trylock(pointerof(@@lock.@mutex)) == 0
      end
      unblock_suspend_signal
      Atomics.add(pointerof(@@lock.@waiting), 1)
      LibC.pthread_mutex_lock(pointerof(@@lock.@mutex))
      Atomics.sub(pointerof(@@lock.@waiting), 1)
    end

    # Lets a thread that waits for the lock have it, after a collection by this
    # one. The world restarts before the collector releases the lock, so the
    # others go back to sleep, and threads that collect again and again would
    # take it every time before one of them has woken up.
    @[NoInline]
    private def self.give_way : Nil
      waiting = Atomics.load_relaxed(pointerof(@@lock.@waiting))
      GIVE_WAY_YIELDS.times do
        return if Atomics.load_relaxed(pointerof(@@lock.@waiting)) < waiting
        LibC.sched_yield
      end
    end

    # Remembers that the owner of the lock has collected.
    def self.collected : Nil
      @@lock.collected = true
    end

    # Unregisters the current thread; the lock must be held. Clearing the key
    # keeps the pthread destructor from repeating the trampoline's unlink.
    def self.unregister_current : Nil
      state = current
      return unless state.value.registered?
      clear_exit_key
      unlink(state)
    end

    # :nodoc:
    def self.unregister_exiting(state : ThreadState*) : Nil
      # glibc clears the value before calling the destructor and runs destructors
      # before TLS teardown. Clear it explicitly for the other pthread
      # implementations and to prevent another destructor iteration.
      clear_exit_key
      # The collector serializes registry changes with this same lock. If it
      # holds the lock, this thread stays registered and can be suspended while
      # waiting here, so stop_world cannot be left waiting for an exited thread.
      lock
      unlink(state)
      unlock
    end

    private def self.unlink(state : ThreadState*) : Nil
      return unless state.value.registered?
      link = pointerof(@@head)
      while (t = link.value) && !t.null?
        if t == state
          Heap.take_free_counts(state)
          link.value = t.value.next
          # `Heap.allocate` doesn't check whether the thread is registered
          state.value.reset_allocators
          state.value.registered = false
          @@count -= 1
          return
        end
        link = pointerof(t.value.@next)
      end
      state.value.registered = false
      Immix.assert false # registered state was not linked into the registry
    end

    # Records the TLS variables that Crystal code of this program may use:
    # those of the module that `@@current` belongs to.
    private def self.record_tls(state : ThreadState*) : Nil
      LibC.dl_iterate_phdr(->(info : LibC::DlPhdrInfo*, _size : LibC::SizeT, data : Void*) {
        Threads.record_module_tls(info, data.as(ThreadState*))
      }, state.as(Void*))
    end

    # :nodoc:
    def self.in_module_tls?(info : LibC::DlPhdrInfo*, address : UInt64) : Bool
      module_tls(info) { |start, stop| return true if start.address <= address < stop.address }
      false
    end

    # :nodoc:
    #
    # Returns 1, which ends the iteration, once the module is found.
    def self.record_module_tls(info : LibC::DlPhdrInfo*, state : ThreadState*) : Int32
      module_tls(info) do |start, stop|
        if start.address <= state.address < stop.address
          state.value.tls_start = start
          state.value.tls_end = stop
          return 1
        end
      end
      0
    end

    # Yields the calling thread's TLS block of a module, if it has one.
    def self.module_tls(info : LibC::DlPhdrInfo*, & : UInt8*, UInt8* ->) : Nil
      i = 0
      while i < info.value.phnum
        phdr = info.value.phdr + i
        if phdr.value.type == LibGCImmix::PT_TLS && (tls = Roots.tls_data(info))
          yield tls.as(UInt8*), tls.as(UInt8*) + phdr.value.memsz
        end
        i += 1
      end
    end

    def self.each(& : ThreadState* ->) : Nil
      t = @@head
      until t.null?
        nxt = t.value.next
        yield t
        t = nxt
      end
    end

    # Pointers passed to threads being created are roots until the thread
    # registered itself.
    def self.each_pending_root(& : UInt64 ->) : Nil
      @@pending_roots.each_and_delete do |address|
        yield address
        false
      end
    end

    # :nodoc:
    def self.remove_pending_root(arg : Void*) : Nil
      @@pending_roots.delete(arg.address) unless arg.null?
    end

    # Creates a thread that registers itself with the collector.
    def self.create(thread : LibC::PthreadT*, attr : LibC::PthreadAttrT*, start : Void* -> Void*, arg : Void*) : LibC::Int
      data = LibC.malloc(sizeof(ThreadStart)).as(ThreadStart*)
      Debug.fatal("malloc of ThreadStart failed") if data.null?
      data.value = ThreadStart.new(start, arg)
      lock
      @@pending_roots.put(arg.address, 0_u8) unless arg.null?
      unlock

      ret = LibC.pthread_create(thread, attr, ->(data : Void*) {
        info = data.as(ThreadStart*).value
        LibC.free(data)
        Threads.lock
        Threads.register_current
        Threads.remove_pending_root(info.arg)
        Threads.unlock

        result = info.start.call(info.arg)

        Threads.lock
        Threads.unregister_current
        Threads.unlock
        result
      }, data.as(Void*))

      if ret != 0
        lock
        @@pending_roots.delete(arg.address) unless arg.null?
        unlock
        LibC.free(data.as(Void*))
      end
      ret
    end

    # A thread must never be suspended halfway through a fiber switch, when its
    # stack pointer and current fiber disagree. So a switch defers the suspension
    # like the allocation fast path, with the same flag. It writes nothing that
    # other threads write or read often: a shared reader count made programs that
    # switch a lot on 24 threads several times slower.
    #
    # A `fork` doesn't suspend the other threads, so it waits for switches in
    # progress and keeps new ones from starting. A collection does the latter too:
    # a thread that blocks the suspend signal and only switches fibers has to
    # notice it.

    @[AlwaysInline]
    def self.enter_switch : Nil
      state = current
      # An atomic exchange (`store` of the flag, then `load`): either this
      # thread sees that switches are blocked, or `block_switches` sees the flag.
      Atomics.store(pointerof(state.value.@in_alloc), 1_u8)
      wait_to_switch if Atomics.load(pointerof(@@switches_blocked)) != 0
    end

    # NOTE: called on another stack, and usually by another method, than
    # `enter_switch`, but by the same thread.
    @[AlwaysInline]
    def self.leave_switch : Nil
      state = current
      Immix.assert state.value.in_alloc != 0
      Atomics.store_release(pointerof(state.value.@in_alloc), 0_u8)
      Atomics.signal_fence
      suspend_deferred if state.value.pending != 0
    end

    @[NoInline]
    private def self.wait_to_switch : Nil
      state = current
      unblock_suspend_signal # (see there)
      loop do
        Atomics.store(pointerof(state.value.@in_alloc), 0_u8)
        Atomics.signal_fence
        suspend_deferred if state.value.pending != 0
        until Atomics.load(pointerof(@@switches_blocked)) == 0
          LibC.sched_yield
        end
        Atomics.store(pointerof(state.value.@in_alloc), 1_u8)
        return if Atomics.load(pointerof(@@switches_blocked)) == 0
      end
    end

    # Keeps other threads from starting a fiber switch; the lock must be held.
    # With *wait*, also waits for the switches in progress (`stop_world` does
    # that anyway). They can't take the lock, and allocation fast paths, which
    # look the same, are over soon.
    def self.block_switches(wait : Bool) : Nil
      Atomics.store(pointerof(@@switches_blocked), 1)
      return unless wait
      me = current
      each do |t|
        next if t == me
        until Atomics.load(pointerof(t.value.@in_alloc)) == 0
          LibC.sched_yield
        end
      end
    end

    def self.allow_switches : Nil
      Atomics.store(pointerof(@@switches_blocked), 0)
    end

    def self.install_signal_handlers : Nil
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
      LibC.pthread_mutex_init(pointerof(@@lock.@mutex), nil)
      @@lock.owner = Pointer(ThreadState).null
      @@lock.waiting = 0
      @@switches_blocked = 0
      @@world_stopped = 0_u32 unless held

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
      registers = uninitialized StaticArray(UInt64, 12)
      Roots.spill_registers(registers.to_unsafe)
      state.value.stack_top = registers.to_unsafe.as(Void*)
      Atomics.fence
      # the interrupted code may be about to read it
      errno = LibGCImmix.__errno_location.value
      while (epoch = Atomics.load(pointerof(@@world_stopped))) != 0
        Atomics.store(pointerof(state.value.@suspended), epoch.to_u8!)
        OS.wait(pointerof(@@world_stopped), epoch)
      end
      LibGCImmix.__errno_location.value = errno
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
        if LibC.pthread_kill(t.value.pthread, SIG_SUSPEND) != 0
          # the thread exited without unregistering (not created by `create`)
          unlink(t)
        end
      end
      each do |t|
        next if t == me
        until Atomics.load(pointerof(t.value.@suspended)) == epoch
          LibC.sched_yield
        end
      end
    end

    def self.start_world : Nil
      Atomics.store(pointerof(@@world_stopped), 0_u32)
      OS.wake(pointerof(@@world_stopped), Int32::MAX)
    end
  end
end
