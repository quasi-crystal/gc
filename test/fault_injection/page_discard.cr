# Drives private Immix and large object spaces through random allocation,
# aging and discarding, and checks after every round, for any page size:
# - free memory flagged as clean reads as zero when it is reused, and at the end
#   (not in between, because reading makes it resident);
# - live memory is intact;
# - every page (of the system's size) that is free and aged is back with the OS.
require "gc"
require "../../spec/support/filled_spaces"

lib LibC
  fun mincore(address : Void*, length : SizeT, vector : UInt8*) : Int
end

alias Immix = GC::Immix

KERNEL_PAGE = 4096_u64 # what `mincore` counts in, also when emulating
SYSTEM_PAGE = LibC.sysconf(LibC::SC_PAGESIZE).to_u64
SPACE_SIZE  = 64_u64 << 20
ROUNDS      = 60

def filled?(address : UInt8*, size : UInt64, byte : UInt8) : Bool
  Slice.new(address, size).all?(byte)
end

def resident?(address : UInt64, size : UInt64) : Bool
  vector = Bytes.new(size // KERNEL_PAGE)
  raise "mincore" unless LibC.mincore(Pointer(Void).new(address), size, vector) == 0
  vector.any? { |v| v & 1 != 0 }
end

def new_region : UInt8*
  region = Immix::Region.new
  raise "reserve" unless region.reserve(SPACE_SIZE, Immix::HugeSpace::MIN_CAPACITY)
  region.base
end

# Whether a whole page of the system's size in [*start*, *stop*) is resident.
def resident_page?(start : UInt64, stop : UInt64) : Bool
  page = Immix.align_up(start, SYSTEM_PAGE)
  while page + SYSTEM_PAGE <= stop
    return true if resident?(page, SYSTEM_PAGE)
    page += SYSTEM_PAGE
  end
  false
end

def check_blocks(random : Random) : Array(String)
  errors = [] of String
  space = Immix::ImmixSpace.new
  raise "setup" unless space.setup(new_region, SPACE_SIZE)
  block_size = Immix::BLOCK_SIZE.to_u64
  live = {} of UInt32 => UInt8
  discarded = 0

  ROUNDS.times do |round|
    # phases of growing and shrinking, so that blocks stay free long enough
    count = round % 12 < 4 ? random.rand(40) : 0
    count.times do
      block = space.pop_free(false, 0_u64)
      raise "exhausted" if block == 0
      address = space.block_address(block)
      if !space.info(block).value.dirty? && !filled?(address, block_size, 0_u8)
        errors << "clean block not zero"
      end
      space.info(block).value.dirty = true
      space.info(block).value.state = Immix::BlockState::Full
      space.info(block).value.live_granules = 1_u16
      byte = random.rand(1..255).to_u8
      Slice.new(address, block_size).fill(byte)
      live[block] = byte
    end
    live.reject! do |block, _|
      next false unless random.rand(4) == 0
      space.info(block).value.live_granules = 0_u16 # as swept
      true
    end
    space.rebuild_lists(aging: true)

    live.each do |block, byte|
      errors << "live block changed" unless filled?(space.block_address(block), block_size, byte)
    end
    free = 0
    (1_u32...space.high_water).each do |block|
      info = space.info(block).value
      next unless info.state.free?
      free += 1
      address = space.block_address(block)
      next if info.dirty?
      discarded += 1
      if round == ROUNDS - 1 && !filled?(address, block_size, 0_u8)
        errors << "clean block not zero"
      end
    end
    errors << "free count" if free != space.free_blocks

    next if round == ROUNDS - 1
    per_page = Math.max(SYSTEM_PAGE // block_size, 1_u64).to_u32
    (0_u32...space.high_water).step(per_page) do |first|
      blocks = (first...(first + per_page)).reject(0) # block 0 is never used
      next if blocks.empty? || !blocks.all? do |block|
                info = space.info(block).value
                info.state.free? && (!info.dirty? || info.free_age >= Immix::DISCARD_AGE)
              end
      start = space.block_address(first).address
      errors << "free page is resident" if resident_page?(start, start + per_page * block_size)
    end
  end
  errors << "nothing discarded" if discarded == 0
  errors
end

def check_runs(random : Random) : Array(String)
  errors = [] of String
  los = Immix::LargeObjectSpace.new
  raise "setup" unless los.setup(new_region, SPACE_SIZE)
  shift = Immix::PAGE_SHIFT
  live = {} of UInt32 => UInt8
  discarded = 0

  ROUNDS.times do |round|
    count = round % 12 < 4 ? random.rand(60) : 0
    count.times do
      pages = random.rand(5) == 0 ? random.rand(1..200).to_u32 : random.rand(1..20).to_u32
      page = los.alloc(pages, true, 0_u64, clear: true)
      raise "exhausted" if page == 0
      size = pages.to_u64 << shift
      errors << "cleared run not zero" unless filled?(los.page_address(page), size, 0_u8)
      byte = random.rand(1..255).to_u8
      Slice.new(los.page_address(page), size).fill(byte)
      live[page] = byte
    end
    live.reject! { random.rand(4) == 0 }
    live.each_key { |page| los.mark(page) }
    los.sweep
    los.age_free_runs
    los.verify

    live.each do |page, byte|
      errors << "live run changed" unless filled?(los.page_address(page), los.pages(page).to_u64 << shift, byte)
    end
    page = 1_u32
    while page < los.top
      entry = los.entry(page).value
      if entry.kind.free?
        start = los.page_address(page)
        size = entry.count.to_u64 << shift
        if entry.flags & Immix::PageEntry::CLEAN != 0
          discarded += 1
          if round == ROUNDS - 1
            errors << "clean run not zero" unless filled?(start, size, 0_u8)
          elsif resident_page?(start.address, start.address + size)
            errors << "clean run is resident"
          end
        elsif entry.age >= Immix::DISCARD_AGE && entry.count >= Immix::LargeObjectSpace::DISCARD_PAGES
          first = Immix.align_up(start.address, SYSTEM_PAGE)
          errors << "free page not returned" if first + SYSTEM_PAGE <= start.address + size
        end
      end
      page += entry.count
    end
  end
  errors << "nothing discarded" if discarded == 0
  errors
end

puts "page size: #{SYSTEM_PAGE}"
status = 0
{% for name in %w[blocks runs] %}
  errors = check_{{ name.id }}(Random.new(42))
  puts "{{ name.id }}: #{errors.empty? ? "ok" : errors.tally}"
  status = 1 unless errors.empty?
{% end %}
exit status
