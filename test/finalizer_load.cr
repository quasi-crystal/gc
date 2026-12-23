# Many finalizers: an allocation runs a bounded number of them, the oldest
# first, whoever makes objects that need them pays, GC.collect ends even if
# finalizers make more, and several threads run them, but none within another
# and none before that of an object which refers to it.

IMMIX = {{ GC.has_constant?(:Immix) }}

def check(name : String, condition : Bool, detail = nil) : Nil
  puts "#{name}: #{condition || !IMMIX ? "ok" : "wrong (#{detail})"}"
end

# False if it gave up after 10 seconds.
def spin_until(& : -> Bool) : Bool
  start = Time.instant
  until yield
    return false if Time.instant - start > 10.seconds
    LibC.sched_yield
  end
  true
end

# Allocates pointer-free memory that escapes: a compiler with escape analysis may
# put other buffers on the stack or in an arena, and then no finalizers run.
module Churn
  @@last = Pointer(UInt8).null

  def self.allocate(size : Int32) : Nil
    @@last = Bytes.new(size).to_unsafe
  end
end

# Queues the finalizers of all garbage without running any.
def queue_finalizers : Nil
  {% if GC.has_constant?(:Immix) %}
    GC::Immix::Heap.collect_explicitly
  {% end %}
end

def queued : UInt64
  {% if GC.has_constant?(:Immix) %}
    GC::Immix::Finalization.pending_count
  {% else %}
    0_u64
  {% end %}
end

class Counted
  RUNS = StaticArray(Atomic(Int32), 3).new { Atomic(Int32).new(0) }

  def self.runs(batch : Int32) : Int32
    (RUNS.to_unsafe + batch).value.get
  end

  # Finalizers the current thread ran: the runtime's own threads run some too.
  @[ThreadLocal]
  class_property by_thread = 0

  def initialize(@batch : Int32)
  end

  def finalize
    Counted.by_thread += 1
    (RUNS.to_unsafe + @batch).value.add(1)
  end
end

COUNT = 20_000

def make(batch : Int32) : Nil
  Thread.new { COUNT.times { Counted.new(batch) }; nil }.join
end

# With GC_STRESS, some run while the objects are made; what is left is checked.
def bounded_allocations : Nil
  make(0)
  queue_finalizers
  make(1) if queued == 0 # (all ran already)
  queue_finalizers
  waiting = queued
  Counted.by_thread = 0
  Churn.allocate(100_000)
  ran = Counted.by_thread
  check "one allocation runs a bounded number", ran <= 256, "#{ran} of #{waiting}"

  # each new object runs more finalizers than it needs itself
  kept = Array.new(COUNT) { Counted.new(2) }
  check "who makes them runs them", queued < 100, queued
  check "live objects not finalized", Counted.runs(2) == 0 && kept.size == COUNT
end

class First
  @@order = Atomic(Int32).new(0)
  class_property last_of_old = 0
  class_property first_of_new = Int32::MAX

  def initialize(@old : Bool)
  end

  def finalize
    now = @@order.add(1) + 1
    if @old
      First.last_of_old = now
    elsif First.first_of_new == Int32::MAX
      First.first_of_new = now
    end
  end
end

def oldest_first : Nil
  GC.disable # so that no allocation collects
  Thread.new { 100.times { First.new(true) }; nil }.join
  GC.enable
  queue_finalizers
  GC.disable
  # few enough not to run all the old ones
  Thread.new { 10.times { First.new(false) }; nil }.join
  GC.enable
  queue_finalizers
  2.times { GC.collect }
  check "oldest first", First.first_of_new > First.last_of_old, "#{First.first_of_new}, #{First.last_of_old}"
end

# Makes the garbage of the block without starting any finalizer.
def make_garbage(&block : ->) : Nil
  GC.disable
  Thread.new { block.call; nil }.join
  GC.enable
end

# Threads that wait for each other: creating one may run finalizers already.
class Team
  @go = Atomic(Int32).new(0)
  @threads = [] of Thread

  def initialize(count : Int32, &block : ->)
    count.times do
      @threads << Thread.new do
        spin_until { @go.get == 1 }
        block.call
        nil
      end
    end
  end

  def go : Nil
    @go.set(1)
  end

  def join : Nil
    @threads.each &.join
  end
end

# Each finalizer makes and queues others.
class Again
  @@runs = Atomic(Int32).new(0)
  # Set while the current thread is in the `GC.collect` to check.
  @[ThreadLocal]
  class_property? checking = false
  @[ThreadLocal]
  class_property late = 0

  def initialize(@made_meanwhile : Bool)
  end

  def finalize
    Again.late += 1 if Again.checking? && @made_meanwhile
    return if @@runs.add(1) >= 200
    Again.make
    GC.collect
  end

  @[NoInline]
  def self.make : Nil
    8.times { Again.new(Again.checking?) }
    Churn.allocate(64)
  end
end

def bounded_collect : Nil
  make_garbage { 8.times { Again.new(false) } }
  Again.checking = true
  GC.collect
  Again.checking = false
  check "GC.collect ends", Again.late == 0, Again.late
end

class Slow
  @@started = Atomic(Int32).new(0)
  @@finished = Atomic(Int32).new(0)

  def self.finished? : Bool
    @@started.get > 0 && @@finished.get == @@started.get
  end

  def finalize
    @@started.add(1)
    20.times { LibC.sched_yield }
    @@finished.add(1)
  end
end

# When GC.collect returns, the finalizers it found have finished, even if other
# threads are looking for some to run.
def complete_collect : Nil
  incomplete = 0
  20.times do
    make_garbage { 50.times { Slow.new } }
    go = Atomic(Int32).new(0)
    stop = Atomic(Int32).new(0)
    helper = Thread.new do
      go.set(1)
      allocated = 0
      until stop.get == 1 || allocated == 100 # (more could cause a collection)
        next if queued == 0
        Churn.allocate(9000)
        allocated += 1
      end
    end
    spin_until { go.get == 1 }
    GC.collect
    incomplete += 1 unless Slow.finished?
    stop.set(1)
    helper.join
  end
  check "GC.collect waits for what it found", incomplete == 0 || !ENV["GC_STRESS"]?.in?(nil, "0"), incomplete
end

class Raising
  @@runs = Atomic(Int32).new(0)
  # Set while the current thread rescues them: other threads, also the runtime's
  # own, run some too, and a stale word may keep one for later.
  @[ThreadLocal]
  class_property? expected = false

  def self.runs : Int32
    @@runs.get
  end

  def finalize
    @@runs.add(1)
    raise "expected" if Raising.expected?
  end
end

# What GC.collect doesn't run because a finalizer raises is left for others.
def rest_after_exception : Nil
  make_garbage { 20.times { Raising.new } }
  Raising.expected = true
  30.times do |i|
    i == 0 ? GC.collect : Churn.allocate(20_000)
  rescue ex
    raise ex unless ex.message == "expected"
  end
  Raising.expected = false
  check "others run after one raised", Raising.runs >= 15, Raising.runs
end

class Nesting
  @[ThreadLocal]
  @@inside = false
  @@nested = Atomic(Int32).new(0)
  @@active = Atomic(Int32).new(0)
  @@met = Atomic(Int32).new(0) # 1: two were active at once, -1: gave up

  def self.nested : Int32
    @@nested.get
  end

  def self.met? : Bool
    @@met.get == 1
  end

  def initialize(@meet : Bool)
  end

  def finalize
    @@nested.add(1) if @@inside
    @@inside = true
    if @meet
      @@met.set(1) if @@active.add(1) > 0
      @@met.set(-1) unless spin_until { @@met.get != 0 }
    end
    Nesting.new(false)
    Churn.allocate(20_000)
    if @meet
      GC.collect
      @@active.sub(1)
    end
    @@inside = false
  end
end

def several_threads : Nil
  team = Team.new(4) { 200.times { Churn.allocate(20_000) } }
  make_garbage { 40.times { Nesting.new(true) } }
  queue_finalizers
  team.go
  team.join
  check "several threads run finalizers", Nesting.met?
  check "none within another", Nesting.nested == 0, Nesting.nested
end

class Owned
  @@runs = Atomic(Int32).new(0)
  @@early = Atomic(Int32).new(0)

  def self.counts : {Int32, Int32}
    {@@runs.get, @@early.get}
  end

  def initialize(@id : Int32)
  end

  def finalize
    @@runs.add(1)
    @@early.add(1) unless Owner::DONE[@id]
  end
end

class Owner
  DONE = StaticArray(Bool, 20).new(false)
  @@started = Atomic(Int32).new(0)
  @@resume = Atomic(Int32).new(0)

  def self.started? : Bool
    @@started.get > 0
  end

  def self.resume : Nil
    @@resume.set(1)
  end

  def initialize(@id : Int32, @owned : Owned)
  end

  # The first one waits, without using itself: its thread needs no pointer to it.
  def finalize
    id = @id
    spin_until { @@resume.get == 1 } if @@started.add(1) == 0
    DONE.to_unsafe[id] = true
  end
end

def dependents_wait : Nil
  runner = Team.new(1) { Churn.allocate(20_000) }
  make_garbage { 20.times { |i| Owner.new(i, Owned.new(i)) } }
  queue_finalizers
  runner.go
  spin_until { Owner.started? } # (nor does this thread allocate until then)
  5.times { GC.collect }
  Owner.resume
  runner.join
  5.times { GC.collect }
  runs, early = Owned.counts
  check "dependents wait for the finalizer to end", early == 0 && runs >= 10, {runs, early}
end

{% if GC.has_constant?(:Immix) %}
  bounded_allocations
  oldest_first
  complete_collect
  bounded_collect
  rest_after_exception
  several_threads
  dependents_wait
{% else %}
  {"one allocation runs a bounded number", "who makes them runs them", "live objects not finalized", "oldest first",
   "GC.collect waits for what it found", "GC.collect ends", "others run after one raised", "several threads run finalizers", "none within another",
   "dependents wait for the finalizer to end"}.each { |name| check name, true }
{% end %}
