require "gc"
require "../../spec/support/filled_spaces"

region = GC::Immix::Region.new
space_size = 64_u64 << 20
unless region.reserve(space_size, GC::Immix::HugeSpace::MIN_CAPACITY)
  puts "setup: wrong"
  exit 1
end
huge = GC::Immix::HugeSpace.new
unless huge.setup(region.base, space_size)
  puts "setup: wrong"
  exit 1
end

size = 2_u64 << 20
slot = huge.alloc(size, false, 0_u64, true)
if slot.null?
  puts "alloc: wrong"
  exit 1
end
start = slot.value.start
Pointer(UInt8).new(start).value = 0x5A_u8
huge.free(slot)
huge.trim(0_u64, true)
huge.trim(0_u64, true)

dirty = slot.value.dirty
puts "dirty after failed discard: #{dirty} #{dirty == size ? "ok" : "wrong"}"
reused = huge.alloc(size, false, 0_u64, true)
if reused.null?
  puts "reused same slot: wrong"
  puts "first byte after cleared allocation: wrong"
  exit 1
end
same_slot = reused == slot
byte = Pointer(UInt8).new(start).value
puts "reused same slot: #{same_slot ? "ok" : "wrong"}"
puts "first byte after cleared allocation: #{byte} #{byte == 0 ? "ok" : "wrong"}"
exit 1 unless dirty == size && same_slot && byte == 0
