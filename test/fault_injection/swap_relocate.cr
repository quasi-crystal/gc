require "gc"
require "../../spec/support/filled_spaces"

region = GC::Immix::Region.new
space_size = 64_u64 << 30
unless region.reserve(space_size, GC::Immix::HugeSpace::MIN_CAPACITY)
  puts "setup: wrong"
  exit 1
end
huge = GC::Immix::HugeSpace.new
unless huge.setup(region.base, space_size)
  puts "setup: wrong"
  exit 1
end

mib = ->(n : UInt64) { n << 20 }
a = huge.alloc(mib.call(2_u64), false, 0_u64, true)
big = huge.alloc(mib.call(16_u64), false, 0_u64, true)
if a.null? || big.null?
  puts "alloc: wrong"
  exit 1
end
Pointer(UInt8).new(a.value.start).value = 5_u8
Pointer(UInt8).new(big.value.start).value = 7_u8
huge.free(big)
old = a.value.start
b = huge.move(a, mib.call(8_u64), 0_u64)
if b.null?
  puts "relocate: wrong"
  exit 1
end

prefix = Pointer(UInt8).new(b.value.start).value
growth = Pointer(UInt8).new(b.value.start &+ mib.call(2_u64)).value
old_released = huge.find(old).null?
puts "relocate: ok"
puts "prefix: #{prefix} #{prefix == 5 ? "ok" : "wrong"}"
puts "growth: #{growth} #{growth == 0 ? "ok" : "wrong"}"
puts "old slot released: #{old_released ? "ok" : "wrong"}"
huge.verify
puts "verify ok"
exit 1 unless prefix == 5 && growth == 0 && old_released
