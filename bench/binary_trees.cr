require "./support/bench"

class Node
  def initialize(@left : Node?, @right : Node?)
  end

  def check : Int32
    l, r = @left, @right
    l && r ? 1 + l.check + r.check : 1
  end
end

def bottom_up(depth) : Node
  depth > 0 ? Node.new(bottom_up(depth - 1), bottom_up(depth - 1)) : Node.new(nil, nil)
end

max_depth = Math.max(6, Bench.arg(16))
checksum = bottom_up(max_depth + 1).check.to_i64
long_lived = bottom_up(max_depth)

4.step(to: max_depth, by: 2) do |depth|
  iterations = 1 << (max_depth - depth + 4)
  iterations.times { checksum += bottom_up(depth).check }
end

Bench.report(checksum + long_lived.check)
