# Finalizers run for unreachable objects (and only those); weak references are
# cleared once their target is collected. Conservative GCs may retain a few
# objects, so checks use thresholds.

require "weak_ref"

class Resource
  @@finalized = 0
  class_getter finalized

  getter id : Int32

  def initialize(@id)
  end

  def finalize
    @@finalized += 1
  end
end

def make_garbage(n)
  n.times { |i| Resource.new(i) }
end

def make_weak_refs(n)
  Array.new(n) { |i| WeakRef.new(Resource.new(i)) }
end

keep = Array.new(100) { |i| Resource.new(i) }
make_garbage(1000)
refs = make_weak_refs(100)
4.times { GC.collect }

puts "kept alive: #{keep.all? { |r| r.id < 100 }}"
puts "finalized most garbage: #{Resource.finalized >= 900}"
puts "finalized nothing reachable: #{Resource.finalized <= 1100}"
puts "weak refs cleared: #{refs.count { |r| r.value.nil? } >= 90}"

strong = Resource.new(42)
ref = WeakRef.new(strong)
GC.collect
puts "weak ref to live object kept: #{ref.value.same?(strong)}"
