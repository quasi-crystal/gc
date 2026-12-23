h = {} of String => Array(Int32)
10_000.times do |i|
  h["key#{i}"] = Array.new(i % 17) { |j| i + j }
  h.delete("key#{i - 100}") if i >= 100 && i.even?
end
puts h.size
puts h.sum { |_, v| v.sum(0_i64) }

s = Set(String).new
50_000.times { |i| s << (i % 1000).to_s }
puts s.size

nested = Array.new(100) { |i| Array.new(100) { |j| "#{i}:#{j}" } }
puts nested.sum(&.sum(&.bytesize))

words = %w(alpha beta gamma delta epsilon)
counts = Hash(String, Int32).new(0)
100_000.times { |i| counts[words[i % 5] + (i % 7).to_s] += 1 }
puts counts.to_a.sort.first(3)
