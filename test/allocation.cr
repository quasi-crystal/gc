class Node
  property left : Node?
  property right : Node?
  property value : Int64

  def initialize(@value, @left = nil, @right = nil)
  end
end

def build(depth, value = 0_i64) : Node
  return Node.new(value) if depth == 0
  Node.new(value, build(depth - 1, value * 2), build(depth - 1, value * 2 + 1))
end

def sum(node : Node?) : Int64
  return 0_i64 unless node
  node.value + sum(node.left) + sum(node.right)
end

puts sum(build(14))

# GC.malloc must return zeroed memory, for every size class.
[1, 8, 16, 17, 100, 255, 256, 1000, 8191, 8192, 8193, 100_000, 3_000_000].each do |size|
  ptr = GC.malloc(size).as(UInt8*)
  unless Slice.new(ptr, size).all?(&.zero?)
    puts "malloc(#{size}) not zeroed"
    exit 1
  end
  ptr.clear(size)
end
puts "zeroed ok"

# Atomic allocations keep their contents.
buf = Pointer(UInt8).malloc(4096) { |i| (i % 251).to_u8 }
puts (0...4096).all? { |i| buf[i] == (i % 251).to_u8 }

# realloc growth keeps the prefix.
arr = [] of Int32
200_000.times { |i| arr << i }
puts arr.sum(0_i64)

io = IO::Memory.new
50_000.times { |i| io << i << ',' }
puts io.bytesize

# Buffers grown side by side can't grow in place, so realloc moves them;
# pointerful ones must keep their referents alive.
lists = Array.new(4) { [] of String }
nums = Array.new(4) { [] of Int64 }
100_000.times do |i|
  lists.each_with_index { |l, k| l << (i &* 4 &+ k).to_s }
  nums.each_with_index { |l, k| l << (i &* 4 &+ k).to_i64 }
  GC.collect if i % 25_000 == 0
end
GC.collect
puts lists.each_with_index.all? { |l, k| l.each_with_index.all? { |s, i| s == (i &* 4 &+ k).to_s } }
puts nums.each_with_index.all? { |l, k| l.each_with_index.all? { |v, i| v == i &* 4 &+ k } }

str = "abc" * 1_000_000
puts str.bytesize, str[-3..]
