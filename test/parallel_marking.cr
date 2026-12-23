# A live heap large enough for parallel marking, with the shapes that stress
# work distribution: wide pointer arrays in the LOS (scanned in chunks other
# markers can take), deep binary trees, and a long linked list (no parallelism).

class Node
  property left : Node?
  property right : Node?
  getter value : Int32

  def initialize(@value, depth)
    if depth > 0
      @left = Node.new(value &* 2, depth - 1)
      @right = Node.new(value &* 2 &+ 1, depth - 1)
    end
  end

  def check(expected : Int32, depth : Int32) : Bool
    return false unless value == expected
    return left.nil? && right.nil? if depth == 0
    (l = left) && (r = right) &&
      l.check(expected &* 2, depth - 1) && r.check(expected &* 2 &+ 1, depth - 1) || false
  end
end

class ListNode
  getter value : Int32
  getter next_link : ListNode?

  def initialize(@value, @next_link)
  end
end

record Item, id : Int32, name : String, data : Array(Int32)

def make_item(id)
  Item.new(id, "item-#{id}", Array.new(id % 13 + 1) { |j| id &+ j })
end

# (allocation-free, so that verifying doesn't trigger stress collections)
def item_ok?(item : Item, id : Int32) : Bool
  return false unless item.id == id && item.data.size == id % 13 + 1
  bytes = item.name.to_slice
  return false unless bytes.size > 5 && bytes[0, 5] == "item-".to_slice
  n = 0
  bytes[5..].each { |b| n = n * 10 + (b - '0'.ord) }
  return false unless n == id
  item.data.each_with_index { |v, j| return false unless v == id &+ j }
  true
end

rng = Random.new(11)
# wide: 4 arrays of 10k entries (80 KB of pointers each)
wide = Array.new(4) { |a| Array.new(10_000) { |i| make_item(a * 100_000 + i) } }
trees = Array.new(8) { |t| Node.new(t, 11) }
list = nil.as(ListNode?)
20_000.times { |i| list = ListNode.new(i, list) }

corrupt = 0
checksum = 0_i64
rounds = 4

rounds.times do |round|
  500.times do
    a = rng.rand(wide.size)
    i = rng.rand(10_000)
    wide[a][i] = make_item(a * 100_000 + i)
  end
  t = rng.rand(trees.size)
  trees[t] = Node.new(t, 11)
  2_000.times { |i| checksum &+= make_item(i).data.size }

  GC.collect

  wide.each_with_index do |array, a|
    array.each_with_index do |item, i|
      corrupt += 1 unless item_ok?(item, a * 100_000 + i)
    end
  end
  trees.each_with_index { |tree, i| corrupt += 1 unless tree.check(i, 11) }
  n = 20_000
  link = list
  while link
    n -= 1
    corrupt += 1 unless link.value == n
    link = link.next_link
  end
  corrupt += 1 unless n == 0
end

puts "rounds: #{rounds}"
puts "checksum: #{checksum}"
puts "corrupt: #{corrupt}"
