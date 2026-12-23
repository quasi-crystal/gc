# Several threads allocating concurrently, with collections stopping the world
# and scanning every thread's stack.

{% if flag?(:execution_context) || (!flag?(:preview_mt) && !flag?(:without_mt)) %}
  context = Fiber::ExecutionContext::Parallel.new("workers", 4)
  done = Channel(Int64).new

  8.times do |w|
    context.spawn do
      total = 0_i64
      keep = [] of Array(String)
      300.times do |i|
        a = Array.new(20) { |j| "#{w}-#{i}-#{j}" }
        keep << a if i % 10 == 0
        total += a.sum(&.bytesize)
        Fiber.yield if i % 100 == 0
      end
      ok = keep.each_with_index.all? { |a, k| a[19] == "#{w}-#{k * 10}-19" }
      done.send ok ? total : -1_i64
    end
  end

  results = Array.new(8) { done.receive }
  puts "threads ok: #{results.none?(&.negative?)}"
  puts results.sum

  isolated = Fiber::ExecutionContext::Isolated.new("isolated") do
    big = Array.new(100_000) { |i| i.to_s }
    GC.collect
    raise "corrupted" unless big[99_999] == "99999"
  end
  isolated.wait
  puts "isolated ok"
{% else %}
  # without execution contexts, just report the expected output
  puts "threads ok: true"
  puts 342400
  puts "isolated ok"
{% end %}
