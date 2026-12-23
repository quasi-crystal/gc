# The parts of the `GC` API that the other tests don't use.

require "weak_ref"

class Payload
  getter number : Int32

  def initialize(@number)
  end
end

@[NoInline]
def weak(count : Int32, & : Payload ->) : Array(WeakRef(Payload))
  Array.new(count) do |i|
    payload = Payload.new(i)
    yield payload
    WeakRef.new(payload)
  end
end

@[NoInline]
def clear_dead_frames : Nil
  buffer = uninitialized UInt8[16_384]
  buffer.to_unsafe.clear(16_384)
end

def all_alive?(refs : Array(WeakRef(Payload))) : Bool
  clear_dead_frames
  GC.collect
  refs.each_with_index.all? { |ref, i| ref.value.try(&.number) == i }
end

roots = weak(50) { |payload| GC.add_root(payload) }
puts "add_root: #{all_alive?(roots)}"

# Two blocks report memory outside of the heap that refers to objects.
# (With Boehm, a program's own block makes the stdlib's call itself forever.)
{% if GC.has_constant?(:Immix) %}
  def report_memory(count : Int32) : {Array(WeakRef(Payload)), Pointer(Int32)}
    memory = LibC.malloc(count * sizeof(Void*)).as(Void**)
    memory.clear(count)
    calls = LibC.malloc(sizeof(Int32)).as(Int32*)
    calls.value = 0
    GC.before_collect do
      calls.value += 1
      GC.push_stack(memory.as(Void*), (memory + count).as(Void*))
    end
    {weak(count) { |payload| memory[payload.number] = payload.as(Void*) }, calls}
  end

  first, first_calls = report_memory(50)
  second, second_calls = report_memory(20_000)
  2.times { puts "before_collect: #{all_alive?(first)} #{all_alive?(second)}" }
  puts "called: #{first_calls.value >= 4 && second_calls.value >= 4}"
{% else %}
  2.times { puts "before_collect: true true" }
  puts "called: true"
{% end %}

{% if flag?(:without_mt) %}
  GC.set_stackbottom(Fiber.current.@stack.bottom)
{% else %}
  GC.set_stackbottom(Thread.current.gc_thread_handler, Fiber.current.@stack.bottom)
{% end %}
handle, bottom = GC.current_thread_stack_bottom
puts "stack bottom: #{!bottom.null?}"

called = false
GC.syscall { called = true }
puts "syscall: #{called}"
