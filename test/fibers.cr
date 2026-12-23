# Fibers, channels and exceptions: objects only referenced from fiber stacks.

ch = Channel(Array(String)).new
done = Channel(Int64).new

10.times do |f|
  spawn do
    total = 0_i64
    100.times do |i|
      data = Array.new(50) { |j| "f#{f}-#{i}-#{j}" }
      Fiber.yield
      total += data.sum(&.bytesize)
    end
    done.send total
  end
end

spawn do
  5.times { |i| ch.send(Array.new(10) { |j| "#{i}/#{j}" }) }
end

puts 5.times.sum { ch.receive.size }
puts 10.times.sum { done.receive }

errors = 0
1000.times do |i|
  begin
    raise ArgumentError.new("error #{i}") if i.odd?
  rescue ex : ArgumentError
    errors += 1 if ex.message.try(&.starts_with?("error"))
  end
end
puts errors

# Several contexts switch fibers at the same time while others collect. Each
# list is only referenced from its fiber's stack.
def switch_and_check(id : Int32) : Bool
  500.times.all? do |i|
    list = Array.new(20) { |j| "#{id}/#{i}/#{j}" }
    Fiber.yield
    GC.collect if i % 100 == id
    list.each_with_index.all? { |string, j| string == "#{id}/#{i}/#{j}" }
  end
end

results = Channel(Bool).new
4.times do |c|
  {% if Fiber.has_constant?(:ExecutionContext) %}
    context = Fiber::ExecutionContext::Concurrent.new("switching #{c}")
    2.times { |f| context.spawn { results.send switch_and_check(c * 2 + f) } }
  {% else %}
    2.times { |f| spawn { results.send switch_and_check(c * 2 + f) } }
  {% end %}
end
puts Array.new(8) { results.receive }.all?
