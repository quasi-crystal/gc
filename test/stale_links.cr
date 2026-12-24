# A disappearing link (what `WeakRef` registers) ends with the object it is
# stored in. If one outlived a `GC.free` or a `GC.realloc` that moves, a
# collection would write null into whatever reuses the memory. Boehm leaves
# this to its callers, so it just prints "ok".

require "weak_ref"

IMMIX = {{ GC.has_constant?(:Immix) }}

MASK   = 0xFFFF_0000_0000_0000_u64
TARGET = "target" * 3

def check(label : String, ok : Bool) : Nil
  puts "#{label}: #{ok ? "ok" : "wrong"}"
end

# The (masked) address of an object that is dead at the next collection.
@[NoInline]
def dead_address : UInt64
  GC.malloc_atomic(48).address ^ MASK
end

@[NoInline]
def clear_stack : UInt8
  a = uninitialized UInt8[16384]
  a.to_unsafe.clear(16384)
  a.to_unsafe[ARGV.size]
end

# *count* live objects of *size* bytes with links in their second and last word.
# As many are dropped, in groups: holes too small aren't reused.
@[NoInline]
def linked(size : Int32, count : Int32) : Array(UInt64*)
  all = Array.new(count * 2 + 8) do
    object = GC.malloc_atomic(size).as(UInt64*)
    {1, size // 8 - 1}.each do |i|
      object[i] = TARGET.as(Void*).address
      GC.register_disappearing_link((object + i).as(Void**))
    end
    object
  end
  objects = Array.new(count) { |i| all[i + i // 8 * 8] }
  all.clear
  objects
end

@[NoInline]
def fill(objects : Array(UInt64*), size : Int32, value : UInt64) : Nil
  objects.each { |object| (size // 8).times { |i| object[i] = value ^ MASK } }
end

# Ends the life of linked objects with the block, then reuses their memory for
# objects of *reuse* bytes, holding plain numbers that look like pointers to a
# dead object. Returns whether the numbers survive a collection, or nil if too little
# of the memory was reused to tell (by chance: a stale word can keep all of it).
def survives?(size : Int32, count : Int32, reuse : Int32, & : Void* -> _) : Bool?
  objects = linked(size, count)
  clear_stack
  GC.collect
  value = dead_address
  # a collection would drop the links of the dead objects before the reuse
  GC.disable
  results = objects.map { |object| yield object.as(Void*) } # (kept alive)

  starts = objects.map(&.address).sort!
  reused = [] of UInt64*
  others = [] of UInt64*
  while reused.size < count && others.size < count * 50
    object = GC.malloc_atomic(reuse).as(UInt64*)
    i = starts.bsearch_index { |start| start + size > object.address }
    (i && starts[i] < object.address + reuse ? reused : others) << object
  end
  GC.enable

  fill(reused, reuse, value)
  clear_stack
  GC.collect
  intact = reused.all? { |object| (0...reuse // 8).all? { |i| object[i] == value ^ MASK } }
  return false unless intact && results.size == count
  true if reused.size >= Math.max(count // 8, 1)
end

# (Freed small objects are only reused by those of up to 128 bytes.)
def test(label : String, size : Int32, count : Int32, & : Void* -> _) : Nil
  reuse = size <= 8192 ? Math.min(size, 64) : size
  survived = IMMIX ? nil : true
  5.times do
    break unless survived.nil?
    survived = survives?(size, count, reuse) { |object| yield object }
  end
  STDERR.puts "#{label}: hardly any memory was reused" if survived.nil?
  check(label, survived == true)
end

def moves(label : String, from : Int32, to : Int32, count : Int32) : Nil
  test("#{label} moves", from, count) { |object| GC.realloc(object, to) }
end

if ARGV.empty?
  # The lock-free paths of `free` must leave these to the locked one.
  test("free tiny", 16, 4000) { |object| GC.free(object) }
  test("free small", 64, 2000) { |object| GC.free(object) }
  test("free medium", 2048, 200) { |object| GC.free(object) }
  test("free large", 100_000, 8) { |object| GC.free(object) }
  test("free huge", 3 << 20, 2) { |object| GC.free(object) }
  moves("small", 64, 256, 2000)
  moves("small to large", 2048, 50_000, 200)
  moves("large", 100_000, 400_000, 8)
  moves("large to huge", 100_000, 3 << 20, 8)
  moves("huge", 3 << 20, 40 << 20, 2)

  # Links in objects that weren't freed keep working.
  cleared = false
  kept = true
  5.times do
    break if cleared # (by chance, a stale word keeps many of the strings)
    dead = Array.new(200) { WeakRef.new(String.build(&.<<("dead"))) }
    live = Array.new(200) { WeakRef.new(TARGET) }
    linked(64, 500).each { |object| GC.free(object.as(Void*)) } if IMMIX
    clear_stack
    GC.collect
    cleared = dead.count(&.value.nil?) >= 180
    kept &&= live.all? { |ref| ref.value.same?(TARGET) }
  end
  check("other links cleared", cleared)
  check("other links kept", kept)

  # A huge space with room for the objects, but not for the grown ones: these
  # move to the large object space.
  STDOUT.flush
  status = Process.run(Process.executable_path.not_nil!, ["fallback"],
    env: {"GC_HUGE_SPACE_SIZE" => (64 << 20).to_s},
    output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
  exit 1 unless status.success?
else
  moves("huge to large", 3 << 20, 70 << 20, 2)
end
