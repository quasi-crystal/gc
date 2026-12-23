# Allocating far more than the live set keeps the heap bounded (small, medium
# and large objects).

def churn(rounds, size)
  sum = 0_i64
  rounds.times do |i|
    a = Array(UInt8).new(size, i.to_u8!)
    sum += a[size - 1]
  end
  sum
end

live = Array.new(1000) { |i| "live #{i}" }

puts churn(50_000, 24)     # small
puts churn(10_000, 2_000)  # medium
puts churn(1_000, 100_000) # large
puts churn(40, 5_000_000)  # huge

heap = GC.stats.heap_size
puts "heap bounded: #{heap < 200_000_000}"
puts "live intact: #{live.each_with_index.all? { |s, i| s == "live #{i}" }}"
