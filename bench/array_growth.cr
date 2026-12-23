require "./support/bench"

n = Bench.arg(20)
checksum = 0_i64
n.times do |round|
  a = [] of Int64
  2_000_000.times { |i| a << i.to_i64 + round }
  checksum += a[-1]

  io = IO::Memory.new
  200_000.times { |i| io << i << '\n' }
  checksum += io.bytesize
end
Bench.report(checksum)
