# Huge objects (2 MiB+): allocation, growth by realloc (in place and moving),
# explicit free, interior pointers, collections while live, finalizers and weak
# references. Conservative GCs may retain a few objects, so reclamation checks
# use thresholds.

require "weak_ref"

class Big
  @@finalized = 0
  class_getter finalized

  getter id : Int32
  @data : StaticArray(UInt64, 393_216)

  def initialize(@id)
    @data = uninitialized StaticArray(UInt64, 393_216)
    @data[0] = id.to_u64
    @data[-1] = id.to_u64 &* 3
  end

  def check : Bool
    @data[0] == @id.to_u64 && @data[-1] == @id.to_u64 &* 3
  end

  def finalize
    @@finalized += 1
  end
end

# Atomic and pointerful huge allocations survive collections.
bytes = Bytes.new(5_000_000) { |i| (i % 251).to_u8 }
strings = Array(String).new(600_000) { |i| i.to_s }
3.times { GC.collect }
puts bytes.each_with_index.all? { |b, i| b == (i % 251).to_u8 }
puts strings.each_with_index.all? { |s, i| s == i.to_s }

# Pointerful buffers grown side by side (they move), with collections while
# they grow: referents stay alive and the prefix is kept.
lists = Array.new(3) { [] of String }
nums = Array.new(3) { [] of Int64 }
1_500_000.times do |i|
  lists.each_with_index { |l, k| l << (i &* 3 &+ k).to_s if i < 400_000 }
  nums.each_with_index { |l, k| l << (i &* 3 &+ k).to_i64 }
  GC.collect if i % 300_000 == 0
end
GC.collect
puts lists.each_with_index.all? { |l, k| l.each_with_index.all? { |s, i| s == (i &* 3 &+ k).to_s } }
puts nums.each_with_index.all? { |l, k| l.each_with_index.all? { |v, i| v == i &* 3 &+ k } }

# Only an interior pointer keeps a huge buffer alive.
def interior : Pointer(UInt8)
  buf = Pointer(UInt8).malloc(9_000_000)
  9_000_000.times { |i| buf[i] = (i % 241).to_u8 }
  buf + 7_000_001
end

ptr = interior
3.times do
  GC.collect
  # garbage of the same size, which must not reuse the buffer
  Pointer(UInt8).malloc(9_000_000)[0] = 1_u8
end
base = ptr - 7_000_001
puts (0...9_000_000).step(4_099).all? { |i| base[i] == (i % 241).to_u8 }

# realloc keeps the contents, growing and shrinking.
p = Pointer(UInt64).malloc(300_000)
300_000.times { |i| p[i] = i.to_u64 }
p = p.realloc(2_000_000)
puts (0...300_000).all? { |i| p[i] == i.to_u64 }
1_700_000.times { |i| p[300_000 + i] = i.to_u64 }
p = p.realloc(5_000_000)
puts (0...300_000).all? { |i| p[i] == i.to_u64 } && (0...1_700_000).all? { |i| p[300_000 + i] == i.to_u64 }
p = p.realloc(1_000)
puts (0...1_000).all? { |i| p[i] == i.to_u64 }

10.times do |round|
  q = Pointer(UInt8).malloc(4_000_000 + round * 1_000_000)
  q[0] = 1_u8
  GC.free(q.as(Void*))
end
fresh = Pointer(UInt64).malloc(1_000_000)
puts (0...1_000_000).all? { |i| fresh[i] == 0 }

def make_bigs(n)
  n.times { |i| Big.new(i) }
end

def make_weak(n)
  Array.new(n) { |i| WeakRef.new(Big.new(i)) }
end

keep = Array.new(4) { |i| Big.new(100 + i) }
make_bigs(20)
refs = make_weak(10)
4.times { GC.collect }
puts "kept alive: #{keep.all?(&.check)}"
puts "finalized most: #{Big.finalized >= 24}"
puts "finalized nothing reachable: #{Big.finalized <= 30}"
puts "weak refs cleared: #{refs.count { |r| r.value.nil? } >= 8}"
strong = Big.new(42)
ref = WeakRef.new(strong)
GC.collect
puts "weak ref to live object kept: #{ref.value.same?(strong) && strong.check}"

slots = Array(Bytes?).new(16, nil)
r = Random.new(7)
sum = 0_i64
300.times do |i|
  b = Bytes.new(r.rand(2_000_000..12_000_000))
  b[0] = i.to_u8!
  b[-1] = i.to_u8!
  sum += slots[r.rand(16)].try { |s| s[0].to_i64 + s[-1] } || 0
  slots[r.rand(16)] = b
end
puts sum
