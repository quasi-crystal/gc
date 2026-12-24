# A `fork` while other threads switch fibers all the time: it waits until none is
# halfway through a switch, so the child finds every fiber's stack (each holds the
# only reference to a list), and the switches go on in the parent.

lib LibForkTest
  fun alarm(seconds : UInt32) : UInt32
  fun waitpid(pid : Int32, status : Int32*, options : Int32) : Int32
end

class Node
  getter value : Int32
  getter next : Node?

  def initialize(@value, @next)
  end
end

ROUNDS = 40

{% if GC.has_constant?(:Immix) && flag?(:unix) && !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
  FIBERS = 16
  # inverted (hidden) addresses of the variables that hold the lists
  SLOTS = StaticArray(UInt64, FIBERS).new(0_u64)

  stop = Atomic(Bool).new(false)
  switches = Atomic(Int64).new(0)
  context = Fiber::ExecutionContext::Parallel.new("switching", 4)
  done = Channel(Bool).new
  FIBERS.times do |f|
    context.spawn do
      list = nil.as(Node?)
      100.times { |i| list = Node.new(f * 1000 + i, list) }
      SLOTS.to_unsafe[f] = ~pointerof(list).address
      until stop.get
        Fiber.yield
        switches.add(1)
      end
      done.send(list.try(&.value) == f * 1000 + 99)
    end
  end
  while SLOTS.any?(&.zero?)
    Fiber.yield
  end

  failed = 0
  ROUNDS.times do
    before = switches.get
    pid = LibC.fork
    if pid == 0
      LibForkTest.alarm(30)
      GC.collect
      # overwrites what was reclaimed
      20_000.times { |i| Node.new(-1, nil) }
      ok = SLOTS.each_with_index.all? do |slot, f|
        node = Pointer(Node?).new(~slot).value
        length = 0
        while node && node.value == f * 1000 + 99 - length
          length += 1
          node = node.next
        end
        length == 100
      end
      LibC._exit(ok ? 0 : 1)
    end
    status = 0
    LibForkTest.waitpid(pid, pointerof(status), 0)
    failed += 1 if status != 0
    while switches.get == before
      Fiber.yield
    end
  end
  stop.set(true)
  kept = Array.new(FIBERS) { done.receive }.all?
  puts "children failed: #{failed}, parent ok: #{kept}"
{% else %}
  puts "children failed: 0, parent ok: true"
{% end %}
