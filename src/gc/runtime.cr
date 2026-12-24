# Implementation of the `GC` module API expected by the upstream stdlib.
# The only place that knows stdlib types (`Thread`, `Fiber`); all else is `GC::Immix`.
#
# The interface, and a few short methods, come from `src/gc/boehm.cr` of Crystal
# 1.22.3, Copyright 2012-2026 Manas Technology Solutions, licensed under
# Apache-2.0 WITH Swift-exception, and were changed for Gangue: see NOTICE.md.

module GC
  {% if flag?(:quasi_arenas) %}
    # The hooks of the quasicrystal compiler's arenas (`Crystal::Arena`,
    # compiled with `--arenas`): the scan memory of every fiber's arena is a
    # root (`collect_roots`, through `LibGC.push_all`), `realloc` of an
    # arena block moves it to the heap, and `free` of one does nothing (it
    # isn't in the heap). The arena runtime refuses to compile without this
    # constant.
    ARENA_HOOKS = true
  {% end %}

  # :nodoc:
  #
  # Called by allocation slow paths and after `GC.collect`, without locks: the
  # arena runtime may give memory it hasn't used for a while back to the
  # system (it decides how often). Otherwise a program that stops using its
  # arenas would keep them. Older arena runtimes don't have this.
  @[AlwaysInline]
  def self.trim_arenas : Nil
    {% if flag?(:quasi_arenas) && Crystal::Arena.class.has_method?(:trim) %}
      Crystal::Arena.trim
    {% end %}
  end

  @@forked = uninitialized Bool # this process is the child of a `fork`

  # :nodoc:
  def self.init : Nil
    # the heap initializes itself on the first allocation (before `GC.init`)
    # and prepares to stop the other threads
    Immix::Heap.collect_hook = -> { GC.collect_from_allocator }
    {% if flag?(:unix) %}
      Immix::Threads.fork_hook = -> { GC.forget_other_threads }
    {% end %}
    Immix::Finalization.fiber_hook = -> do
      if thread = Thread.current?
        fiber = thread.current_fiber?
        # `Thread#start` is allocating it
        fiber ? fiber.as(Void*) : Pointer(Void).new(Immix::Finalization::NO_FIBER_YET)
      else
        Pointer(Void).null
      end
    end
  end

  # :nodoc:
  @[AlwaysInline]
  @[Quasi::NoAlias]
  def self.malloc(size : LibC::SizeT) : Void*
    Immix::Heap.malloc(size)
  end

  # :nodoc:
  @[AlwaysInline]
  @[Quasi::Allocator]
  @[Quasi::NoAlias]
  def self.malloc_atomic(size : LibC::SizeT) : Void*
    Immix::Heap.malloc_atomic(size)
  end

  # :nodoc:
  @[AlwaysInline]
  @[Quasi::NoAlias]
  def self.malloc_uninitialized(size : LibC::SizeT) : Void*
    Immix::Heap.malloc_uninitialized(size)
  end

  # :nodoc:
  @[AlwaysInline]
  @[Quasi::NoAlias]
  def self.malloc_atomic_zeroed(size : LibC::SizeT) : Void*
    Immix::Heap.malloc_atomic_zeroed(size)
  end

  # :nodoc:
  @[Quasi::Allocator]
  def self.realloc(pointer : Void*, size : LibC::SizeT) : Void*
    {% if flag?(:quasi_arenas) %}
      # a block of an arena moves to the heap
      return Crystal::Arena.realloc(pointer, size.to_u64) if Crystal::Arena.includes?(pointer)
    {% end %}
    Immix::Heap.realloc(pointer, size)
  end

  # :nodoc:
  #
  # NOTE: an arena block's growth isn't zeroed (`Crystal::Arena.realloc`
  # doesn't know the block's size).
  def self.realloc_zeroed(pointer : Void*, size : LibC::SizeT) : Void*
    {% if flag?(:quasi_arenas) %}
      return Crystal::Arena.realloc(pointer, size.to_u64) if Crystal::Arena.includes?(pointer)
    {% end %}
    Immix::Heap.realloc(pointer, size, zero: true)
  end

  # :nodoc:
  def self.free(pointer : Void*) : Nil
    Immix::Heap.free(pointer)
  end

  # Collects the HEAP memory now and runs pending finalizers.
  def self.collect : Nil
    Immix::Heap.collect_explicitly(finalize: true)
  end

  # :nodoc:
  #
  # Collection triggered by the allocator. Finalizers are queued and run by
  # the allocation slow path after releasing the lock, not here.
  def self.collect_from_allocator : Nil
    collect_roots
  end

  private def self.collect_roots : Nil
    Immix::Heap.collect do
      current = Fiber.current?

      # `Thread.unsafe_each`/`Fiber.unsafe_each` aren't safe before
      # `Thread.init`/`Fiber.init` (no main fiber, no other threads yet)
      if current || Immix::Threads.count > 1 || @@forked
        Thread.unsafe_each do |thread|
          next unless fiber = thread.current_fiber?
          state = thread.gc_thread_handler.as(Immix::ThreadState*)
          if state.null?
            {% if flag?(:unix) %} push_lost_fiber(fiber) {% end %}
          else
            state.value.scan_bottom = fiber.@stack.bottom
          end
        end

        # stacks of fibers that don't run (running ones are scanned with their thread)
        Fiber.unsafe_each do |fiber|
          fiber.push_gc_roots unless fiber.running?
          {% if flag?(:quasi_arenas) %}
            # the arena of every fiber, the running ones included
            {% if Crystal::Arena.class.has_method?(:push_suspended_roots) %}
              # a suspended fiber's arena only up to its bump
              if fiber.running?
                Crystal::Arena.push_roots(fiber.arena_slot)
              else
                Crystal::Arena.push_suspended_roots(fiber.arena_slot)
              end
            {% else %}
              Crystal::Arena.push_roots(fiber.arena_slot)
            {% end %}
          {% end %}
        end
      end

      link = @@before_collect
      while link
        link.value.call
        link = link.next
      end

      # the running fiber's stack and registers (no fiber exists yet early in startup)
      bottom = current ? current.@stack.bottom : Immix::Threads.current.value.native_bottom
      Immix::Roots.scan_current_stack(bottom)
    end
  end

  {% if flag?(:unix) %}
    # :nodoc:
    #
    # Called in the child of a `fork`, which has only the calling thread, while
    # the stdlib's lists still have all threads and fibers. The threads that
    # were lost lose their handler: a new thread may get the same address.
    #
    # The fibers they were running can't continue, but the child can reach what
    # is on their stacks (a fiber about to wait for a channel has its list node
    # there), so those are still scanned (`push_lost_fiber`). The threads' native
    # stacks aren't: the C library reuses or unmaps them. Only the initial
    # stack remains, where the main fiber runs, which any thread may resume.
    def self.forget_other_threads : Nil
      @@forked = true
      current = Thread.current?
      initial = true # the first thread is the one that started the program
      Thread.unsafe_each do |thread|
        unless thread.same?(current)
          thread.gc_thread_handler = Pointer(Void).null
          if fiber = thread.current_fiber?
            pointerof(fiber.@context).value.stack_top = Pointer(Void).null # unknown
          end
          if !initial && (fiber = thread.main_fiber?)
            pointerof(fiber.@context).value.stack_top = fiber.@stack.bottom # nothing to scan
          end
        end
        initial = false
      end
    end

    # Scans the stack of a fiber that was running on a thread lost in a `fork`.
    # Its stack pointer is unknown, so the stack starts at its lowest non-zero
    # word (searched once: the stack doesn't change anymore).
    private def self.push_lost_fiber(fiber : Fiber) : Nil
      context = pointerof(fiber.@context)
      if context.value.stack_top.null?
        stop = fiber.@stack.bottom.address
        # the lowest page is a guard page, or not mapped yet (initial stack)
        start = Immix::OS.lowest_mapped(stop, fiber.@stack.pointer.address &+ Immix::OS.page_size)
        top = Pointer(UInt64).new(start)
        while top.address < stop && top.value == 0
          top += 1
        end
        context.value.stack_top = top.as(Void*)
      end
      fiber.push_gc_roots
    end
  {% end %}

  # Enables GC collections; must be called as many times as `GC.disable`.
  def self.enable : Nil
    raise "GC is not disabled" unless Immix::Heap.enable
  end

  def self.disable : Nil
    Immix::Heap.disable
  end

  # :nodoc:
  def self.max_heap_size=(size : UInt64) : UInt64
    Immix::Heap.maximum_heap_size = size
    size
  end

  # :nodoc:
  def self.is_heap_ptr(pointer : Void*) : Bool
    Immix::Heap.heap_pointer?(pointer.address)
  end

  # :nodoc:
  def self.add_finalizer(object : Reference) : Nil
    add_finalizer_impl(object)
  end

  private def self.add_finalizer_impl(object : T) forall T
    Immix::Heap.register_finalizer(object.as(Void*), ->(obj : Void*) {
      obj.as(T).finalize
      nil
    })
  end

  # :nodoc:
  # Compatibility shim: only `Reference` instances receive finalizers (see the
  # overload above); other objects are ignored, matching the stdlib Boehm fallback.
  def self.add_finalizer(object)
  end

  # :nodoc:
  def self.register_disappearing_link(pointer : Void**)
    Immix::Heap.register_disappearing_link(pointer)
  end

  def self.stats : GC::Stats
    s = Immix::Heap.stats
    Stats.new(
      heap_size: Immix::Heap.committed_bytes,
      free_bytes: Immix::Heap.free_bytes,
      unmapped_bytes: 0_u64,
      bytes_since_gc: s.allocated_since_gc,
      total_bytes: s.total_allocated)
  end

  def self.prof_stats
    s = Immix::Heap.stats
    ProfStats.new(
      heap_size: Immix::Heap.committed_bytes,
      free_bytes: Immix::Heap.free_bytes,
      unmapped_bytes: 0_u64,
      bytes_since_gc: s.allocated_since_gc,
      bytes_before_gc: s.total_allocated &- s.allocated_since_gc,
      non_gc_bytes: 0_u64,
      gc_no: s.collections,
      # `phase_markers` includes the collecting thread. Before the first
      # collection it is zero, so there are no auxiliary markers to report.
      markers_m1: Math.max(Immix::Markers.phase_markers - 1, 0).to_u64!,
      # Gangue's sweep reports live bytes, not Boehm's approximate reclaimed
      # byte count. Explicit frees and free-list reuse are accounted separately,
      # so a live-byte delta would not have the same meaning; leave both fields
      # zero rather than fabricate a reclaimed-byte total.
      bytes_reclaimed_since_gc: 0_u64,
      reclaimed_bytes_before_gc: 0_u64,
      expl_freed_bytes_since_gc: s.freed_explicitly,
      obtained_from_os_bytes: Immix::OS.obtained_from_os_bytes)
  end

  {% if flag?(:win32) %}
    # :nodoc:
    def self.beginthreadex(security : Void*, stack_size : LibC::UInt, start_address : Void* -> LibC::UInt, arglist : Void*, initflag : LibC::UInt, thrdaddr : LibC::UInt*) : LibC::HANDLE
      handle = Immix::Threads.create(security, stack_size, start_address, arglist, initflag, thrdaddr)
      raise RuntimeError.from_errno("_beginthreadex") if handle.null?
      handle.as(LibC::HANDLE)
    end
  {% else %}
    # :nodoc:
    def self.pthread_create(thread : LibC::PthreadT*, attr : LibC::PthreadAttrT*, start : Void* -> Void*, arg : Void*)
      Immix::Threads.create(thread, attr, start, arg)
    end

    # :nodoc:
    def self.pthread_join(thread : LibC::PthreadT)
      LibC.pthread_join(thread, nil)
    end

    # :nodoc:
    def self.pthread_detach(thread : LibC::PthreadT)
      LibC.pthread_detach(thread)
    end
  {% end %}

  # :nodoc:
  #
  # Returns the collector's state of the current thread (stored by the
  # stdlib as `Thread#gc_thread_handler`) and the bottom of its stack.
  def self.current_thread_stack_bottom : {Void*, Void*}
    state = Immix::Threads.current
    bottom = state.value.registered? ? state.value.native_bottom : Immix::Roots.current_thread_stack_bottom
    {state.as(Void*), bottom}
  end

  {% if !flag?(:without_mt) %}
    # :nodoc:
    # Compatibility shim: this collector captures stack bounds during its own
    # root collection instead of storing them through this hook.
    def self.set_stackbottom(thread_handle : Void*, stack_bottom : Void*)
    end
  {% else %}
    # :nodoc:
    # Compatibility shim: this collector captures stack bounds during its own
    # root collection instead of storing them through this hook.
    def self.set_stackbottom(stack_bottom : Void*)
    end
  {% end %}

  # :nodoc:
  def self.lock_read
    # without MT the scheduler doesn't pair these calls (see `Fiber#run`)
    {% unless flag?(:without_mt) %}
      Immix::Threads.enter_switch
    {% end %}
  end

  # :nodoc:
  def self.unlock_read
    # without MT the scheduler doesn't pair these calls (see `Fiber#run`)
    {% unless flag?(:without_mt) %}
      Immix::Threads.leave_switch
    {% end %}
  end

  # :nodoc:
  def self.lock_write
    # without MT the scheduler doesn't pair these calls (see `Fiber#run`)
    {% unless flag?(:without_mt) %}
      Immix::Threads.lock
      Immix::Threads.block_switches(wait: true)
    {% end %}
  end

  # :nodoc:
  def self.unlock_write
    # without MT the scheduler doesn't pair these calls (see `Fiber#run`)
    {% unless flag?(:without_mt) %}
      Immix::Threads.allow_switches
      Immix::Threads.unlock
    {% end %}
  end

  # :nodoc:
  def self.push_stack(stack_top, stack_bottom)
    # a suspended fiber's stack is stable while the world is stopped, so
    # with parallel markers it is pushed and scanned in parallel
    Immix::Heap.scan_root_range(stack_top.as(UInt8*), stack_bottom.as(UInt8*))
  end

  # A list that a collection can walk at any time.
  private class Link(T)
    getter value : T
    property next : Link(T)?

    def initialize(@value, @next)
    end
  end

  @@roots : Link(Void*)? = nil
  @@before_collect : Link(->)? = nil

  # :nodoc:
  #
  # Keeps *object* alive for the rest of the program.
  def self.add_root(object : Reference) : Nil
    link = Link(Void*).new(object.as(Void*), nil)
    Immix::Threads.lock
    link.next = @@roots
    @@roots = link
    Immix::Threads.unlock
  end

  # :nodoc:
  #
  # Calls *block* in every collection, while the world is stopped, to report
  # more roots with `push_stack`. It must not allocate. Blocks can't be removed;
  # the newest is called first.
  def self.before_collect(&block : ->) : Nil
    link = Link(->).new(block, nil)
    Immix::Threads.lock
    link.next = @@before_collect
    @@before_collect = link
    Immix::Threads.unlock
  end

  # :nodoc:
  def self.stop_world : Nil
    Immix::Threads.lock
    Immix::Threads.register_current
    Immix::Threads.stop_world
  end

  # :nodoc:
  def self.start_world : Nil
    Immix::Threads.start_world
    Immix::Threads.unlock
  end

  {% if Immix::Threads.has_constant?(:SIG_SUSPEND) %}
    # :nodoc:
    def self.sig_suspend : Signal
      Signal.new(Immix::Threads::SIG_SUSPEND)
    end
  {% end %}

  {% if compare_versions(Crystal::VERSION, "1.23.0-dev") >= 0 %}
    # :nodoc:
    def self.syscall(*args : *T, &proc : *T ->) : Nil forall T
      proc.call(*args)
    end
  {% else %}
    # :nodoc:
    #
    # (quasicrystal can't compile the newer signature)
    def self.syscall(&proc : ->) : Nil
      proc.call
    end
  {% end %}
