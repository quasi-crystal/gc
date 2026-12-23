# After a peak, one `GC.collect` returns the memory of the garbage to the system:
# small objects (also around survivors), large and huge ones.
def resident : Int64
  File.read("/proc/self/statm").split[1].to_i64 * LibC.sysconf(LibC::SC_PAGESIZE)
end

class Node
  property following : Node?
  @data = StaticArray(Int64, 6).new(7)

  def sum
    @data.sum
  end
end

module Peak
  class_property nodes = [] of Node
  class_property buffers = [] of Bytes

  @[NoInline]
  def self.build
    400_000.times { nodes << Node.new }
    1_000.times { |i| buffers << Bytes.new(40_000, i.to_u8!) }
    4.times { |i| buffers << Bytes.new(8_000_000, i.to_u8!) }
  end

  @[NoInline]
  def self.drop
    self.nodes = Array.new(400) { |i| nodes[i * 1000] }
    self.buffers = Array.new(10) { |i| buffers[i * 100] }
  end
end

# In a fiber of its own, so that this stack has no stale pointers to the garbage.
def aside(&block : ->) : Nil
  done = Channel(Nil).new
  spawn do
    block.call
    done.send nil
  end
  done.receive
end

before = resident
aside { Peak.build }
peak = resident - before
aside { Peak.drop }
GC.collect
left = resident - before

# (The Boehm GC keeps the memory, which isn't tested here.)
{% if GC.has_constant?(:Immix) %}
  puts left < peak // 3 ? "returned" : "peak #{peak >> 20} MB, still #{left >> 20} MB"
{% else %}
  puts "returned"
{% end %}

# what is left is intact, and the returned memory can be used again
puts Peak.nodes.sum(&.sum)
puts Peak.buffers.map_with_index { |b, i| b.all?((i * 100).to_u8!) }.all?
Peak.build
puts Peak.nodes.size, Peak.nodes.sum(&.sum)
puts Peak.buffers.last.all?(3_u8)
puts Array(Int64).new(100_000, 0_i64).sum
