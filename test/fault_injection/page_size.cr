# Churns small, large and huge objects, lets free memory age so that it goes
# back to the OS next to live objects, and checks all contents. Run with
# `page_size.c` to imitate bigger pages.
require "gc"

# in words
SIZES = {
  small: ->(r : Random) { r.rand(2..1000) },
  large: ->(r : Random) { r.rand(1025..40_000) },
  huge:  ->(r : Random) { r.rand((1 << 18)..(5 << 17)) },
}

class Entry
  getter size : Int32
  @data : UInt64*
  @seed : UInt64
  @fresh_ok : Bool

  # Both kinds of memory are cleared by the GC, unless it believes that a
  # discard already did.
  def initialize(@size : Int32, @seed : UInt64, pointerful : Bool)
    bytes = LibC::SizeT.new(@size) * 8
    @data = (pointerful ? GC.malloc(bytes) : GC.malloc_atomic_zeroed(bytes)).as(UInt64*)
    @fresh_ok = Slice.new(@data, @size).all?(0_u64)
    fill(0)
  end

  # Small odd values: never a heap address.
  @[AlwaysInline]
  private def value(i : Int32) : UInt64
    (@seed &+ i) << 1 | 1
  end

  private def fill(from : Int32) : Nil
    (from...@size).each { |i| @data[i] = value(i) }
  end

  def grow(size : Int32) : Nil
    @data = GC.realloc(@data.as(Void*), LibC::SizeT.new(size) * 8).as(UInt64*)
    from, @size = @size, size
    fill(from)
  end

  def ok? : Bool
    @fresh_ok && (0...@size).all? { |i| @data[i] == value(i) }
  end
end

def resident : Int64
  File.read("/proc/self/smaps_rollup").match!(/^Rss:\s+(\d+) kB/m)[1].to_i64 << 10
end

random = Random.new(7)
live = [] of Entry
counts = {small: 6000, large: 250, huge: 6}
ok = returned = true

3.times do
  counts.each do |kind, count|
    count.times do
      live << Entry.new(SIZES[kind].call(random), random.rand(1000).to_u64, random.next_bool)
    end
  end
  live.sample(live.size // 10, random).each { |e| e.grow(e.size + e.size // random.rand(1..4)) }
  ok &&= live.all?(&.ok?)
  before = resident

  live.shuffle!(random)
  live.truncate(0, live.size // 5)
  live = live.dup # the old buffer has stale references
  3.times do
    GC.collect
    sleep 510.milliseconds # `DISCARD_INTERVAL`
  end
  GC.collect
  ok &&= live.all?(&.ok?)
  returned &&= resident < before * 2 // 3
end

puts "contents: #{ok ? "ok" : "wrong"}"
puts "memory returned: #{returned ? "ok" : "wrong"}"
exit 1 unless ok && returned