end

# :nodoc:
#
# Compatibility with code that queries Boehm GC directly (for example the
# stdlib's specs use `LibGC.size`, quasicrystal's `--free-poison` uses
# `LibGC.base` and `LibGC.size`). Instance methods with `extend self`, so
# `LibGC.has_method?(:base)` sees them, as it sees a lib's funs.
module LibGC
  extend self

  # The start of the allocation containing *pointer* (which may be an
  # interior pointer), or null if it isn't within an allocated object (like
  # `GC_base`).
  def base(pointer : Pointer) : Void*
    Pointer(Void).new(GC::Immix::Heap.base_of(pointer.address))
  end

  def size(pointer : Pointer) : LibC::SizeT
    LibC::SizeT.new(GC::Immix::Heap.size_of(pointer.address))
  end

  # Adds `[bottom, top)` to the roots of the collection in progress, scanned
  # in parallel by the markers (`GC_push_all`; quasicrystal's arenas push
  # their scan memory with it). Only during root collection.
  def push_all(bottom : Void*, top : Void*) : Nil
    GC::Immix::Heap.push_range(bottom.as(UInt8*), top.as(UInt8*))
  end
end

# `push_slow` has a buffer of 2 KiB on its stack. If LLVM inlines it into the
# scheduler, which any unrelated change can cause, the buffer is in the frames of
# every suspended fiber: several times as much stack to scan, mostly stale words.
# It moves 128 fibers at a time, so a call more doesn't matter.
macro finished
  {% if Fiber.has_constant?(:ExecutionContext) && Fiber::ExecutionContext.has_constant?(:Runnables) %}
    {% method = Fiber::ExecutionContext::Runnables.methods.find { |m| m.name == "push_slow" } %}
    # (if it has the annotation already, this only adds a call)
    {% if method && method.return_type.stringify == "Bool" &&
            method.args.map(&.stringify) == ["fiber : Fiber", "head : UInt32", "tail : UInt32"] %}
      class Fiber::ExecutionContext::Runnables(N)
        @[NoInline]
        private def push_slow(fiber : Fiber, head : UInt32, tail : UInt32) : Bool
          previous_def
        end
      end
    {% end %}
  {% end %}

  # The same for the buffers of the event loop (2.6 KiB), which the scheduler
  # without execution contexts runs on the stack of the fiber that waits.
  {% if Crystal::EventLoop.has_constant?(:Polling) %}
    {% method = Crystal::EventLoop::Polling.methods.find { |m| m.name == "run" && !m.accepts_block? } %}
    {% if method && method.return_type.stringify == "Bool" && method.args.map(&.stringify) == ["blocking : Bool"] %}
      abstract class Crystal::EventLoop::Polling
        @[NoInline]
        def run(blocking : Bool) : Bool
          previous_def
        end
      end
    {% end %}
  {% end %}
end
