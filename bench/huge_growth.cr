# A few huge buffers (hundreds of MB) grown through realloc side by side, so
# they can't grow in place and have to move.
require "./support/bench"

n = Bench.arg(3)
checksum = 0_i64
n.times do |round|
  arrays = Array.new(3) { [] of Int64 }
  io = IO::Memory.new
  20_000_000.times do |i|
    arrays.each { |a| a << i.to_i64 + round }
    io << "0123456789abcdef" if i % 2 == 0
  end
  checksum += arrays.sum(&.[-1]) + io.bytesize
end
Bench.report(checksum)
