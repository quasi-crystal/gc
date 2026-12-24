# A thread that starts allocates its first fiber. Finalizers mustn't run in that
# allocation: they could use the current fiber, and nothing would rescue an exception.

class Watched
  @@without_fiber = Atomic(Int32).new(0)
  @@finalized = Atomic(Int32).new(0)

  def self.counts : {Int32, Int32}
    {@@finalized.get, @@without_fiber.get}
  end

  def finalize
    @@finalized.add(1)
    @@without_fiber.add(1) if Thread.current.current_fiber?.nil?
  end
end

@[NoInline]
def make_garbage : Nil
  # more than the main thread finalizes in the allocations before the next thread starts
  Thread.new { 2000.times { Watched.new } }.join
end

{% if GC.has_constant?(:Immix) %}
  20.times do
    make_garbage
    GC::Immix::Heap.collect_explicitly(finalize: false) # only queues them
    Thread.new { }.join
  end
  GC.collect
  finalized, without_fiber = Watched.counts
  puts "finalizers run: #{finalized > 20_000 ? "ok" : "wrong"}"
  puts "without a fiber: #{without_fiber}"
{% else %}
  puts "finalizers run: ok", "without a fiber: 0"
{% end %}
