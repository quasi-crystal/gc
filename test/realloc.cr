# `GC.realloc` of small objects, which doesn't take the collector's lock:
# contents, zeroed growth, invalid pointers, and that no lock is needed.
# Threads grow buffers they take from each other, so the objects they move or
# free are mostly in blocks another thread is allocating from.

IMMIX = {{ GC.has_constant?(:Immix) }}

lib LibGangueRealloc
  PR_SET_DUMPABLE = 4
  fun alarm(seconds : UInt32) : UInt32
  fun prctl(option : Int32, ...) : Int32
end

def check(label : String, ok : Bool) : Nil
  puts "#{label}: #{ok ? "ok" : "wrong"}"
end

# Growing in place, moving, shrinking and sizes that change nothing.
def basics(atomic : Bool) : Bool
  allocate = ->(size : Int32) { (atomic ? GC.malloc_atomic(size) : GC.malloc(size)).as(UInt8*) }
  ok = true
  {16, 48, 200, 512, 528, 4000, 8176}.each do |size|
    50.times do |i|
      p = allocate.call(size)
      # something behind it, so that half of them move
      behind = allocate.call(16) if i.odd?
      p.to_slice(size).fill { |k| (k % 251 + 1).to_u8 }
      ok &&= GC.realloc(p, size) == p
      if IMMIX # Boehm moves some of these
        ok &&= GC.realloc(p, size - 1) == p && GC.realloc(p, 1) == p && GC.realloc(p, 0) == p
      end
      q = GC.realloc(p, size * 2)
      ok &&= q.to_slice(size).each_with_index.all? { |b, k| b == (k % 251 + 1).to_u8 }
      ok &&= (q + size).to_slice(size).all?(&.zero?) unless atomic
      q.to_slice(size * 2).fill(0xFF_u8) # garbage for the next ones
      behind.try &.to_slice(16).fill(0xFF_u8)
    end
  end
  ok
end

# Passes a pointer that isn't the start of an object: must abort (and not leave
# a core dump behind).
if invalid = ARGV[0]?
  {% if flag?(:linux) %} LibGangueRealloc.prctl(LibGangueRealloc::PR_SET_DUMPABLE, 0_u64) {% end %}
  pointer = GC.malloc(64).as(UInt8*)
  case invalid
  when "interior"  then pointer += 16
  when "unaligned" then pointer += 1
  when "stack"     then pointer = pointerof(pointer).as(UInt8*)
  when "end"       then pointer += 1 << 30
  end
  GC.realloc(pointer, 128)
  exit 0
end

check("pointerful", basics(false))
check("atomic", basics(true))
fresh = GC.realloc(Pointer(Void).null, 40).as(UInt8*)
check("null", !fresh.null? && fresh.to_slice(40).all?(&.zero?))

def rejected?(kind : String) : Bool
  error = IO::Memory.new
  status = Process.run(Process.executable_path.not_nil!, [kind], error: error)
  !status.success? && error.to_s.includes?("GC fatal: realloc: ")
end

{"interior", "unaligned", "stack", "end"}.each do |kind|
  check("#{kind} pointer", !IMMIX || rejected?(kind))
end

# While another thread holds the lock (here: this one, which would wait for
# itself), objects still grow, in place and by moving.
{% if GC.has_constant?(:Immix) %}
  def grow_locked : Bool
    first = GC.malloc(32).as(UInt64*)
    spares = {GC.malloc(48), GC.malloc(64)}
    last = GC.malloc(32).as(UInt64*)
    first[3] = last[3] = 7_u64
    # room for both on the free lists, in case the allocator is out of it
    spares.each { |spare| GC.free(spare) }
    GC::Immix::Threads.lock
    moved = GC.realloc(first, 64)
    grown = GC.realloc(last, 48)
    GC::Immix::Threads.unlock
    moved != first && {moved, grown}.all? { |p| p[3] == 7 && p[4] == 0 && p[5] == 0 }
  end

  {% unless flag?(:win32) %} LibGangueRealloc.alarm(20) {% end %}
  check("without the lock", grow_locked)
  {% unless flag?(:win32) %} LibGangueRealloc.alarm(0) {% end %}
{% else %}
  check("without the lock", true)
{% end %}

# A buffer of words derived from *seed*; the pointerful kind refers to small
# objects that hold them, so that anything the collector misses shows up.
class Buffer
  @words : Pointer(UInt64)
  @cells : Pointer(Pointer(UInt64))
  @size = 0
  @capacity = 0

  def initialize(@seed : UInt64, @atomic : Bool)
    @words = Pointer(UInt64).null
    @cells = Pointer(Pointer(UInt64)).null
  end

  private def word(i : Int32) : UInt64
    (@seed &+ i) &* 0x9E3779B97F4A7C15_u64
  end

  # Doubles the capacity like `Array` does, or a bit more, fills the new
  # memory and returns whether it was zeroed.
  def grow(extra : Int32) : Bool
    old = @capacity
    @capacity = Math.max(old * 2, 2) + extra
    zeroed = true
    if @atomic
      @words = GC.realloc(@words.as(Void*), @capacity * 8).as(UInt64*)
    else
      @cells = GC.realloc(@cells.as(Void*), @capacity * 8).as(UInt64**)
      old.upto(@capacity - 1) { |i| zeroed &&= @cells[i].null? }
    end
    while @size < @capacity
      if @atomic
        @words[@size] = word(@size)
      else
        cell = GC.malloc_atomic(8).as(UInt64*)
        cell.value = word(@size)
        @cells[@size] = cell
      end
      @size += 1
    end
    zeroed
  end

  def intact? : Bool
    (0...@size).all? { |i| (@atomic ? @words[i] : @cells[i].value) == word(i) }
  end

  def bytes : Int32
    @capacity * 8
  end
end

SLOTS = Array.new(64) { Atomic(Buffer?).new(nil) }

def exchange(random : Random, buffer : Buffer?) : Buffer?
  # (`Pointer#[]` would operate on a copy)
  (SLOTS.to_unsafe + random.rand(SLOTS.size)).value.swap(buffer)
end

# Takes a buffer out of a slot, checks and grows it, and puts it in another.
def work(seed : UInt64, rounds : Int32) : Bool
  random = Random.new(seed)
  ok = true
  rounds.times do |i|
    buffer = exchange(random, nil)
    if buffer.nil? || buffer.bytes > 5000
      ok &&= buffer.intact? if buffer
      buffer = Buffer.new(random.next_u.to_u64, random.next_bool)
    end
    ok &&= buffer.intact? if i % 4 == 0
    ok &&= buffer.grow(random.rand(3))
    left = exchange(random, buffer)
    ok &&= left.intact? if left
    if i % 1000 == 0
      GC.collect
      Fiber.yield
    end
  end
  ok
end

done = Channel(Bool).new
{% if flag?(:execution_context) || (!flag?(:preview_mt) && !flag?(:without_mt)) %}
  context = Fiber::ExecutionContext::Parallel.new("workers", 6)
  6.times { |t| context.spawn { done.send(work(t.to_u64, 20_000)) } }
{% else %}
  6.times { |t| spawn { done.send(work(t.to_u64, 20_000)) } }
{% end %}
check("threads", Array.new(6) { done.receive }.all?)
check("left over", SLOTS.all? { |slot| slot.get.try(&.intact?) != false })
