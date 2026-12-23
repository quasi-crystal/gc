# A large, slowly changing live set (a cache with random replacement):
# stresses marking cost and fragmentation, not allocation speed.
require "./support/bench"

class Entry
  getter key : String
  getter payload : Array(Int32)

  def initialize(@key, size)
    @payload = Array.new(size) { |i| i }
  end
end

n = Bench.arg(3_000_000)
cache = Array(Entry?).new(200_000, nil)
rng = Random.new(42)
checksum = 0_i64
n.times do |i|
  slot = rng.rand(cache.size)
  if e = cache[slot]
    checksum += e.payload.size
  end
  cache[slot] = Entry.new("entry#{i}", rng.rand(1..24))
end
Bench.report(checksum)
