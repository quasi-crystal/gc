# Large buffers grown through realloc side by side, so they can't grow in
# place and have to move.
require "./support/bench"

n = Bench.arg(20)
checksum = 0_i64
n.times do |round|
  arrays = Array.new(4) { [] of Int64 }
  io = IO::Memory.new
  hash = {} of Int32 => Int32
  1_000_000.times do |i|
    arrays.each { |a| a << i.to_i64 + round }
    io << i << '\n' if i.even?
    hash[i] = i if i % 4 == 0
  end
  checksum += arrays.sum(&.[-1]) + io.bytesize + hash.size
end
Bench.report(checksum)
