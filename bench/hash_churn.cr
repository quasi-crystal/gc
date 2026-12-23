require "./support/bench"

n = Bench.arg(1_000_000)
h = {} of String => Array(Int32)
checksum = 0_i64
n.times do |i|
  h["k#{i}"] = [i, i + 1]
  if old = h.delete("k#{i - 5000}")
    checksum += old[0]
  end
end
Bench.report(checksum + h.size)
