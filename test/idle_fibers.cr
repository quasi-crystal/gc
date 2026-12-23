# Many idle fibers with deep stacks: every collection scans them all, so they
# count for when the next one is due. If only the (small) heap did, a program
# would spend most of its time scanning the same stacks again and again.

IMMIX = {{ GC.has_constant?(:Immix) }}
COUNT = 1000

# Waits with about 16 KiB of stack in use.
@[NoInline]
def wait_deep(depth : Int32, channel : Channel(Nil)) : UInt64
  frame = uninitialized UInt64[64]
  frame.to_unsafe.clear(64)
  depth == 0 ? channel.receive : wait_deep(depth - 1, channel)
  frame.to_unsafe[depth]
end

# (not left to arenas or the stack by a compiler with escape analysis)
module Kept
  class_property last = Pointer(Void).null
end

channel = Channel(Nil).new
done = Channel(UInt64).new
COUNT.times { spawn { done.send wait_deep(30, channel) } }
Fiber.yield
GC.collect # the next one knows the stacks

before = GC.prof_stats.gc_no
1_000_000.times { Kept.last = GC.malloc(64) }
collections = GC.prof_stats.gc_no - before

COUNT.times { channel.send(nil) }
puts "fibers intact: #{Array.new(COUNT) { done.receive }.all?(&.zero?)}"

# 64 MB allocated: about 6 collections, or 30 if the stacks don't count
bounded = collections <= 12 || !ENV["GC_STRESS"]?.in?(nil, "0")
STDERR.puts "#{collections} collections" if IMMIX && !bounded
puts "collections: #{bounded || !IMMIX ? "ok" : "too many"}"
