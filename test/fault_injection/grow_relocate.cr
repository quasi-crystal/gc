# Objects that move, grow and move again: they then span several mappings,
# which `mremap` rejects before Linux 6.17. Contents and accounting must
# survive, whether the pages move, some fail to, or all are copied.
require "gc"
require "../../spec/support/filled_spaces"

MIB = 1_u64 << 20

struct Checker
  @huge : GC::Immix::HugeSpace*
  getter ok = true

  def initialize(@huge)
  end

  def alloc(size : UInt64) : GC::Immix::HugeSlot*
    s = @huge.value.alloc(size, false, 0_u64, true)
    abort "alloc: wrong" if s.null?
    s
  end

  # A different word in each page.
  def fill(s : GC::Immix::HugeSlot*, from : UInt64 = 0_u64) : Nil
    from.step(to: s.value.size, by: 4096_u64, exclusive: true) { |i| word(s, i).value = i + 1 }
  end

  def move(s : GC::Immix::HugeSlot*, size : UInt64, label : String) : GC::Immix::HugeSlot*
    old = s.value.size
    target = @huge.value.move(s, size, 0_u64)
    abort "#{label}: wrong" if target.null?
    kept = (0_u64...old).step(4096).all? { |i| word(target, i).value == i + 1 }
    zeroed = (old...size).step(4096).all? { |i| word(target, i).value == 0 }
    @huge.value.verify
    # what a slot doesn't count as dirty must read as zero: it is not cleared
    clean = zero_past_dirty?(s) && zero_past_dirty?(target)
    puts "#{label}: contents #{result(kept)}, growth #{result(zeroed)}, slots #{result(clean)}"
    fill(target, old)
    target
  end

  private def zero_past_dirty?(s) : Bool
    (s.value.dirty...s.value.committed).step(4096).all? { |i| word(s, i).value == 0 }
  end

  private def result(ok : Bool) : String
    @ok = false unless ok
    ok ? "ok" : "wrong"
  end

  private def word(s, offset : UInt64) : UInt64*
    Pointer(UInt64).new(s.value.start + offset)
  end
end

region = GC::Immix::Region.new
space_size = 16_u64 << 30
abort "setup: wrong" unless region.reserve(space_size, GC::Immix::HugeSpace::MIN_CAPACITY)
huge = GC::Immix::HugeSpace.new
abort "setup: wrong" unless huge.setup(region.base, space_size)
checker = Checker.new(pointerof(huge))

# into new slots: the pages move
s = checker.alloc(MIB * 2)
checker.fill(s)
s = checker.move(s, MIB * 10, "first move")
s = checker.move(s, MIB * 42, "second move")
s = checker.move(s, MIB * 50, "third move")

# into resident slots: the pages are exchanged. The object left mappings of
# its own in the slots it was in.
others = {42, 10}.map { |size| checker.alloc(MIB * size).tap { |o| checker.fill(o) } }
others.each { |o| huge.free(o) }
t = checker.alloc(MIB * 2)
checker.fill(t)
t = checker.move(t, MIB * 6, "first exchange")
t = checker.move(t, MIB * 12, "second exchange")
t = checker.move(t, MIB * 14, "third exchange")
exit 1 unless checker.ok
