# Memory that went back to the system is used again, in pieces of other sizes and
# next to memory that didn't. On Windows, returning it also lowers the committed
# memory of the process.
class Item
  getter seed : Int32
  getter bytes : Bytes

  def initialize(@seed, size)
    @bytes = Bytes.new(size)
    # new memory reads as zero, whatever was there before
    @fresh = @bytes.all?(&.zero?).as(Bool)
    @bytes.fill(@seed.to_u8!)
  end

  def intact? : Bool
    @fresh && @bytes.all?(@seed.to_u8!)
  end
end

module Churn
  class_property items = [] of Item
  class_property small = [] of Array(Int32)
  RANDOM = Random.new(11)

  @[NoInline]
  def self.fill(round : Int32) : Nil
    30_000.times { |i| small << [i, round, i ^ round] }
    300.times { |i| items << Item.new(i + round, RANDOM.rand(9_000..200_000)) }
    3.times { |i| items << Item.new(i + round, RANDOM.rand(2_100_000..9_000_000)) }
  end

  # Drops most of it, with survivors in between.
  @[NoInline]
  def self.thin : Nil
    self.items = items.select { RANDOM.rand(8) == 0 }
    self.small = small.select { |a| a[0] % 500 == 0 }
  end

  @[NoInline]
  def self.intact? : Bool
    items.all?(&.intact?) && small.all? { |a| a[0] ^ a[1] == a[2] }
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

# The committed memory of the process, 0 if that means nothing on this system.
def committed : Int64
  {% if flag?(:win32) && GC.has_constant?(:Immix) %}
    counters = LibGCImmix::ProcessMemoryCounters.new
    counters.cb = sizeof(LibGCImmix::ProcessMemoryCounters).to_u32
    LibGCImmix.K32GetProcessMemoryInfo(LibC.GetCurrentProcess, pointerof(counters), counters.cb)
    counters.pagefile_usage.to_i64
  {% else %}
    0_i64
  {% end %}
end

ok = true
returned = true
4.times do |round|
  before = committed
  aside { Churn.fill(round) }
  peak = committed - before
  aside { Churn.thin }
  sleep 0.55.seconds # memory is returned at most every 500 ms
  GC.collect
  left = committed - before
  ok &&= Churn.intact?
  if peak > 0 && round == 0 && left > peak // 2
    returned = false
    puts "peak #{peak >> 20} MB, still #{left >> 20} MB committed"
  end
end
puts "contents: #{ok ? "ok" : "wrong"}"
puts "returned: #{returned ? "ok" : "wrong"}"
