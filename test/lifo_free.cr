# `GC.free` of the most recent allocations (this GC's lock-free fast path):
# objects freed in reverse allocation order give their memory back to the next
# allocation at once. Address checks only run on this GC (Boehm reuses
# differently); the output is the same on both.

require "weak_ref"

IMMIX = {{ GC.has_constant?(:Immix) }}

class Node
  property next : Node?
  property value : Int64

  def initialize(@next, @value)
  end
end

def check(label : String, ok : Bool) : Nil
  puts "#{label}: #{ok ? "ok" : "wrong"}"
end

# The address checks need no collection between a free and the reallocation: it
# forgets the current holes and the free lists, and `GC_STRESS` or another
# thread would collect at any slow path.
def disable_collections : Nil
  GC.disable
  # A collection another thread has already started still finishes after
  # `disable`: `collect` waits for it, and does nothing else while disabled.
  GC.collect
end

disable_collections

a = GC.malloc(48).as(UInt64*)
6.times { |i| a[i] = 0xdeadbeef_u64 }
GC.free(a.as(Void*))
b = GC.malloc(48).as(UInt64*)
check("reused", !IMMIX || b == a)
check("cleared", (0...6).all? { |i| b[i] == 0 })

a = GC.malloc_atomic(32).as(UInt64*)
4.times { |i| a[i] = 0x1234_u64 }
GC.free(a.as(Void*))
{% if GC.has_constant?(:Immix) %}
  b = GC.malloc_atomic_zeroed(32).as(UInt64*)
{% else %}
  b = GC.malloc_atomic(32).as(UInt64*)
  b.clear(4)
{% end %}
check("atomic reused", !IMMIX || b == a)
check("atomic cleared", (0...4).all? { |i| b[i] == 0 })

# A chain freed in reverse order is reused entirely.
first = GC.malloc(64)
ptrs = StaticArray(Void*, 16).new { GC.malloc(64) }
ptrs.reverse_each { |ptr| GC.free(ptr) }
again = StaticArray(Void*, 16).new { GC.malloc(64) }
check("chain reused", !IMMIX || again == ptrs)
check("chain cleared", again.all? { |ptr| (0...8).all? { |i| ptr.as(UInt64*)[i] == 0 } })

# A free that isn't the last allocation doesn't move the cursor.
x = GC.malloc(32)
y = GC.malloc(32)
GC.free(x)
z = GC.malloc(32)
check("not last", !IMMIX || (z != x && z != y))

# An object with a finalizer or a weak link keeps its memory until the tables
# forget it.
class Finalized
  @data = 0_i64

  def finalize
  end
end

f = Finalized.new
GC.add_finalizer(f)
fp = f.as(Void*)
GC.free(fp)
check("finalizer kept", !IMMIX || GC.malloc(sizeof(Finalized)) != fp)

w = WeakRef.new(Node.new(nil, 1))
wp = w.as(Void*)
GC.free(wp)
check("weak link kept", !IMMIX || GC.malloc(instance_sizeof(WeakRef(Node))) != wp)

GC.enable

# Live data survives churn of allocations freed in reverse order, with
# collections in between, on several threads.
def churn(seed : Int64) : Int64
  kept = nil.as(Node?)
  sum = 0_i64
  2000.times do |round|
    tmp = StaticArray(Node, 8).new { |i| Node.new(kept, seed &+ i) }
    buffer = GC.malloc_atomic(24 + round % 64).as(UInt8*)
    buffer[0] = 7_u8
    sum &+= buffer[0]
    GC.free(buffer.as(Void*))
    tmp.reverse_each { |node| GC.free(node.as(Void*)) }
    kept = Node.new(kept, round.to_i64 &+ seed) if round % 5 == 0
    GC.collect if round % 500 == 0
  end
  while node = kept
    sum &+= node.value
    kept = node.next
  end
  sum
end

expected = churn(0_i64)
puts "churn: #{expected}"
channel = Channel(Int64).new
4.times { |t| spawn { channel.send(churn(t.to_i64 * 1000) - t.to_i64 * 1000 * 400) } }
check("threads", (0...4).all? { channel.receive == expected })

# Objects freed out of order go to free lists, which the allocator drains
# before taking more memory.
disable_collections
olds = Array(Void*).new(20_000) { GC.malloc(32) }
freed = Set(Void*).new
olds.each_with_index do |ptr, i|
  next if i.odd?
  ptr.as(UInt64*).value = 0xdead_u64
  freed << ptr
  GC.free(ptr)
end
news = Array(Void*).new(20_000) { GC.malloc(32) }
reused = news.count { |ptr| freed.includes?(ptr) }
check("free lists reused", !IMMIX || reused > 9_900)
check("free lists cleared", news.all? { |ptr| ptr.as(UInt64*).value == 0 })
GC.enable
