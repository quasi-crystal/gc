# The child of a `fork` can use the GC whatever the other threads were doing:
# they don't exist there, but their locks, stacks and allocators do. It
# allocates, collects (with parallel markers), creates threads, runs
# finalizers and forks again. An alarm kills a child that hangs.

# Allocates pointer-free memory that escapes: a compiler with escape analysis may
# put other buffers on the stack or in an arena, and then no finalizers run.
module Churn
  @@last = Pointer(UInt8).null

  def self.allocate(size : Int32) : Nil
    @@last = Bytes.new(size).to_unsafe
  end
end

IMMIX = {{ GC.has_constant?(:Immix) }}

# Seconds until a child counts as hanging. (Under stress, some took 170 s in a FreeBSD VM
# with 4 CPUs and four such tests at once.)
CHILD_TIME = {{ flag?(:linux) ? "30_u32".id : "240_u32".id }}

lib LibForkTest
  fun alarm(seconds : UInt32) : UInt32
  fun pthread_attr_init(attr : LibC::PthreadAttrT*) : Int32
  fun pthread_attr_setstack(attr : LibC::PthreadAttrT*, stack : Void*, size : LibC::SizeT) : Int32
  fun waitpid(pid : Int32, status : Int32*, options : Int32) : Int32
end

class Node
  getter value : Int32
  getter next : Node?

  def initialize(@value, @next)
  end
end

class Counted
  @@finalized = Atomic(Int32).new(0)

  def self.finalized : Int32
    @@finalized.get
  end

  def finalize
    @@finalized.add(1)
  end
end

class Blocking
  @@entered = Atomic(Int32).new(0)

  def self.entered? : Bool
    @@entered.get != 0
  end

  def finalize
    @@entered.set(1)
    Test.spin_until_stopped
  end
end

# The first one that the thread of interest finalizes forks there.
class Forking
  @[ThreadLocal]
  class_property? armed = false
  class_property pid : LibC::PidT = -1

  def finalize
    return unless Forking.armed?
    Forking.armed = false
    Forking.pid = LibC.fork
    LibForkTest.alarm(CHILD_TIME) if Forking.pid == 0
  end
end

