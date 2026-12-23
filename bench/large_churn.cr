# Large objects of random sizes, half retained: many free runs of all sizes
# in the large object space.
require "./support/bench"

r = Random.new(3)
slots = Array(Bytes?).new(20_000, nil)
checksum = 0_i64
Bench.arg(150_000).times do |i|
  size = r.rand(100) < 90 ? r.rand(8_200..40_000) : r.rand(40_000..1_000_000)
  bytes = Bytes.new(size)
  bytes[0] = i.to_u8!
  checksum &+= slots[r.rand(slots.size)].try(&.[0]) || 0
  slots[r.rand(slots.size)] = bytes
end
Bench.report(checksum)
