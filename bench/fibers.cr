# Many fibers allocating and passing objects through channels: references
# living on (non-running) fiber stacks.
require "./support/bench"

n = Bench.arg(2_000)
results = Channel(Int64).new
n.times do |f|
  spawn do
    total = 0_i64
    50.times do |i|
      data = Array.new(20) { |j| "#{f}:#{i}:#{j}" }
      Fiber.yield
      total += data.sum(&.bytesize)
    end
    results.send total
  end
end
Bench.report(n.times.sum { results.receive })
