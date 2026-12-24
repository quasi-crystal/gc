# Finalizers of objects in cycles: ordering them must not visit the live objects
# they reference, every kind of object can be part of the cycle, and without the
# memory for it they wait for a later collection.

require "c/sys/resource"

lib LibC
  fun setrlimit(resource : Int, rlim : Rlimit*) : Int
end

IMMIX = {{ GC.has_constant?(:Immix) }}

# Boehm never finalizes cycles (and warns about them), so it only prints.
def check(name : String, condition : Bool) : Nil
  raise "#{name} failed" if IMMIX && !condition
  puts "#{name}: ok"
end

class Node
  property left : Node?
  property right : Node?

  def initialize(@left = nil, @right = nil)
  end

  def self.tree(depth : Int32) : Node
    depth == 0 ? new : new(tree(depth - 1), tree(depth - 1))
  end
end

# Finalizable, but without pointers.
class Leaf
  def initialize(@id : Int32)
  end

  def finalize
    Events.add(@id)
  end
end

class Resource
  property peer : Resource?
  property node : Node?
  property leaf : Leaf?
  property items : Array(Resource | Node | Nil)?

  def initialize(@id : Int32)
  end

  def finalize
    Events.add(@id)
  end
end

# When each id was finalized (0: not yet).
module Events
  TIMES = StaticArray(Int32, 1024).new(0)
  @@clock = 0

  def self.add(id : Int32) : Nil
    raise "finalized twice" if TIMES[id] != 0
    TIMES.to_unsafe[id] = @@clock += 1
  end

  def self.time(id : Int32) : Int32
    TIMES[id]
  end

  def self.count(ids : Range(Int32, Int32)) : Int32
    ids.count { |id| time(id) != 0 }
  end
end

# Runs the block on a stack that is gone afterwards, so nothing it makes stays
# reachable by accident.
def in_thread(&block : ->) : Nil
  Thread.new { block.call; nil }.join if IMMIX
end

def collect(times : Int32) : Nil
  times.times { GC.collect }
end

def visits : UInt64
  {% if GC.has_constant?(:Immix) %}
    GC::Immix::Heap.stats.cycle_visits
  {% else %}
    0_u64
  {% end %}
end

LIVE = Node.tree(14) # 32767 nodes

before = visits
in_thread do
  20.times do |i|
    a = Resource.new(i)
    a.peer = a
    a.node = LIVE
  end
end
collect 2
check "cycles referencing live objects finalized", Events.count(0..19) >= 15
check "live objects not visited", (1..1000).includes?(visits - before)

# a -> array -> b -> dead nodes, and b -> a. The arrays are small, large and
# huge objects. Both reference the leaf, which must outlive the whole cycle.
in_thread do
  30.times do |i|
    a = Resource.new(100 + i)
    b = Resource.new(200 + i)
    a.leaf = b.leaf = Leaf.new(300 + i)
    b.node = Node.tree(3)
    b.peer = a
    items = Array(Resource | Node | Nil).new({10, 5_000, 400_000}[i % 3], nil)
    items[-1] = b
    items[1] = LIVE
    a.items = items
  end
end
collect 6
finalized = (0...30).select { |i| Events.time(300 + i) != 0 }
check "leaves of cycles finalized", finalized.size >= 15
check "leaves finalized last", finalized.all? { |i|
  Events.time(300 + i) > Events.time(100 + i) > 0 && Events.time(300 + i) > Events.time(200 + i) > 0
}

# No memory outside the heap: the collection marks a dead graph it can't record,
# finalizes what no other object needs, and leaves the cycles for later. (There
# are several of each, as a stale word may keep one alive.)
GC.disable # until the memory is limited: other threads may collect too
in_thread do
  nodes = Node.tree(15)
  16.times do |i|
    a = Resource.new(400 + i)
    a.peer = a
    a.node = nodes
    b = Resource.new(500 + i)
    b.node = nodes
  end
end
# (macOS doesn't enforce this limit.)
{% if GC.has_constant?(:Immix) && !flag?(:darwin) %}
  LibC.getrlimit(LibGCImmix::RLIMIT_AS, out limit)
  tight = limit
  # some room for the main thread's stack to grow
  tight.rlim_cur = LibC::RlimT.new(GC::Immix::OS.mapped_bytes + (256 << 10))
  LibC.setrlimit(LibGCImmix::RLIMIT_AS, pointerof(tight))
  GC.enable
  GC.collect
  # (a second collection, due to GC_STRESS, may have the memory)
  waiting = Events.count(400..415) == 0 || !ENV["GC_STRESS"]?.in?(nil, "0")
  waiting &&= Events.count(500..515) >= 8
  LibC.setrlimit(LibGCImmix::RLIMIT_AS, pointerof(limit))
  check "cycles wait for memory", waiting
{% else %}
  GC.enable
  puts "cycles wait for memory: ok"
{% end %}
collect 2
check "cycles finalized with memory", Events.count(400..415) >= 8
