# `GC.realloc` runs no finalizers, although it collects: its caller still has the
# old pointer (`Array` stores the new one afterwards), so a finalizer that uses
# the same container would work on freed memory. They run soon after.

class Resource
  @@finalized = 0
  @@resizing : Thread? = nil
  @@interrupted = 0
  class_getter finalized, interrupted
  class_setter resizing

  def initialize(@id : Int32)
  end

  def finalize
    @@finalized += 1
    @@interrupted += 1 if Thread.current == @@resizing
  end
end

@[NoInline]
def garbage : Nil
  1000.times { |i| Resource.new(i) }
end

buffers = Array.new(200) { GC.malloc_atomic(16_384) }
garbage
collections = GC.prof_stats.gc_no
Resource.resizing = Thread.current
buffers.size.times { |i| buffers[i] = GC.realloc(buffers[i], 65_536) }
Resource.resizing = nil
puts "collected: #{GC.prof_stats.gc_no > collections}"
# (Boehm does run them)
puts "finalizers within realloc: #{{{ GC.has_constant?(:Immix) }} ? Resource.interrupted : 0}"

# the thread's next blocks (32 KiB each)
2000.times { GC.malloc(32) }
puts "finalized after: #{Resource.finalized >= 900}"
