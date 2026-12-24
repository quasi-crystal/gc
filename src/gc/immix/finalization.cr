module GC::Immix
  record PendingFinalizer, object : Void*, finalizer : Proc(Void*, Nil)

  # A finalizer that has started, on a fiber or on a thread that has none. Fibers
  # can move to another thread meanwhile.
  record RunningFinalizer, object : Void*, fiber : Void*, thread : ThreadState*

  record FinalizerObject, base : UInt64, start : UInt8*, stop : UInt8*

  # A growable array in memory mapped outside the heap. Unlike Stack(T), it
  # commits and reserves only the storage actually needed by cycle handling.
  struct FinalizerStack(T)
    RETAINED_BYTES = 1_u64 << 20

    @entries : T*
    @size : UInt64
    @capacity : UInt64

    def initialize
      @entries = Pointer(T).null
      @size = @capacity = 0_u64
    end

    def push(value : T) : Nil
      Debug.fatal("finalizer stack: cannot map more than %llu bytes", bytes) if @size == @capacity && !grow
      @entries[@size] = value
      @size &+= 1
    end

    def pop : T
      Immix.assert !empty?
      @size &-= 1
      @entries[@size]
    end

    def empty? : Bool
      @size == 0
    end

    def size : UInt64
      @size
    end

    def full? : Bool
      @size == @capacity
    end

    def clear : Nil
      @size = 0_u64
    end

    # Removes the first *count* entries.
    def drop(count : UInt64) : Nil
      @size &-= count
      LibGCImmix.memmove(@entries.as(Void*), (@entries + count).as(Void*), @size &* sizeof(T))
    end

    def [](index : UInt64) : T
      @entries[index]
    end

    def []=(index : UInt64, value : T) : T
      @entries[index] = value
    end

    def pointer_at(index : UInt64) : T*
      @entries + index
    end

    # Pushes *value* unless there is no memory for it.
    def push?(value : T) : Bool
      return false if @size == @capacity && !grow
      @entries[@size] = value
      @size &+= 1
      true
    end

    # Makes room for *capacity* entries in total; false (and unchanged) if the
    # memory can't be mapped.
    def reserve(capacity : UInt64) : Bool
      return true if capacity <= @capacity
      entries = OS.try_map(capacity &* sizeof(T)).as(T*)
      return false if entries.null?
      OS.use_huge_pages(entries.as(UInt8*), capacity &* sizeof(T)) if Heap.huge_pages?
      LibGCImmix.memcpy(entries.as(Void*), @entries.as(Void*), @size &* sizeof(T)) if @size > 0
      OS.release(@entries.as(UInt8*), bytes) unless @entries.null?
      @entries = entries
      @capacity = capacity
      true
    end

    private def release : Nil
      OS.release(@entries.as(UInt8*), bytes) unless @entries.null?
      initialize
    end

    # Empties the stack, and unmaps its memory if that is more than small
    # programs need.
    def trim : Nil
      bytes > RETAINED_BYTES ? release : clear
    end

    private def bytes : UInt64
      @capacity &* sizeof(T)
    end

    # Large stacks grow faster: untouched memory is free, copying isn't.
    @[NoInline]
    private def grow : Bool
      return reserve(64_u64) if @capacity == 0
      return true if bytes >= HUGE_PAGE_SIZE.unsafe_div(2) && reserve(@capacity &* 4)
      reserve(@capacity &* 2)
    end
  end

  # The finalizers to run, first in, first out: when objects are queued all the
  # time, those queued first don't wait forever.
  struct FinalizerQueue
    @entries : FinalizerStack(PendingFinalizer)
    @first : UInt64
    # How many entries have been removed so far.
    getter removed : UInt64

    def initialize
      @entries = FinalizerStack(PendingFinalizer).new
      @first = @removed = 0_u64
    end

    def push(value : PendingFinalizer) : Nil
      if @entries.full? && @first > @entries.size.unsafe_div(2)
        # reuse the space of those removed (amortized constant cost per entry)
        @entries.drop(@first)
        @first = 0_u64
      end
      @entries.push(value)
    end

    # Removes the oldest entry; the queue must not be empty.
    def shift : PendingFinalizer
      Immix.assert !empty?
      value = @entries[@first]
      @first &+= 1
      @removed &+= 1
      clear if empty?
      value
    end

    # Adds all entries of *other* and empties it.
    def take(other : FinalizerQueue*) : Nil
      if empty?
        count = other.value.size
        entries = @entries
        @entries = other.value.@entries
        @first = other.value.@first
        other.value.replace(entries, count)
      else
        i = 0_u64
        while i < other.value.size
          push(other.value[i])
          i &+= 1
        end
        other.value.clear
      end
    end

    # Continues with the empty stack *entries* after `take` removed *count*.
    protected def replace(@entries : FinalizerStack(PendingFinalizer), count : UInt64) : Nil
      @first = 0_u64
      @removed &+= count
    end

    def size : UInt64
      @entries.size &- @first
    end

    def empty? : Bool
      @first == @entries.size
    end

    def [](index : UInt64) : PendingFinalizer
      @entries[@first &+ index]
    end

    # Also gives back the memory of a long queue.
    def clear : Nil
      @removed &+= size
      @entries.trim
      @first = 0_u64
    end
  end

  # The scanned (pointerful) objects `Heap.trace_finalizer` marked, in order.
  # Without memory to record one, it goes to the mark stack instead: everything
  # still gets marked, but the record stays incomplete.
  struct TracedObjects
    @objects : FinalizerStack(ScanRange)
    getter? complete : Bool

    def initialize
      @objects = FinalizerStack(ScanRange).new
      @complete = true
    end

    @[AlwaysInline]
    def push(range : ScanRange) : Nil
      return if @complete && @objects.push?(range)
      @complete = false
      Markers.main_stack.value.push(range)
    end

    @[AlwaysInline]
    def size : UInt64
      @objects.size
    end

    @[AlwaysInline]
    def [](index : UInt64) : ScanRange
      @objects[index]
    end

    def clear : Nil
      @objects.clear
      @complete = true
    end

    # Makes room for *capacity* objects in total.
    def reserve(capacity : UInt64) : Bool
      @objects.reserve(capacity)
    end

    def trim : Nil
      @objects.trim
      @complete = true
    end
  end

  # State of the SCC pass for one object of `TracedObjects` (same index).
  struct FinalizerVisit
    NONE = UInt32::MAX

    property order : UInt32     # in which it was discovered
    property component : UInt32 # set when that is complete
    property? on_stack : Bool
    property? candidate : Bool

    def initialize
      @order = @component = NONE
      @on_stack = @candidate = false
    end
  end

  struct FinalizerComponent
    property selected : UInt32 # the candidate to finalize, if any
    property? incoming : Bool

    def initialize(@selected : UInt32, @incoming : Bool)
    end
  end

  struct FinalizerFrame
    property p : UInt64*
    getter last : UInt64*
    getter object : UInt32
    getter order : UInt32
    property low : UInt32

    def initialize(@p : UInt64*, @last : UInt64*, @object : UInt32, @order : UInt32)
      @low = @order
    end
  end

  # Finalizers and disappearing links (weak references). Unreachable
  # finalizable objects pin their transitive closure for the sweep. Only graph
  # roots are queued; dependents stay registered and are reconsidered by later
  # collections. Queued objects remain roots until their finalizer has returned,
  # so it has finished before any finalizer of an object it refers to starts.
  module Finalization
    @@finalizers = uninitialized AddressTable(Proc(Void*, Nil))
    @@links = uninitialized AddressTable(UInt8)
    @@pending = uninitialized FinalizerQueue
    # What a `GC.collect` found and only its thread runs (see `claim`).
    @@claimed = uninitialized FinalizerQueue
    @@claim_active = uninitialized Bool
    @@running = uninitialized FinalizerStack(RunningFinalizer)
    @@fiber_hook = uninitialized Proc(Void*)

    # Returned by the fiber hook for a thread of the runtime that is starting.
    # It runs no finalizers: they could use the current fiber, and nothing would
    # rescue their exceptions.
    NO_FIBER_YET = 1_u64

    # Snapshot of finalizable objects not reached by real roots, what the fast
    # traversal marked from them, and the explicit Tarjan state used only if
    # that finds a cycle.
    @@candidate_list = uninitialized FinalizerStack(UInt64)
    @@traced = uninitialized TracedObjects
    @@slots = uninitialized FinalizerStack(UInt32) # hash table of 1 + index in @@traced
    @@slot_mask = uninitialized UInt64
    @@visits = uninitialized FinalizerStack(FinalizerVisit)
    @@frames = uninitialized FinalizerStack(FinalizerFrame)
    @@scc = uninitialized FinalizerStack(UInt32)
    @@components = uninitialized FinalizerStack(FinalizerComponent)
    @@next_order = uninitialized UInt32

    def self.setup : Bool
      @@finalizers = AddressTable(Proc(Void*, Nil)).new
      @@links = AddressTable(UInt8).new
      @@candidate_list = FinalizerStack(UInt64).new
      @@traced = TracedObjects.new
      @@slots = FinalizerStack(UInt32).new
      @@visits = FinalizerStack(FinalizerVisit).new
      @@frames = FinalizerStack(FinalizerFrame).new
      @@scc = FinalizerStack(UInt32).new
      @@components = FinalizerStack(FinalizerComponent).new
      @@pending = FinalizerQueue.new
      @@claimed = FinalizerQueue.new
      @@running = FinalizerStack(RunningFinalizer).new
      true
    end

    def self.register_finalizer(object : Void*, finalizer : Proc(Void*, Nil)) : Nil
      @@finalizers.put(object.address, finalizer)
    end

    # Drops the finalizer of the object of *size* bytes at *address*, and the
    # disappearing links stored in it: if they outlived it, a collection would
    # write null into whatever reuses the memory. To be called whenever a
    # tracked object (see `Heap.track_object`) is freed or has moved; as with
    # Boehm, neither follows a move. Lock must be held.
    def self.unregister(address : UInt64, size : UInt64) : Nil
      @@finalizers.delete(address)
      @@links.delete_range(address, size)
    end

    def self.register_link(link : Void**) : Nil
      @@links.put(link.address, 0_u8)
    end

    def self.each_registered(& : UInt64 ->) : Nil
      @@finalizers.each_and_delete { |address, _| yield address; false }
      @@links.each_and_delete { |address, _| yield address; false }
    end

    def self.finalizer_count : UInt64
      @@finalizers.size
    end

    def self.pending_count : UInt64
      @@pending.size &+ @@claimed.size
    end

    def self.scan_pending : Nil
      i = 0_u64
      while i < @@pending.size
        Heap.mark_word(@@pending[i].object.address)
        i &+= 1
      end
      i = 0_u64
      while i < @@claimed.size
        Heap.mark_word(@@claimed[i].object.address)
        i &+= 1
      end
      i = 0_u64
      while i < @@running.size
        Heap.mark_word(@@running[i].object.address)
        i &+= 1
      end
    end

    # Called after the transitive closure of the roots has been marked.
    def self.process : Nil
      # Clear dead targets before finalization can mark through their containers.
      @@links.each_and_delete do |address|
        link = Pointer(Void*).new(address)
        if (target = link.value.address) == 0
          true
        elsif Heap.in_heap?(target) && !Heap.live?(target)
          link.value = Pointer(Void).null
          true
        else
          false
        end
      end

      prepare_candidates
      # Without the memory to order the cycles, only queue what no candidate
      # leads to. The others are marked, so later collections try again.
      queue_acyclic_roots unless trace_candidates && select_cycle_roots
      trim

      # Finalizer marking may have resurrected a link's container. Remove only
      # links whose containers are still dead, preserving live targets.
      @@links.each_and_delete do |address|
        Heap.in_heap?(address) && !Heap.live?(address)
      end
    end

    # Real-root reachability must be snapshotted before any finalizer trace:
    # afterwards a marked finalizable object may be a dependent, not a root.
    private def self.prepare_candidates : Nil
      @@candidate_list.clear
      @@finalizers.each_and_delete do |address, _|
        unless Heap.live?(address)
          @@candidate_list.push(address)
        end
        false
      end
    end

    # Boehm's fast traversal: scan outgoing edges without marking each start.
    # Still-unmarked starts are acyclic graph roots. A start marked by its own
    # trace is cyclic and needs the SCC fallback; do not clear its mark, since
    # doing so would invalidate the closure of already-marked intermediate
    # objects and could queue a parent and its dependent together.
    private def self.trace_candidates : Bool
      cycle = false
      @@traced.clear
      i = 0_u64
      while i < @@candidate_list.size
        address = @@candidate_list[i]
        unless Heap.live?(address)
          Heap.trace_finalizer(address, pointerof(@@traced))
          cycle = true if Heap.live?(address)
        end
        i &+= 1
      end
      cycle
    end

    private def self.queue_acyclic_roots : Nil
      i = 0_u64
      while i < @@candidate_list.size
        address = @@candidate_list[i]
        unless Heap.live?(address)
          finalizer = @@finalizers.value_at(address)
          @@pending.push(PendingFinalizer.new(Pointer(Void).new(address), finalizer))
          # The outgoing closure was traced above; do not scan the start again.
          Heap.mark_finalizer_root(address)
          @@finalizers.delete(address)
        end
        i &+= 1
      end
    end

    # Iterative Tarjan SCC over the actual conservative object graph. False if
    # it can't get the memory it needs; nothing has changed then.
    #
    # It only visits the candidates and the objects `trace_candidates` marked,
    # and ignores edges to others, so it costs nothing for the live objects
    # they reference. An object on a path from one candidate to another (or
    # back) is always among those visited: it has a pointer, so it is scanned;
    # it is reachable from a candidate, so it is marked by now; and it wasn't
    # marked before the trace, as the real roots' closure was complete and
    # would have held the candidate the path leads to. All others are atomic or
    # were live, and lead to no candidate. Neither the candidates' components
    # nor the edges into them depend on such objects.
    #
    # The trace has marked them all, except candidates nothing leads to.
    private def self.select_cycle_roots : Bool
      return false unless index_traced
      @@visits.clear
      @@frames.clear
      @@scc.clear
      @@components.clear
      @@next_order = 0_u32
      i = 0_u64
      while i < @@traced.size
        @@visits.push(FinalizerVisit.new)
        i &+= 1
      end
      i = 0_u64
      while i < @@candidate_list.size
        object = traced_index(@@candidate_list[i])
        @@visits.pointer_at(object.to_u64!).value.candidate = true if object != FinalizerVisit::NONE
        i &+= 1
      end

      i = 0_u64
      while i < @@candidate_list.size
        object = traced_index(@@candidate_list[i])
        if object != FinalizerVisit::NONE && @@visits[object.to_u64!].order == FinalizerVisit::NONE
          discover(object)
          Heap.mark_finalizer_root(@@candidate_list[i])
          drain_components
        end
        i &+= 1
      end

      i = 0_u64
      while i < @@candidate_list.size
        address = @@candidate_list[i]
        object = traced_index(address)
        if object != FinalizerVisit::NONE
          component = @@components[@@visits[object.to_u64!].component.to_u64!]
          if component.selected == object && !component.incoming?
            finalizer = @@finalizers.value_at(address)
            @@pending.push(PendingFinalizer.new(Pointer(Void).new(address), finalizer))
            @@finalizers.delete(address)
          end
        end
        i &+= 1
      end
      Heap.count_cycle_visits(@@next_order.to_u64!)
      true
    end

    # Adds the candidates the trace didn't record (nothing leads to them, or
    # they are atomic) to @@traced and builds the table to look objects up in
    # it. False if there isn't the memory for that and for the SCC pass.
    private def self.index_traced : Bool
      return false unless @@traced.complete?
      objects = @@traced.size &+ @@candidate_list.size
      return false if objects >= FinalizerVisit::NONE
      slots = 1_u64 << (64 &- (objects &* 2).leading_zeros_count)
      return false unless @@traced.reserve(objects) && @@slots.reserve(slots) && @@visits.reserve(objects) &&
                          @@frames.reserve(objects) && @@scc.reserve(objects) && @@components.reserve(objects)
      LibGCImmix.memset(@@slots.pointer_at(0_u64).as(Void*), 0, slots &* sizeof(UInt32))
      @@slot_mask = slots &- 1

      i = 0_u64
      while i < @@traced.size
        ahead = i &+ Heap::PREFETCH_DISTANCE
        if ahead < @@traced.size
          LibGCImmix.prefetch(@@slots.pointer_at(first_slot(@@traced[ahead].start.address)).as(Void*), 1, 3, 1)
        end
        @@slots[find_slot(@@traced[i].start.address)] = i.to_u32! &+ 1
        i &+= 1
      end
      i = 0_u64
      while i < @@candidate_list.size
        address = @@candidate_list[i]
        slot = find_slot(address)
        if @@slots[slot] == 0
          object = Heap.finalizer_object(address)
          if object.base != 0
            stop = object.stop.null? ? object.start : object.stop
            @@traced.push(ScanRange.new(object.start, stop))
            @@slots[slot] = @@traced.size.to_u32!
          end
        end
        i &+= 1
      end
      true
    end

    @[AlwaysInline]
    private def self.first_slot(address : UInt64) : UInt64
      ((address >> GRANULE_SHIFT) &* AddressTable::HASH_MULTIPLIER) >> 32 & @@slot_mask
    end

    # The slot of the object at *address*, or the empty one it belongs in.
    @[AlwaysInline]
    private def self.find_slot(address : UInt64) : UInt64
      slot = first_slot(address)
      while (entry = @@slots[slot]) != 0
        break if @@traced[entry.to_u64! &- 1].start.address == address
        slot = (slot &+ 1) & @@slot_mask
      end
      slot
    end

    # The index in @@traced of the object at *address*, `NONE` if it isn't there.
    @[AlwaysInline]
    private def self.traced_index(address : UInt64) : UInt32
      @@slots[find_slot(address)] &- 1 # an empty slot gives NONE
    end

    # Gives back the memory a large dead graph took.
    private def self.trim : Nil
      @@candidate_list.trim
      @@traced.trim
      @@slots.trim
      @@visits.trim
      @@frames.trim
      @@scc.trim
      @@components.trim
    end

    private def self.discover(object : UInt32) : Nil
      order = @@next_order
      @@next_order &+= 1
      visit = @@visits.pointer_at(object.to_u64!)
      visit.value.order = order
      visit.value.on_stack = true
      @@scc.push(object)
      range = @@traced[object.to_u64!]
      @@frames.push(FinalizerFrame.new(range.start.as(UInt64*), range.stop.as(UInt64*), object, order))
    end

    private def self.drain_components : Nil
      until @@frames.empty?
        frame = @@frames.pointer_at(@@frames.size &- 1)
        p = frame.value.p
        if p < frame.value.last
          frame.value.p = p + 1
          base = Heap.finalizer_object(p.value).base
          next if base == 0
          object = traced_index(base)
          next if object == FinalizerVisit::NONE # leads to no candidate
          visit = @@visits.pointer_at(object.to_u64!)
          if visit.value.order == FinalizerVisit::NONE
            discover(object)
          elsif visit.value.on_stack?
            frame.value.low = visit.value.order if visit.value.order < frame.value.low
          else
            # An edge to a completed component is an incoming edge.
            @@components.pointer_at(visit.value.component.to_u64!).value.incoming = true
          end
        else
          done = @@frames.pop
          complete_component(done.object) if done.low == done.order
          unless @@frames.empty?
            parent = @@frames.pointer_at(@@frames.size &- 1)
            parent.value.low = done.low if done.low < parent.value.low
          end
        end
      end
    end

    private def self.complete_component(root : UInt32) : Nil
      component = @@components.size.to_u32!
      selected = FinalizerVisit::NONE
      loop do
        object = @@scc.pop
        visit = @@visits.pointer_at(object.to_u64!)
        visit.value.component = component
        visit.value.on_stack = false
        selected = object if selected == FinalizerVisit::NONE && visit.value.candidate?
        break if object == root
      end
      # A completed tree child is a different SCC and has an incoming edge
      # from its parent. A same-SCC child would not have completed at its root.
      @@components.push(FinalizerComponent.new(selected, !@@frames.empty?))
    end

    def self.pending? : Bool
      !@@pending.empty? || !@@claimed.empty?
    end

    # Sets the procedure that returns the current fiber, null if there is none, or
    # `NO_FIBER_YET`. It must not allocate or lock.
    def self.fiber_hook=(hook : Proc(Void*)) : Nil
      @@fiber_hook = hook
    end

    # Reserves the queued finalizers for the current thread, which must call
    # `run_pending` with the result next: when `GC.collect` returns, those it
    # found have finished, not only started on another thread. Those queued later
    # are free for all. Only one thread at a time can do this. To be called in
    # the critical section of the collection.
    def self.claim : Bool
      fiber, _ = context
      return false if @@claim_active || fiber.address == NO_FIBER_YET || running?(fiber)
      @@claimed.take(pointerof(@@pending))
      @@claim_active = true
    end

    # Runs queued finalizers, the oldest first, without holding the lock (they
    # may allocate): at most *limit*, and none that is queued later, as other
    # threads can queue more all the time.
    #
    # As with Boehm, any number of threads run finalizers at once, so that the
    # threads that make garbage can keep up with it. A finalizer never
    # interrupts another one of the same fiber.
    def self.run_pending(limit : UInt64, claimed : Bool = false) : Nil
      fiber, thread = context
      return if fiber.address == NO_FIBER_YET && !claimed
      Threads.lock
      if running?(fiber)
        Threads.unlock
        return
      end
      stop = @@pending.removed &+ @@pending.size
      begin
        while limit > 0
          limit &-= 1
          if !@@claimed.empty? && claimed == @@claim_active
            item = @@claimed.shift # (without a claim: left over by an exception)
          elsif !claimed && @@pending.removed < stop
            item = @@pending.shift
          else
            break
          end
          @@running.push(RunningFinalizer.new(item.object, fiber, thread))
          Threads.unlock
          begin
            item.finalizer.call(item.object)
          ensure
            Threads.lock
            finished(fiber, thread)
          end
        end
      ensure
        @@claim_active = false if claimed
        Threads.unlock
      end
    end

    # The current fiber, or the thread if it has none.
    private def self.context : {Void*, ThreadState*}
      fiber = @@fiber_hook.pointer.null? ? Pointer(Void).null : @@fiber_hook.call
      {fiber, fiber.null? ? Threads.current : Pointer(ThreadState).null}
    end

    # Whether this fiber or thread is in a finalizer.
    private def self.running?(fiber : Void*) : Bool
      i = 0_u64
      while i < @@running.size
        entry = @@running[i]
        return true if entry.fiber.null? ? entry.thread == Threads.current : entry.fiber == fiber
        i &+= 1
      end
      false
    end

    private def self.finished(fiber : Void*, thread : ThreadState*) : Nil
      i = 0_u64
      while i < @@running.size
        entry = @@running[i]
        if entry.fiber == fiber && entry.thread == thread
          last = @@running.pop
          @@running[i] = last if i < @@running.size
          return
        end
        i &+= 1
      end
    end

    # Called in the child of a `fork`. If *threads_lost*, objects from before the
    # fork aren't finalized in the child at all: a lost thread can still be using
    # an object that nothing else refers to (destroying a condition variable, for
    # example, blocks until its waiters are gone). The old table is just dropped,
    # which is cheap: most children only `exec`.
    #
    # Finalizers that lost threads were running finish only in the parent. They
    # don't keep others from running, so those of fibers may stay in @@running;
    # but a new thread can get the address of a lost thread's state.
    def self.after_fork(threads_lost : Bool) : Nil
      return unless threads_lost
      @@finalizers = AddressTable(Proc(Void*, Nil)).new
      @@pending.clear
      @@claimed.clear
      @@claim_active = false
      i = 0_u64
      while i < @@running.size
        entry = @@running[i]
        if entry.fiber.null? && entry.thread != Threads.current
          last = @@running.pop
          @@running[i] = last if i < @@running.size
        else
          i &+= 1
        end
      end
    end
  end
end
