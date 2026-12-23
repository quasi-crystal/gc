require "./support/bench"

n = Bench.arg(300_000)
checksum = 0_i64
n.times do |i|
  s = "item-#{i}-#{i * 7}-#{i.to_s(16)}"
  parts = s.split('-')
  checksum += parts.join("/").bytesize
  checksum += String.build { |io| parts.each { |p| io << p.upcase << ' ' } }.bytesize
end
Bench.report(checksum)
