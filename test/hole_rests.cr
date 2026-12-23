# The rests of holes too small for a request serve later ones: allocations of
# many sizes in a fragmented heap are zeroed, don't overlap, and use the rests.

lib LibC
  fun memset(dest : Void*, c : Int, n : SizeT) : Void*
end

IMMIX = {{ GC.has_constant?(:Immix) }}

def allocate(size : Int32, atomic : Bool) : UInt8*
  (atomic ? GC.malloc_atomic(size) : GC.malloc(size)).as(UInt8*)
end

def filled?(pointer : UInt8*, size : Int32, value : UInt8) : Bool
  Slice.new(pointer, size).all?(value)
end

def list_reuses : UInt64
  {% if GC.has_constant?(:Immix) %}
    state = GC::Immix::Threads.current
    GC::Immix::Heap.stats.list_reuses + state.value.list_reuses
  {% else %}
    0_u64
  {% end %}
end

# Leaves holes of 16 to 512 bytes in blocks of the given kind. All objects live
# until the end, or stress collections would fill the holes at once.
@[NoInline]
def fragment(atomic : Bool, kept : Array(UInt8*)) : Nil
  dropped = Array(UInt8*).new(40_000)
  40_000.times do |i|
    dropped << allocate(16 * (1 + i % 32), atomic)
    LibC.memset(dropped.last.as(Void*), 0xff, 16 * (1 + i % 32))
    pointer = allocate(16, atomic)
    LibC.memset(pointer.as(Void*), 0x11, 16)
    kept << pointer
  end
  dropped.clear
end

def check(atomic : Bool, collect : Bool) : Nil
  kept = [] of UInt8*
  fragment(atomic, kept)
  GC.collect
  unless collect # collections empty the free lists
    GC.disable
    GC.collect # waits for one that is already running
  end
  objects = Array({UInt8*, Int32, UInt8}).new(60_000)
  before = list_reuses
  zeroed = true
  rng = Random.new(3)
  60_000.times do |i|
    size = 16 * rng.rand(1..8)
    pointer = allocate(size, atomic)
    zeroed &&= atomic || filled?(pointer, size, 0_u8)
    value = (i % 251 + 1).to_u8
    LibC.memset(pointer.as(Void*), value, size)
    objects << {pointer, size, value}
  end
  reused = collect || !IMMIX || list_reuses - before > 1000
  GC.enable unless collect
  GC.collect
  intact = objects.all? { |pointer, size, value| filled?(pointer, size, value) }
  intact &&= kept.all? { |pointer| filled?(pointer, 16, 0x11_u8) }
  puts "atomic=#{atomic} collect=#{collect}: zeroed=#{zeroed} intact=#{intact} reused=#{reused}"
end

{false, true}.each do |atomic|
  {false, true}.each { |collect| check(atomic, collect) }
end
