class Payload
  getter values : Array(Int32)

  def initialize(n)
    @values = Array.new(n) { |i| i }
  end

  def sum
    @values.sum
  end
end

def garbage
  10_000.times { Array.new(10) { |i| i.to_s } }
end

# interior pointer: only a slice into the middle of a buffer remains
slice = Bytes.new(100_000) { |i| (i % 256).to_u8 }[50_000, 100]
garbage
GC.collect
garbage
puts "interior pointer: #{slice[0] == 50_000 % 256 && slice[99] == (50_099 % 256)}"

# objects only referenced from the stacks of suspended fibers
results = Channel(Int32).new
10.times do |f|
  spawn do
    payload = Payload.new(1000 + f)
    Fiber.yield
    results.send payload.sum
  end
end
Fiber.yield
garbage
GC.collect
garbage
puts "fiber stacks: #{10.times.sum { results.receive } == (0...10).sum { |f| (0...1000 + f).sum }}"

# static data (class variables, constants)
class Registry
  @@items = [] of Payload
  class_getter items
end

Registry.items << Payload.new(500)
garbage
GC.collect
puts "class variables: #{Registry.items.first.sum == (0...500).sum}"

# Running code that only holds a pointer just past the end of an object keeps the
# object alive: that is all an optimized loop may hold, together with an offset
# from the end. (Not so on the stack of a suspended fiber.)
SIZES = {32, 1024, 16_384, 2 << 20} # multiples of a granule, page and huge page
MASK  = 0xFFFF_0000_0000_0000_u64

# Returns the end of a new object, hidden.
@[NoInline]
def filled(size : Int32, byte : UInt8) : UInt64
  p = GC.malloc_atomic(size).as(UInt8*)
  p.to_slice(size).fill(byte)
  (p + size).address ^ MASK
end

@[NoInline]
def intact?(hidden_end : UInt64, size : Int32, byte : UInt8) : Bool
  (Pointer(UInt8).new(hidden_end ^ MASK) - size).to_slice(size).all?(byte)
end

@[NoInline]
def clear_dead_frames : Nil
  buffer = uninitialized UInt8[16_384]
  buffer.to_unsafe.clear(16_384)
end

def collect_and_reuse : Nil
  GC.collect
  400.times { filled(32, 0xEE); filled(1024, 0xEE) }
  8.times { filled(16_384, 0xEE); filled(2 << 20, 0xEE) }
end

# Yields for a collection while the ends of new objects are on this stack.
@[NoInline]
def ends_on_stack(&) : Bool
  ends = StaticArray(UInt8*, 16).new { |i| Pointer(UInt8).new(filled(SIZES[i % 4], i.to_u8) ^ MASK) }
  clear_dead_frames
  yield
  ends.each_with_index.all? { |stop, i| intact?(stop.address ^ MASK, SIZES[i % 4], i.to_u8) }
end

{% if flag?(:x86_64) %}
  # Calls *proc* while only a callee-saved register holds the end.
  @[NoInline]
  def call_with_register(hidden_end : UInt64, proc : ->) : UInt64
    result = 0_u64
    asm("
      movq $1, %r12
      xorq $2, %r12
      movq %rsp, %r13
      subq $$128, %rsp
      andq $$-16, %rsp
      callq *$3
      movq %r13, %rsp
      xorq $2, %r12
      movq %r12, $0
    " : "=&{rbx}"(result) : "{r14}"(hidden_end), "{r15}"(MASK), "{rax}"(proc.pointer)
      : "r12", "r13", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11", "xmm0", "xmm1", "xmm2",
        "xmm3", "xmm4", "xmm5", "xmm6", "xmm7", "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13",
        "xmm14", "xmm15", "memory", "cc" : "volatile")
    result
  end

  # Sets *state* to 1 and waits for 2 while only a register holds the end.
  @[NoInline]
  def spin_with_register(hidden_end : UInt64, state : Int32*) : UInt64
    result = 0_u64
    asm("
      movq $1, %rcx
      xorq $2, %rcx
      movl $$1, ($3)
      1:
      pause
      cmpl $$2, ($3)
      jne 1b
      xorq $2, %rcx
      movq %rcx, $0
    " : "=&r"(result) : "r"(hidden_end), "r"(MASK), "r"(state) : "rcx", "memory", "cc" : "volatile")
    result
  end
{% else %}
  def call_with_register(hidden_end : UInt64, proc : ->) : UInt64
    stop = Pointer(UInt8).new(hidden_end ^ MASK)
    proc.call
    stop.address ^ MASK
  end

  def spin_with_register(hidden_end : UInt64, state : Int32*) : UInt64
    stop = Pointer(UInt8).new(hidden_end ^ MASK)
    Atomic::Ops.store(state, 1, :sequentially_consistent, true)
    wait_for(state, 2)
    stop.address ^ MASK
  end
{% end %}

def wait_for(state : Int32*, value : Int32) : Nil
  until Atomic::Ops.load(state, :sequentially_consistent, true) == value
    Intrinsics.pause
  end
end

# Runs the block, which sets *state* to 1 and waits for 2, on a thread of its own,
# and calls *collect* meanwhile.
def on_other_thread(collect : ->, &block : Int32* -> Bool) : Bool
  state = LibC.malloc(sizeof(Int32)).as(Int32*)
  state.value = 0
  ok = false
  thread = Thread.new { ok = block.call(state) }
  wait_for(state, 1)
  collect.call
  Atomic::Ops.store(state, 2, :sequentially_consistent, true)
  thread.join
  ok
end

# Returns the end of a new object, hidden, and keeps the object until
# `enable_and_collect` is called.
def filled_without_collections(size : Int32) : UInt64
  GC.disable
  hidden = filled(size, 1)
  clear_dead_frames
  hidden
end

def enable_and_collect : Nil
  GC.enable
  collect_and_reuse
end

def one_past_the_end(label : String) : Nil
  puts "one past the end, #{label}, stack: #{ends_on_stack { collect_and_reuse }}"
  ok = SIZES.map do |size|
    intact?(call_with_register(filled_without_collections(size), ->enable_and_collect), size, 1)
  end
  puts "one past the end, #{label}, register: #{ok.all?}"

  ok = on_other_thread(->collect_and_reuse) do |state|
    ends_on_stack do
      Atomic::Ops.store(state, 1, :sequentially_consistent, true)
      wait_for(state, 2)
    end
  end
  puts "one past the end, #{label}, other thread's stack: #{ok}"
  ok = SIZES.map do |size|
    on_other_thread(->enable_and_collect) do |state|
      intact?(spin_with_register(filled_without_collections(size), state), size, 1)
    end
  end
  puts "one past the end, #{label}, other thread's register: #{ok.all?}"
end

# Compiled code that fills a buffer backwards, like the formatting of numbers: at
# first, the pointer it holds is the end of the buffer.
@[NoInline]
def digit(i : Int32) : UInt64
  if i == 0
    GC.collect
    200.times { filled(64, 0xEE) }
  end
  i.to_u64
end

@[NoInline]
def filled_backwards(size : Int32) : UInt64*
  pointer = Pointer(UInt64).malloc(size) + size
  size.times do |i|
    value = digit(i)
    pointer -= 1
    pointer.value = value
  end
  pointer
end

buffers = Array.new(50) { filled_backwards(8) }
puts "filled backwards: #{buffers.all? { |buffer| (0...8).all? { |i| buffer[i] == 7 - i } }}"

one_past_the_end("small heap")
# enough live memory to mark in parallel, which scans the stacks differently
BALLAST = Bytes.new(4 << 20)
GC.collect
one_past_the_end("big heap")
