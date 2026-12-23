# Small objects that own memory outside the heap and free it in their finalizer:
# the heap hardly grows, but the process does, and that must trigger collections.
class Buffer
  SIZE = 256 * 1024

  class_getter allocated = Atomic(Int64).new(0)
  class_getter freed = Atomic(Int64).new(0)

  def initialize
    @pointer = LibC.malloc(SIZE).as(UInt8*)
    Slice.new(@pointer, SIZE).fill(1_u8)
    @@allocated.add(1)
  end

  def finalize
    LibC.free(@pointer)
    @@freed.add(1)
  end
end

peak = 0_i64
4000.times do
  Buffer.new
  peak = {peak, Buffer.allocated.get - Buffer.freed.get}.max
end

# 1 GB in total. (The Boehm GC collects for the number of finalizers, which isn't
# tested here.)
{% if GC.has_constant?(:Immix) %}
  puts peak < 2000 ? "ok" : "#{peak} of 4000 buffers at once"
{% else %}
  puts "ok"
{% end %}
