# `GC.realloc` growing an object in place: small objects grow into memory that
# was charged to the collection budget when its allocator took the block, so
# they aren't charged again; large and huge objects take new pages, which are.
# The counters only exist in this GC's form, so Boehm just prints "ok".

IMMIX = {{ GC.has_constant?(:Immix) }}

def check(label : String, ok : Bool) : Nil
  puts "#{label}: #{ok ? "ok" : "wrong"}"
end

def charged : UInt64
  GC.stats.total_bytes.to_u64
end

# Grows 5000 new objects from *from* to *to* bytes. Returns whether many grew in
# place (not all: some come from the free lists) and (almost) none of those was
# charged; a few may be, as other threads take blocks.
def small_growth(from : Int32, to : Int32) : Bool
  in_place = charges = 0
  5000.times do
    pointer = GC.malloc(from)
    before = charged
    grown = GC.realloc(pointer, to)
    next unless grown == pointer
    in_place += 1
    charges += 1 if charged != before
  end
  in_place > 800 && charges < 10
end

# The bytes charged for growing a new object of *from* bytes to *to* bytes, or
# nil if it moved.
def large_growth(from : Int32, to : Int32) : UInt64?
  pointer = GC.malloc_atomic(from)
  before = charged
  grown = GC.realloc(pointer, to)
  grown == pointer ? charged - before : nil
end

# fragment some blocks, so that the growth below also happens in recycled ones
kept = [] of Void*
20_000.times do |i|
  pointer = GC.malloc(64)
  kept << pointer if i % 64 < 32
end

GC.disable
small = small_growth(16, 64)
medium = small_growth(160, 512)
GC.enable
GC.collect
GC.disable
recycled = small_growth(16, 64)
# in a fresh LOS or huge space region, the pages after the object are free
large = large_growth(1 << 20, (1 << 20) + (1 << 18))
huge = large_growth(4 << 20, 6 << 20)
GC.enable

check("small not charged again", !IMMIX || small)
check("medium not charged again", !IMMIX || medium)
check("recycled not charged again", !IMMIX || recycled)
check("large growth charged", !IMMIX || (large != nil && large.not_nil! >= 1 << 18))
check("huge growth charged", !IMMIX || (huge != nil && huge.not_nil! >= 2 << 20))
check("fragmentation kept", kept.size > 9_000)
