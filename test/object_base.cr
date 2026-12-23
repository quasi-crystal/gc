# `LibGC.base` and `LibGC.size` (Boehm's `GC_base` and `GC_size`; used by
# quasicrystal's `--free-poison`): the base of an allocation from a pointer
# to its start, into it or to its last byte, in every space, and null for
# pointers outside the heap. Sizes differ between the collectors (rounding),
# so only check that they cover the request, and only at the base (Boehm's
# `GC_size` takes nothing else).

def check(size : Int32, atomic : Bool) : Nil
  ptr = atomic ? GC.malloc_atomic(size) : GC.malloc(size)
  bytes = ptr.as(UInt8*)
  ok = LibGC.base(ptr) == ptr &&
       LibGC.base(bytes + size // 2) == ptr &&
       LibGC.base(bytes + (size - 1)) == ptr &&
       LibGC.size(ptr) >= size
  puts "#{atomic ? "atomic" : "pointerful"} #{size}: #{ok ? "ok" : "wrong"}"
end

[1, 16, 17, 100, 1000, 8192, 8193, 100_000, 3_000_000].each do |size|
  check(size, false)
  check(size, true)
end

ptr = GC.malloc(64)
ptr = GC.realloc(ptr, 5_000_000)
puts LibGC.base(ptr.as(UInt8*) + 4_999_999) == ptr ? "realloc ok" : "realloc wrong"

local = 0
puts LibGC.base(pointerof(local)).null? ? "stack: null" : "stack: wrong"
puts LibGC.base(Pointer(Void).null).null? ? "null: null" : "null: wrong"