module Test
  LENGTH = 100_000 # more than 1 MB, so that several markers work

  @@stop = Atomic(Int32).new(0)
  @@reached = Atomic(Int32).new(0) # by the thread started last
  @@live : Node? = nil
  # Objects that the threads of `resizing_threads` allocate in front of.
  @@behind = [] of Void*
  @@resized = StaticArray(Void*, 4).new(Pointer(Void).null)
  # The fibers of `running_fibers`: the main fiber and an execution context's.
  HOLDERS = {{ Fiber.has_constant?(:ExecutionContext) ? 2 : 1 }}
  # The inverted (hidden) address of the condition variable of `finalizers`.
  @@condition = 0_u64
  # Addresses of variables that hold the only reference to a `Node`.
  @@slots = StaticArray(UInt64, 2).new(0_u64)

  def self.spin_until(&) : Nil
    until yield
      Intrinsics.pause
    end
  end

  def self.spin_until_stopped : Nil
    spin_until { @@stop.get == 1 }
  end

  def self.list(length : Int32) : Node?
    node = nil
    length.times { |i| node = Node.new(i, node) }
    node
  end

  def self.live_intact? : Bool
    intact?(@@live, LENGTH)
  end

  def self.intact?(node : Node?, length : Int32) : Bool
    length.times do |i|
      return false unless node && node.value == length - 1 - i
      node = node.next
    end
    node.nil?
  end

  # Small, medium and large objects, frees and moves.
  def self.churn(rounds : Int32) : Nil
    rounds.times do |i|
      list(20)
      array = [] of Int32
      40.times { |j| array << j }
      Bytes.new(300 + i % 1000)
      buffer = GC.malloc(48)
      Bytes.new(20_000) if i % 16 == 0
      GC.free(buffer)
    end
  end

  # Returns 0, or a code for the first check that failed.
  def self.child_work(grandchild : Bool) : Int32
    churn(100)
    return 10 unless live_intact?
    GC.collect
    return 11 unless live_intact?
    {% if GC.has_constant?(:Immix) %}
      return 12 if GC.prof_stats.markers_m1 == 0 && GC::Immix::Markers.count > 1
    {% end %}

    if grandchild
      # the first threads get the stacks and TLS of lost ones
      threads = Array.new(2) { Thread.new { churn(100); GC.collect } }
      churn(100)
      GC.collect
      threads.each &.join
      return 13 unless wait(fork_child { child_work(false) }) == 0
    end

    100.times { Counted.new }
    churn(10)
    GC.collect
    return 14 if Counted.finalized == 0
    live_intact? ? 0 : 15
  end

  def self.fork_child(& : -> Int32) : Int32
    pid = LibC.fork
    if pid == 0
      LibForkTest.alarm(CHILD_TIME)
      LibC._exit(yield)
    end
    pid
  end

  # The child's exit code, or its signal + 1000.
  def self.wait(pid : Int32) : Int32
    status = 0
    return -1 unless LibForkTest.waitpid(pid, pointerof(status), 0) == pid
    status & 0x7f == 0 ? status >> 8 : 1000 + (status & 0x7f)
  end

  # Collects the children's results of up to *count* rounds. Stops at a failure
  # (hanging children take long) and after 4 seconds (with `GC_STRESS`).
  def self.rounds(count : Int32, statuses = [] of Int32, & : Array(Int32) ->) : Array(Int32)
    start = Time.instant
    count.times do
      yield statuses
      break if statuses.any?(&.!=(0)) || Time.instant - start > 4.seconds
    end
    statuses
  end

  # Other threads allocate, collect and switch fibers while this one forks.
  def self.busy_threads : Array(Int32)
    @@stop.set(0)
    threads = Array.new(3) do |i|
      Thread.new do
        while @@stop.get == 0
          churn(100)
          GC.collect if i == 0
        end
      end
    end
    fibers = 0
    done = Atomic(Int32).new(0)
    {% if Fiber.has_constant?(:ExecutionContext) %}
      context = Fiber::ExecutionContext::Parallel.new("fibers", 2)
      fibers = 4
      fibers.times do
        context.spawn do
          while @@stop.get == 0
            Fiber.yield
          end
          done.add(1)
        end
      end
    {% end %}

    statuses = rounds(4) do |statuses|
      children = Array.new(3) { |i| fork_child { child_work(grandchild: i == 0) } }
      # few forks (5%) hit a fiber switch, which would block these collections
      15.times { children << fork_child { GC.collect; 0 } }
      children.each { |pid| statuses << wait(pid) }
    end
    @@stop.set(1)
    threads.each &.join
    spin_until { done.get == fibers }
    statuses
  end

  # Allocates, resizes (in place and moving) and frees an object that a class
  # variable refers to. This ends where it started and never needs the GC's
  # lock, so a fork can cut it off anywhere.
  def self.resize(slot : Int32) : Nil
    @@resized[slot] = GC.malloc(16)
    @@resized[slot] = GC.realloc(@@resized[slot], 48)
    @@resized[slot] = GC.realloc(@@resized[slot], 96)
    blocker = GC.malloc(16)
    @@resized[slot] = GC.realloc(@@resized[slot], 128)
    GC.free(@@resized[slot])
    GC.free(blocker)
    GC.free(GC.malloc(96)) # the old copy, which now ends at the cursor
  end

  # Whether no other object starts inside the one at *address*, if there is one.
  def self.separate?(address : Void*) : Bool
    base = LibGC.base(address)
    base.null? || (0_u64...LibGC.size(address)).step(16).all? { |offset| LibGC.base(base + offset) == base }
  end

  # A child mustn't find an object whose end wasn't recorded yet: it would
  # reach into the next one. (Up to 1% of the forks are at the right moment.)
  # `@@resized` also refers to freed objects: anything can be in their place,
  # also what the GC keeps for later, but nothing that reaches into the next object.
  def self.resizing_threads : Array(Int32)
    @@stop.set(0)
    @@behind = Array.new(5_000) { GC.malloc(240); GC.malloc(16) }
    GC.collect # leaves holes of 240 bytes
    statuses = Array(Int32).new(500)
    ready = Atomic(Int32).new(0)
    threads = Array.new(@@resized.size) do |i|
      Thread.new do
        ready.add(1)
        spin_until { ready.get == @@resized.size }
        while @@stop.get == 0
          resize(i)
        end
      end
    end
    spin_until { @@resized.none?(&.null?) }
    rounds(500, statuses) do
      statuses << wait(fork_child { @@resized.all? { |object| separate?(object) } ? 0 : 1 })
    end
    @@stop.set(1)
    threads.each &.join
    statuses
  end

  # Keeps the only reference to a node in a variable of the calling fiber.
  @[NoInline]
  def self.hold_node(slot : Int32) : Nil
    node = Node.new(4242 + slot, nil)
    @@slots[slot] = pointerof(node).address
    spin_until_stopped
    raise "lost node" unless node.value == 4242 + slot
  end

  def self.node_kept?(slot : Int32) : Bool
    churn(100)
    GC.collect
    churn(100)
    Pointer(Node).new(@@slots[slot]).value.value == 4242 + slot
  end

  # The child can still reach what the fibers that were running have on their
  # stacks. Forks on a thread that the stdlib doesn't know.
  def self.running_fibers : Int32
    @@stop.set(0)
    {% if Fiber.has_constant?(:ExecutionContext) %}
      holder = Fiber::ExecutionContext::Isolated.new("holder") { hold_node(1) }
    {% end %}
    thread = uninitialized LibC::PthreadT
    LibC.pthread_create(pointerof(thread), nil, ->(_data : Void*) {
      Test.spin_until { @@slots.count(&.!=(0)) == HOLDERS }
      pid = Test.fork_child do
        next 20 unless Test.node_kept?(0)
        next 21 unless @@slots[1] == 0 || Test.node_kept?(1)
        0
      end
      status = Test.wait(pid)
      @@stop.set(1)
      Pointer(Void).new(status.to_u64!)
    }, nil)
    hold_node(0)
    LibC.pthread_join(thread, out status)
    {% if Fiber.has_constant?(:ExecutionContext) %} holder.wait {% end %}
    status.address.to_i32!
  end

  # The native stacks of lost threads belong to the C library, which may unmap
  # them, also those with a suspended fiber (here a scheduler thread's own
  # loop). This makes the page with the saved stack pointer inaccessible, before
  # there is enough live data to start marker threads: they could get the stack.
  def self.unmapped_stacks : Int32
    status = 0
    {% if Fiber.has_constant?(:ExecutionContext) %}
      @@stop.set(0)
      running = Atomic(Int32).new(0)
      context = Fiber::ExecutionContext::Parallel.new("many", 3)
      3.times do
        context.spawn do
          running.add(1)
          spin_until_stopped
          running.sub(1)
        end
      end
      spin_until { running.get == 3 }
      pages = [] of UInt64
      Thread.unsafe_each do |thread|
        next unless fiber = thread.main_fiber? # (none yet if it is just starting)
        page = fiber.@context.stack_top.address & ~4095_u64
        # (the C library still uses the thread's descriptor, which musl has on
        # the same page)
        pages << page if !fiber.running? && page + 4096 <= thread.@system_handle.unsafe_as(UInt64)
      end
      pid = fork_child do
        {% if flag?(:x86_64) && !flag?(:musl) %} next 30 if pages.size < 3 {% end %}
        pages.each { |page| LibC.mprotect(Pointer(Void).new(page), 4096, LibC::PROT_NONE) }
        GC.collect
        0
      end
      status = wait(pid)
      @@stop.set(1)
      spin_until { running.get == 0 }
    {% end %}
    status
  end

  # The parent had too little live memory for marker threads. The child is the
  # first to start them, for a heap that grows a lot.
  def self.small_heap : Array(Int32)
    kept = list(1000)
    Array.new(5) do
      wait(fork_child do
        grown = list(400_000)
        3.times { GC.collect }
        {% if GC.has_constant?(:Immix) %}
          next 50 if GC.prof_stats.markers_m1 == 0 && GC::Immix::Markers.count > 1
        {% end %}
        next 51 unless intact?(grown, 400_000)
        intact?(kept, 1000) ? 0 : 52
      end)
    end
  end

  # A thread of the child gets the stack, and so the collector's state, of a
  # lost thread. (Both have one of ours, not one of the C library's.)
  def self.reused_stack : Int32
    @@stop.set(0)
    size = 1 << 20
    stack = LibC.mmap(nil, size, LibC::PROT_READ | LibC::PROT_WRITE, LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0)
    lost = start_on(stack, size) do
      Test.churn(10)
      @@reached.set(1)
      Test.spin_until_stopped
    end
    spin_until { @@reached.get == 1 }
    pid = fork_child do
      thread = start_on(stack, size) do
        Test.churn(10)
        @@reached.set(2)
        Test.spin_until_stopped
      end
      spin_until { @@reached.get == 2 }
      GC.collect
      churn(10)
      GC.collect
      @@stop.set(1)
      LibC.pthread_join(thread, nil)
      live_intact? ? 0 : 40
    end
    status = wait(pid)
    @@stop.set(1)
    LibC.pthread_join(lost, nil)
    status
  end

  private def self.start_on(stack : Void*, size : Int32, &block : ->) : LibC::PthreadT
    raise "closure" if block.closure?
    attr = uninitialized LibC::PthreadAttrT
    LibForkTest.pthread_attr_init(pointerof(attr))
    LibForkTest.pthread_attr_setstack(pointerof(attr), stack, size)
    thread = uninitialized LibC::PthreadT
    raise "pthread_create" unless 0 == LibC.pthread_create(pointerof(thread), pointerof(attr), ->(proc : Void*) {
                                    Proc(Nil).new(proc, Pointer(Void).null).call
                                    Pointer(Void).null
                                  }, block.pointer)
    thread
  end

  # A finalizer that another thread was running doesn't block the child's, and
  # neither do objects from before the fork: here a condition variable that only
  # a lost thread knows, and waits on.
  def self.finalizers : Int32
    @@stop.set(0)
    waiter = Thread.new do
      mutex = Thread::Mutex.new
      condition = Thread::ConditionVariable.new
      @@condition = ~condition.object_id
      mutex.synchronize { condition.wait(mutex) }
      @@reached.set(3)
    end
    spin_until { @@condition != 0 }
    runner = Thread.new do
      until Blocking.entered?
        100.times { Blocking.new }
        GC.collect
      end
    end
    spin_until { Blocking.entered? }
    status = wait(fork_child { child_work(grandchild: false) })
    @@stop.set(1)
    runner.join
    condition = Pointer(Void).new(~@@condition).as(Thread::ConditionVariable)
    spin_until { condition.signal; @@reached.get == 3 }
    waiter.join
    status
  end

  # A finalizer forks while others are queued: the child returns from it.
  def self.forking_finalizer(in_allocation : Bool) : Int32
    Forking.pid = -1
    10.times do
      GC.disable
      Thread.new { 100.times { Forking.new } }.join
      GC.enable
      {% if GC.has_constant?(:Immix) %}
        GC::Immix::Heap.collect_explicitly if in_allocation # only queues them
      {% end %}
      Forking.armed = true
      in_allocation ? Churn.allocate(20_000) : GC.collect
      Forking.armed = false
      case pid = Forking.pid
      when -1 then next # another thread ran them all
      when  0 then LibC._exit(child_work(grandchild: false))
      else         return wait(pid)
      end
    end
    50
  end

  # The forking thread itself holds the GC's lock.
  def self.stopped_world : Int32
    GC.stop_world
    pid = fork_child do
      GC.start_world
      child_work(grandchild: true)
    end
    GC.start_world
    wait(pid)
  end

  def self.report(label : String, statuses : Enumerable(Int32)) : Nil
    failed = statuses.reject(0)
    puts "#{label}: #{failed.empty? ? "ok" : "#{failed.size} of #{statuses.size} children failed: #{failed.tally}"}"
  end

  def self.run : Nil
    LibForkTest.alarm(CHILD_TIME * 5)
    # a fiber of the stdlib would wait for the children
    LibC.signal(LibC::SIGCHLD, LibC::SIG_DFL)
    # children crash or hang in most of this with Boehm
    report "unmapped stacks", {IMMIX ? unmapped_stacks : 0}
    report "small heap", IMMIX ? small_heap : [0]
    @@live = list(LENGTH)
    GC.collect # the next collection sees how much is live
    report "stopped world", {IMMIX ? stopped_world : 0}
    report "busy threads", IMMIX ? busy_threads : [0]
    report "resizing threads", IMMIX ? resizing_threads : [0]
    report "running fibers", {IMMIX ? running_fibers : 0}
    report "reused stack", {IMMIX ? reused_stack : 0}
    report "finalizers", {IMMIX ? finalizers : 0}
    report "forking finalizer", IMMIX ? [forking_finalizer(false), forking_finalizer(true)] : [0]
  end
end

Test.run
