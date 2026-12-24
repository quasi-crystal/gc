module GC::Immix
  {% if flag?(:win32) %}
    alias ThreadHandle = Void*
  {% else %}
    alias ThreadHandle = LibC::PthreadT
  {% end %}

  # Per-thread collector state. The allocators come first, 64 bytes each,
  # hot fields first, so each sits in a cache line of its own (straddling two
  # lines cost up to 5%); the state is 8 bytes short of a multiple of 64, so the
  # TLS block is one with the stdlib's `Thread.current_thread` after it (see
  # `threads/local_native.cr`).
  struct ThreadState
    # Thread-local allocators (use `#allocator`, a getter would return a copy).
    @normal : Allocator
    @atomic : Allocator
    property next : ThreadState*
    # What the system's functions for threads take.
    property handle : ThreadHandle
    {% if flag?(:win32) %}
      property environment : UInt8* = Pointer(UInt8).null # the TEB
    {% elsif flag?(:darwin) %}
      property port : UInt32 = 0_u32 # the Mach thread
    {% elsif flag?(:gc_direct_suspend) %}
      property context : Void* = Pointer(Void).null # where the stopped thread's registers are
      property stop_word : UInt32 = 0_u32           # see `threads/stop_linux.cr`
    {% end %}
    # Highest address of the thread's native stack.
    property native_bottom : Void*
    # Bottom of the stack the thread currently runs on (e.g. a fiber stack),
    # set by the runtime before scanning; null means `native_bottom`.
    property scan_bottom : Void*
    property stack_top : Void*
    # Keeps the fields below in their cache lines.
    @padding : StaticArray(UInt64, 2)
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
    # during which it must not be stopped (see `threads/suspend_*.cr`).
    property in_alloc : UInt8
    # A suspension was requested while `in_alloc` was set (only with signals).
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
      @handle = uninitialized ThreadHandle
      @native_bottom = @scan_bottom = @stack_top = Pointer(Void).null
      @padding = StaticArray(UInt64, 2).new(0_u64)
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

  # The allocation lock and the thread that holds it, in cache lines of their own.
  struct Lock
    @padding : CachePadding
    @mutex : OS::Mutex
    property owner : ThreadState*
    # Threads asleep until the lock is free, and whether its owner has collected
    # (see `Threads.give_way`).
    property waiting : Int32
    property? collected : Bool
    @padding_after : CachePadding

    def initialize
      @padding = @padding_after = CachePadding.new(0_u64)
      @mutex = OS::Mutex.new
      @owner = Pointer(ThreadState).null
      @waiting = 0
      @collected = false
    end

    @[AlwaysInline]
    def mutex : OS::Mutex*
      pointerof(@mutex)
    end
  end

  # Thread registry, locking and stop-the-world. Every allocating thread must
  # be registered (`spawn`ed threads self-register, the main thread at heap
  # initialization, others on their first allocation). A thread is never stopped
  # in the allocation fast path or in a fiber switch.
  module Threads
    # Spins before a thread sleeps until the lock is free.
    LOCK_SPINS = 100

    # When `give_way` stops: after this many yields, but not before this time (ns).
    # Waking a thread takes about 50 us on Linux, where yielding takes some time
    # too. On macOS it returns at once if a CPU is idle.
    GIVE_WAY_YIELDS =           200
    GIVE_WAY_TIME   = 1_000_000_u64

    @@head = uninitialized ThreadState*
    @@count = uninitialized Int32
    class_getter count
    @@lock = uninitialized Lock
    @@switches_blocked = uninitialized Int32 # no thread may start a fiber switch
    @@pending_roots = uninitialized AddressTable(UInt8)

    # The allocation lock: serializes slow paths, collections and all
    # shared heap state.
    @[AlwaysInline]
    def self.lock : Nil
      wait_for_lock if !@@lock.mutex.value.try_lock
      Atomics.store_relaxed(pointerof(@@lock.@owner), current)
    end

    @[AlwaysInline]
    def self.unlock : Nil
      collected = @@lock.collected?
      @@lock.collected = false if collected
      Atomics.store_relaxed(pointerof(@@lock.@owner), Pointer(ThreadState).null)
      @@lock.mutex.value.unlock
      give_way if collected && Atomics.load_relaxed(pointerof(@@lock.@waiting)) != 0
    end

    # Registers the current thread (idempotent); the lock must be held.
    def self.register_current : Nil
      state = current
      return if state.value.registered?
      unblock_suspend_signal
      state.value = ThreadState.new
      identify_thread(state)
      state.value.native_bottom = Roots.current_thread_stack_bottom
      state.value.registered = true
      state.value.next = @@head
      @@head = state
      @@count += 1
      watch_exit(state)
    end

    # Most critical sections are much shorter than sleeping and waking up, so
    # this spins first. Afterwards, the holder is probably a collection, which
    # may be waiting for this thread to be suspended.
    @[NoInline]
    private def self.wait_for_lock : Nil
      # Crystal's handler for crashes allocates on Windows, also after one in here.
      Debug.fatal("allocation or collection inside of the collector") if Atomics.load_relaxed(pointerof(@@lock.@owner)) == current
      LOCK_SPINS.times do
        Intrinsics.pause
        next unless Atomics.load_relaxed(pointerof(@@lock.@owner)).null?
        return if @@lock.mutex.value.try_lock
      end
      unblock_suspend_signal
      Atomics.add(pointerof(@@lock.@waiting), 1)
      @@lock.mutex.value.lock
      Atomics.sub(pointerof(@@lock.@waiting), 1)
    end

    # Lets a thread that waits for the lock have it, after a collection by this
    # one. The world restarts before the collector releases the lock, so the
    # others go back to sleep, and threads that collect again and again would
    # take it every time before one of them has woken up.
    @[NoInline]
    private def self.give_way : Nil
      waiting = Atomics.load_relaxed(pointerof(@@lock.@waiting))
      start = OS.monotonic_ns
      yields = 0
      while yields < GIVE_WAY_YIELDS || OS.monotonic_ns &- start < GIVE_WAY_TIME
        return if Atomics.load_relaxed(pointerof(@@lock.@waiting)) < waiting
        OS.yield
        yields &+= 1
      end
    end

    # Remembers that the owner of the lock has collected.
    def self.collected : Nil
      @@lock.collected = true
    end

    # Unregisters the current thread; the lock must be held.
    def self.unregister_current : Nil
      state = current
      return unless state.value.registered?
      unwatch_exit
      unlink(state)
    end

    # :nodoc:
    #
    # The body of a thread that the runtime creates: registers it and calls the
    # block. *arg* was a pending root.
    def self.run_registered(arg : Void*, &)
      lock
      register_current
      remove_pending_root(arg)
      unlock

      result = yield

      lock
      unregister_current
      unlock
      result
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
          release_thread(state)
          @@count -= 1
          return
        end
        link = pointerof(t.value.@next)
      end
      state.value.registered = false
      Immix.assert false # registered state was not linked into the registry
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
    def self.add_pending_root(arg : Void*) : Nil
      return if arg.null?
      lock
      @@pending_roots.put(arg.address, 0_u8)
      unlock
    end

    # :nodoc:
    def self.remove_pending_root(arg : Void*) : Nil
      @@pending_roots.delete(arg.address) unless arg.null?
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
          OS.yield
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
          OS.yield
        end
      end
    end

    def self.allow_switches : Nil
      Atomics.store(pointerof(@@switches_blocked), 0)
    end
  end
end

{% if flag?(:win32) || flag?(:darwin) || flag?(:openbsd) || flag?(:gc_local_slot) %}
  require "./threads/local_slot"
{% elsif flag?(:x86_64) || flag?(:aarch64) %}
  require "./threads/local_native"
{% else %}
  {% raise "gc: unsupported architecture" %}
{% end %}

{% if flag?(:win32) %}
  require "./threads/create_windows"
{% else %}
  require "./threads/create_pthread"
{% end %}

{% if flag?(:win32) || flag?(:darwin) || flag?(:gc_direct_suspend) %}
  require "./threads/suspend_direct"
{% else %}
  require "./threads/suspend_signal"
{% end %}
