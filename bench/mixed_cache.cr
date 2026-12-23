# A cache of small objects of many sizes and both kinds (a tenth of the slots
# gets more than half of the replacements): stresses allocation into fragmented
# blocks, where many holes are too small for the next request.
require "./support/bench"

class Leaf
  def initialize(@value : UInt64)
  end
end

class Pair
  def initialize(@left : Leaf, @right : Leaf)
  end
end

class Record
  getter name : String

  def initialize(@name, @pair : Pair, @x : UInt64, @y : UInt64, @z : UInt64)
  end
end

SIZE = 400_000

n = Bench.arg(6_000_000)
slots = Array(Leaf | Pair | Record | String | Array(UInt64) | Nil).new(SIZE, nil)
rng = Random::PCG32.new(1_u64, 1_u64)
checksum = 0_u64
n.times do |i|
  r = rng.next_u
  slot = (r >> 1) % (r.odd? ? SIZE : SIZE // 10)
  slots[slot] = case rng.next_u & 7
                when 0, 1 then Leaf.new(i.to_u64)
                when 2, 3 then Pair.new(Leaf.new(1), Leaf.new(2))
                when 4    then Record.new("n#{i}", Pair.new(Leaf.new(1), Leaf.new(2)), 1, 2, 3)
                when 5    then "string #{i} with some text"
                when 6    then Array(UInt64).new((r >> 20).to_i & 15) { |j| j.to_u64 }
                else           nil
                end
  case value = slots[(slot * 7) % SIZE]
  when Record then checksum += value.name.bytesize
  when String then checksum += value.bytesize
  when Array  then checksum += value.size
  end
end
Bench.report(checksum)
