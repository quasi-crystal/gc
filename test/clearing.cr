# The four allocation variants (pointerful/atomic, cleared or not): cleared
# ones must read as zero, also in recycled memory; uninitialized ones keep
# what the caller writes.

{% if GC.has_constant?("Immix") %}
  def malloc_uninitialized(size)
    GC.malloc_uninitialized(size).as(UInt8*)
  end

  def malloc_atomic_zeroed(size)
    GC.malloc_atomic_zeroed(size).as(UInt8*)
  end

  def realloc_zeroed(ptr, old_size, size)
    GC.realloc_zeroed(ptr, size)
  end
{% else %}
  # the Boehm reference build
  def malloc_uninitialized(size)
    GC.malloc(size).as(UInt8*)
  end

  def malloc_atomic_zeroed(size)
    GC.malloc_atomic(size).as(UInt8*).tap(&.clear(size))
  end

  # Boehm doesn't zero the growth of atomic objects: do it here
  def realloc_zeroed(ptr, old_size, size)
    GC.realloc(ptr, size).tap { |p| (p + old_size).clear(size - old_size) }
  end
{% end %}

SIZES = [1, 8, 16, 17, 48, 100, 255, 256, 1000, 4000, 8191, 8192, 8193,
         100_000, 2_000_000, 3_000_000]

# Leaves garbage (0xFF) behind in every space, of both kinds.
def dirty_memory
  keep = [] of UInt8*
  4.times do |round|
    SIZES.each do |size|
      a = malloc_uninitialized(size)
      a.to_slice(size).fill(0xFF_u8)
      b = GC.malloc_atomic(size).as(UInt8*)
      b.to_slice(size).fill(0xFF_u8)
      keep << a << b if round.odd?
    end
    200.times do
      a = malloc_uninitialized(32)
      a.to_slice(32).fill(0xFF_u8)
      b = GC.malloc_atomic(32).as(UInt8*)
      b.to_slice(32).fill(0xFF_u8)
    end
  end
  keep.size
end

def check_zero(name, ptr, size)
  unless ptr.to_slice(size).all?(&.zero?)
    puts "#{name}(#{size}) not zeroed"
    exit 1
  end
end

ok = true
5.times do
  dirty_memory
  GC.collect
  SIZES.each do |size|
    check_zero("malloc", GC.malloc(size).as(UInt8*), size)
    check_zero("malloc_atomic_zeroed", malloc_atomic_zeroed(size), size)

    # uninitialized memory keeps what is written to it
    [malloc_uninitialized(size), GC.malloc_atomic(size).as(UInt8*)].each do |ptr|
      ptr.to_slice(size).fill { |i| (i % 251).to_u8 }
      ok &&= ptr.to_slice(size).each_with_index.all? { |b, i| b == (i % 251).to_u8 }
    end
  end
end
puts "clearing ok #{ok}"

# `realloc_zeroed` zeroes the growth of both kinds, like `Pointer#realloc`
# documents; the old extent is copied whole, so growth reads as zero from the
# requested size only for objects from a zeroing allocation. Plain `realloc`
# zeroes only pointerful growth.
GROWTHS = [{16, 48}, {100, 4000}, {4000, 8000}, {4000, 20_000}, {20_000, 60_000},
           {100_000, 1_500_000}, {1_000_000, 3_000_000}, {2_500_000, 9_000_000}]
3.times do
  dirty_memory
  GC.collect
  GROWTHS.each do |(from, to)|
    {GC.malloc(from).as(UInt8*), malloc_atomic_zeroed(from)}.each_with_index do |ptr, atomic|
      ptr.to_slice(from).fill { |i| (i % 251 + 1).to_u8 }
      dirty_memory if from == 16 # garbage right behind small objects
      grown = realloc_zeroed(ptr, from, to).as(UInt8*)
      kept = grown.to_slice(from).each_with_index.all? { |b, i| b == (i % 251 + 1).to_u8 }
      puts "realloc_zeroed(#{from} -> #{to}, atomic: #{atomic}) lost the contents" unless kept
      check_zero("realloc_zeroed growth (#{from} -> #{to}, atomic: #{atomic})", grown + from, to - from)

      # plain realloc keeps the contents and zeroes pointerful growth
      ptr = atomic == 0 ? GC.malloc(from).as(UInt8*) : malloc_atomic_zeroed(from)
      ptr.to_slice(from).fill { |i| (i % 251 + 1).to_u8 }
      dirty_memory if from == 16
      grown = GC.realloc(ptr, to).as(UInt8*)
      kept = grown.to_slice(from).each_with_index.all? { |b, i| b == (i % 251 + 1).to_u8 }
      puts "realloc(#{from} -> #{to}, atomic: #{atomic}) lost the contents" unless kept
      check_zero("realloc growth (#{from} -> #{to})", grown + from, to - from) if atomic == 0
    end
  end
end
puts "realloc ok"

# Uninitialized pointerful objects are scanned once written.
keep = Array(Pointer(String)).new
1000.times do |i|
  p = malloc_uninitialized(8 * sizeof(String)).as(String*)
  8.times { |k| p[k] = "s#{i}-#{k}" }
  keep << p
end
GC.collect
dirty_memory
puts keep.each_with_index.all? { |p, i| (0...8).all? { |k| p[k] == "s#{i}-#{k}" } }

# realloc growth of pointerful objects reads as zero, also in place.
ptrs = Array(UInt8*).new
200.times do |i|
  dirty_memory if i % 50 == 0
  size = 16 + (i % 40) * 16
  p = GC.malloc(size).as(UInt8*)
  p.to_slice(size).fill(1_u8)
  q = GC.realloc(p, size * 2)
  unless q.to_slice(size).all? { |b| b == 1 } && (q + size).to_slice(size).all?(&.zero?)
    puts "realloc(#{size} -> #{size * 2}) not zeroed"
    exit 1
  end
  ptrs << q
end
puts "realloc ok"
