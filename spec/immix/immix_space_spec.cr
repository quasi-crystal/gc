require "../spec_helper"

private def new_space(size = 64_u64 << 20)
  region = GC::Immix::Region.new
  region.reserve(size, GC::Immix::BLOCK_SIZE.to_u64).should be_true
  space = GC::Immix::ImmixSpace.new
  space.setup(region.base, size).should be_true
  space
end

# Fills a fresh block per layout with pairs of a kept 16 B object and dead
# objects, then collects; returns the first kept object of each block and
# all dead objects.
private def sweep_pairs(space : GC::Immix::ImmixSpace*, *layouts)
  firsts = [] of UInt8*
  kept = [] of UInt8*
  dead = [] of {UInt8*, UInt64}
  layouts.each do |layout|
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(space, 0).should be_true
    firsts << allocator.try_alloc(0)
    layout.each do |size, pairs|
      pairs.times do
        ptr = allocator.try_alloc(16)
        space.value.record(ptr, 16)
        kept << ptr
        ptr = allocator.try_alloc(size)
        space.value.record(ptr, size)
        dead << {ptr, size}
      end
    end
    allocator.try_alloc(16).null?.should be_true
    allocator.reset
  end

  space.value.prepare_collection
  kept.each do |ptr|
    g = space.value.granule(ptr)
    space.value.mark(g).should be_true
  end
  space.value.sweep.should eq(16_u64 * kept.size)
  {firsts, dead}
end

describe GC::Immix::ImmixSpace do
  it "records objects and resolves interior pointers" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true
    a = allocator.try_alloc(32)
    b = allocator.try_alloc(16)
    space.record(a, 32)
    space.record(b, 16)

    space.find_object(a.address).should eq({space.granule(a).to_i64, space.granule(a).to_i64 + 1})
    space.find_object((a + 31).address).should eq({space.granule(a).to_i64, space.granule(a).to_i64 + 1})
    space.find_object(b.address)[0].should eq(space.granule(b).to_i64)
    space.find_object((b + 16).address)[0].should eq(-1) # free space after b
  end

  it "detects objects covering a queried range and verifies clean bitmaps" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true
    allocator.reset
    base = space.block_address(1_u32)

    space.record(base + 100 * GC::Immix::GRANULE_SIZE, 100_u64 * GC::Immix::GRANULE_SIZE)
    space.no_objects_in_range?(base + 150 * GC::Immix::GRANULE_SIZE, 10_u64 * GC::Immix::GRANULE_SIZE).should be_false
    space.no_objects_in_range?(base + 300 * GC::Immix::GRANULE_SIZE, 10_u64 * GC::Immix::GRANULE_SIZE).should be_true

    space.record(base + 400 * GC::Immix::GRANULE_SIZE, 70_u64 * GC::Immix::GRANULE_SIZE)
    space.no_objects_in_range?(base + 448 * GC::Immix::GRANULE_SIZE, 2_u64 * GC::Immix::GRANULE_SIZE).should be_false
    space.verify
  end

  # The child of a `fork` finds these if another thread was recording, extending
  # or freeing an object (see `ImmixSpace#record`).
  it "ignores and sweeps ends without a start and second ends" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true
    a = allocator.try_alloc(32)
    partial = allocator.try_alloc(64)
    b = allocator.try_alloc(16)
    space.record(a, 32)
    space.record(b, 16)
    last = space.granule(partial) + 3
    space.ends.set(last)     # of `partial`
    space.ends.set(last - 2) # of `a`, being extended

    space.find_object(partial.address)[0].should eq(-1)
    space.find_object((partial + 48).address)[0].should eq(-1)
    space.find_object((a + 16).address).should eq({space.granule(a).to_i64, space.granule(a).to_i64 + 1})
    space.find_object(b.address).should eq({space.granule(b).to_i64, space.granule(b).to_i64})

    allocator.reset
    space.prepare_collection
    space.mark(space.granule(a)).should be_true
    space.mark(space.granule(b)).should be_true
    space.sweep.should eq(48)
    space.ends.set?(last).should be_false
    space.ends.set?(last - 2).should be_false
    space.verify
  end

  it "doesn't extend an object across a block boundary" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true
    allocator.try_alloc(GC::Immix::BLOCK_SIZE.to_u64 - 64).should_not be_nil
    last = allocator.try_alloc(64)
    space.record(last, 64)
    allocator.try_alloc(16).null?.should be_true
    allocator.take_free_block(pointerof(space), 0).should be_true
    allocator.try_alloc(0).should eq(last + 64)
    allocator.try_extend(last, last + 64, 64_u64, clear: false).should be_false
    ptr = allocator.try_alloc(32)
    allocator.try_extend(ptr, ptr + 32, 32_u64, clear: false).should be_true
  end

  it "sweeps unmarked objects and reuses the gaps between live objects" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true

    objects = Array.new(GC::Immix::BLOCK_SIZE // 128) do
      ptr = allocator.try_alloc(128)
      space.record(ptr, 128)
      ptr
    end
    allocator.reset

    space.prepare_collection
    objects.each_with_index do |ptr, i|
      next if i.odd?
      g = space.granule(ptr)
      space.mark(g).should be_true
    end
    space.sweep.should eq(128_u64 * 128)

    space.find_object(objects[0].address)[0].should be >= 0
    space.find_object(objects[1].address)[0].should eq(-1)

    allocator.take_recyclable_block(pointerof(space), 16_u64).should eq(128_u64 * 128)
    allocator.next_hole_in_block(pointerof(space)).should be_true
    hole = allocator.try_alloc(128)
    hole.should eq(objects[1])
    Slice.new(hole, 128).all?(&.zero?).should be_true
  end

  it "computes the granules covered by objects, across bitmap words" do
    # objects at granules 0..0, 3..5, 62..66 and 127..127 of a two-word map
    starts = [1_u64 | (1_u64 << 3) | (1_u64 << 62), 1_u64 << 63]
    ends = [1_u64 | (1_u64 << 5), (1_u64 << 2) | (1_u64 << 63)]
    carry = inside = 0_u64
    covered = starts.zip(ends).map do |s, e|
      GC::Immix::ImmixSpace.covered(s, e, pointerof(carry), pointerof(inside))
    end
    expected = Array.new(128) { |i| i == 0 || (3..5).includes?(i) || (62..66).includes?(i) || i == 127 }
    Array.new(128) { |i| covered[i // 64].bit(i % 64) == 1 }.should eq(expected)
  end

  it "finds the ends of live objects, across bitmap words" do
    # objects at granules 0..0, 3..5, 7..7, 10..61, 62..66, 70..70 and
    # 127..127 of a two-word map; 3..5, 7..7, 62..66 and 127..127 are live
    objects = [{0, 0}, {3, 5}, {7, 7}, {10, 61}, {62, 66}, {70, 70}, {127, 127}]
    live = [{3, 5}, {7, 7}, {62, 66}, {127, 127}]
    words = ->(granules : Array(Int32)) do
      w = [0_u64, 0_u64]
      granules.each { |g| w[g // 64] |= 1_u64 << (g % 64) }
      w
    end
    live_starts = words.call(live.map(&.[0]))
    ends = words.call(objects.map(&.[1]))
    open = 0_u64
    result = live_starts.zip(ends).map do |s, e|
      GC::Immix::ImmixSpace.live_ends(s, e, pointerof(open))
    end
    result.should eq(words.call(live.map(&.[1])))
    open.should eq(0)
  end

  it "keeps the extents of live objects spanning bitmap words" do
    space = new_space
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_free_block(pointerof(space), 0).should be_true
    sizes = [16_u64, 1008_u64, 48_u64, 2048_u64, 16_u64, 4096_u64, 32_u64]
    objects = sizes.map do |size|
      ptr = allocator.try_alloc(size)
      space.record(ptr, size)
      {ptr, size}
    end
    allocator.reset

    space.prepare_collection
    objects.each_with_index do |(ptr, _), i|
      space.mark(space.granule(ptr)).should be_true if i.odd?
    end
    space.sweep.should eq(1008_u64 + 2048 + 4096)
    objects.each_with_index do |(ptr, size), i|
      g = space.granule(ptr).to_i64
      expected = i.odd? ? {g, g + (size >> 4) - 1} : {-1_i64, -1_i64}
      space.find_object((ptr + size - 1).address).should eq(expected)
    end
  end

  it "reuses small gaps between live objects" do
    space = new_space
    # 256 gaps of 48 B, then 64 of 240 B (enough to recycle the block)
    kept, dead = sweep_pairs(pointerof(space), { {48_u64, 256}, {240_u64, 64} })

    block = space.granule(kept[0]) >> 11
    space.info(block.to_u32).value.state.recyclable?.should be_true
    allocator = GC::Immix::Allocator.new(false)
    allocator.take_recyclable_block(pointerof(space), 16_u64).should eq(48_u64 * 256 + 240_u64 * 64)
    dead.each do |ptr, size|
      allocator.next_hole_in_block(pointerof(space)).should be_true
      allocator.try_alloc(size).should eq(ptr)
      space.record(ptr, size)
    end
    allocator.next_hole_in_block(pointerof(space)).should be_false
    space.next_hole(block.to_u32, 0_u32, 2_u32)[0].should eq(GC::Immix::GRANULES_PER_BLOCK)
  end

  it "only hands out recycled blocks with a hole that fits the request" do
    space = new_space
    # 512 gaps of 48 B (3 granules): hole class 2
    kept, _ = sweep_pairs(pointerof(space), { {48_u64, 512} })
    block = (space.granule(kept[0]) >> 11).to_u32
    space.info(block).value.state.recyclable?.should be_true
    space.info(block).value.hole_class.should eq(2)
    space.pop_recyclable(false, 8).should eq(0)
    space.pop_recyclable(false, 3).should eq(0)
    space.pop_recyclable(true, 2).should eq(0)
    space.pop_recyclable(false, 2).should eq(block)
  end

  it "prefers recycled blocks with the tightest hole class" do
    space = new_space
    firsts, _ = sweep_pairs(pointerof(space), { {240_u64, 128} }, { {48_u64, 512} })
    large_block = (space.granule(firsts[0]) >> 11).to_u32
    small_block = (space.granule(firsts[1]) >> 11).to_u32
    space.info(large_block).value.hole_class.should eq(0)
    space.pop_recyclable(false, 1).should eq(small_block)
    space.pop_recyclable(false, 1).should eq(large_block)
  end

  it "finds the holes of random blocks" do
    space = new_space
    rng = Random.new(7)
    100.times do |i|
      block = (1 + i).to_u32
      free = Array.new(GC::Immix::GRANULES_PER_BLOCK, true)
      g = 0
      max = [3, 20, 200].sample(rng) # some gaps and objects span bitmap words
      while g < GC::Immix::GRANULES_PER_BLOCK
        g += rng.rand(max) if rng.rand(3) == 0
        size = Math.min(1 + rng.rand(max), GC::Immix::GRANULES_PER_BLOCK - g)
        break if size <= 0
        space.record(space.block_address(block) + g * GC::Immix::GRANULE_SIZE, size.to_u64 * GC::Immix::GRANULE_SIZE)
        size.times { |j| free[g + j] = false }
        g += size
      end

      expected = [] of {Int32, Int32}
      free.each_with_index do |f, j|
        next unless f
        if (last = expected.last?) && last[1] == j
          expected[-1] = {last[0], j + 1}
        else
          expected << {j, j + 1}
        end
      end
      {1, 2, 8}.each do |min|
        found = [] of {Int32, Int32}
        from = 0_u32
        while (hole = space.next_hole(block, from, min.to_u32))[0] < GC::Immix::GRANULES_PER_BLOCK
          found << {hole[0].to_i, hole[1].to_i}
          from = hole[1]
        end
        found.should eq(expected.select { |first, stop| stop - first >= min })
      end
      # from the middle of a hole
      first, stop = expected.max_by? { |f, s| s - f } || {0, 0}
      if stop - first >= 4
        space.next_hole(block, first.to_u32 + 2, 1_u32).should eq({first.to_u32 + 2, stop.to_u32})
      end
    end
  end

  it "frees blocks without live objects" do
    space = new_space
    allocator = GC::Immix::Allocator.new(true)
    allocator.take_free_block(pointerof(space), 0).should be_true
    space.record(allocator.try_alloc(64), 64)
    allocator.reset
    free_before = space.free_blocks
    space.prepare_collection
    space.sweep.should eq(0)
    space.free_blocks.should eq(free_before + 1)
  end

  it "returns blocks that stay free to the OS and reuses resident ones first" do
    space = new_space
    allocator = GC::Immix::Allocator.new(true)
    allocator.take_free_block(pointerof(space), 0).should be_true
    ptr = allocator.try_alloc(64)
    space.record(ptr, 64)
    ptr.value = 42_u8
    block = (space.granule(ptr) >> 11).to_u32
    allocator.reset

    (GC::Immix::DISCARD_AGE + 1).times do |i|
      space.info(block).value.dirty?.should be_true
      space.prepare_collection
      space.sweep
    end
    space.info(block).value.dirty?.should be_false
    GC::Immix::OS.recommit(space.block_address(block), GC::Immix::BLOCK_SIZE.to_u64).should be_true
    ptr.value.should eq(0)

    other = space.pop_free(false, 0)
    space.info(other).value.dirty = true
    space.prepare_collection
    space.sweep
    space.pop_free(false, 0).should eq(other)
  end

  it "returns free blocks and the holes of sparse ones at once if asked to" do
    space = new_space
    allocator = GC::Immix::Allocator.new(true)
    dead, sparse = Array.new(2) do
      allocator.take_free_block(pointerof(space), 0).should be_true
      ptr = allocator.try_alloc(64)
      space.record(ptr, 64)
      Slice.new(space.block_address((space.granule(ptr) >> 11).to_u32), GC::Immix::BLOCK_SIZE).fill(42_u8)
      ptr
    end
    allocator.reset
    space.prepare_collection
    space.mark(space.granule(sparse))
    (1_u32...space.high_water).each { |block| space.sweep_block(block) }
    space.rebuild_lists(aging: false, release: true)

    space.info((space.granule(dead) >> 11).to_u32).value.dirty?.should be_false
    GC::Immix::OS.recommit(space.block_address((space.granule(dead) >> 11).to_u32), GC::Immix::BLOCK_SIZE.to_u64).should be_true
    dead.value.should eq(0)
    Slice.new(sparse, 64).all?(42_u8).should be_true
    (sparse + 16384).value.should eq(0) unless GC::Immix::OS::DECOMMITS # (undefined there)
    # its holes don't read as zero all over
    space.info((space.granule(sparse) >> 11).to_u32).value.dirty?.should be_true
  end

  it "keeps the kernel from filling up huge pages that are partly discarded" do
    size = 64_u64 << 20
    region = GC::Immix::Region.new
    region.reserve(size, GC::Immix::HUGE_PAGE_SIZE.to_u64).should be_true
    space = GC::Immix::ImmixSpace.new
    space.setup(region.base, size, huge_pages: true).should be_true

    # one object per block, in the first huge page that is asked for and the next
    first = (GC::Immix::HUGE_PAGE_START // GC::Immix::BLOCK_SIZE).to_u32
    per_page = GC::Immix::BLOCKS_PER_HUGE_PAGE
    objects = Hash(UInt32, UInt64).new
    until objects.size == first + per_page * 2 - 1
      block = space.pop_free(true, 0)
      space.record(space.block_address(block), 8192)
      objects[block] = space.granule(space.block_address(block))
    end
    collect = ->(kept : Array(UInt32)) do
      space.prepare_collection
      kept.each { |block| space.mark(objects[block]) }
      space.sweep
    end

    # all but one block of the first of them, and all of the second
    (GC::Immix::DISCARD_AGE + 1).times { collect.call([first + 1]) }
    space.info(first).value.small_pages?.should be_true
    space.info(first + per_page).value.small_pages?.should be_false
    # never for the huge pages that aren't asked for
    space.info(0).value.small_pages?.should be_false

    # until all its blocks are used again
    used = [first + 1]
    until used.size == per_page - 1
      block = space.pop_free(true, 0)
      space.record(space.block_address(block), 8192)
      used << block if first <= block < first + per_page
    end
    collect.call(used)
    space.info(first).value.small_pages?.should be_true
    until used.size == per_page
      block = space.pop_free(true, 0)
      space.record(space.block_address(block), 8192)
      used << block if first <= block < first + per_page
    end
    # (the one that was never empty has holes that were given back)
    until space.pop_recyclable(true, 1) == 0
    end
    collect.call(used)
    space.info(first).value.small_pages?.should be_false
  end

  it "returns the pages in the holes of sparse blocks that stay unused to the OS" do
    space = new_space
    # 16 B kept, 16 KiB dead, 16 B kept, the rest dead; and a fuller block
    # with only 12 KiB dead
    kept = [] of UInt8*
    dead = [] of UInt8*
    [{16384_u64, 0_u64}, {12288_u64, 20000_u64}].each do |hole, live|
      allocator = GC::Immix::Allocator.new(true)
      allocator.take_free_block(pointerof(space), 0).should be_true
      [16_u64, hole, live &+ 16, GC::Immix::BLOCK_SIZE.to_u64 &- hole &- live &- 32].each_with_index do |size, i|
        ptr = allocator.try_alloc(size)
        ptr.null?.should be_false
        space.record(ptr, size)
        Slice.new(ptr, size).fill(0x5a_u8)
        (i.even? ? kept : dead) << ptr
      end
      allocator.reset
    end

    sweep = -> do
      space.prepare_collection
      kept.each { |ptr| space.mark(space.granule(ptr)) }
      space.sweep
    end
    sweep.call
    sparse, fuller = kept[0], kept[2]
    page = GC::Immix::OS.page_size
    # a debug build poisons the holes in every sweep
    resident = {{ flag?(:gc_debug) ? 0xa5_u8 : 0x5a_u8 }}
    (GC::Immix::DISCARD_AGE - 1).times do
      sweep.call
      (sparse + page).value.should eq(resident)
    end
    sweep.call
    if page < 16384 && !GC::Immix::OS::DECOMMITS # (undefined there)
      (sparse + page).value.should eq(0)
      (sparse + 16 + 16384 + page).value.should eq(0)
    end
    # nothing but whole pages of the holes is given back
    kept.each { |ptr| ptr.value.should eq(0x5a) }
    (sparse + 16).value.should eq(resident)
    (fuller + page).value.should eq(resident)

    # an allocator that takes the block clears what it hands out
    allocator = GC::Immix::Allocator.new(true)
    allocator.take_recyclable_block(pointerof(space), 16).should_not eq(0)
    allocator.next_hole_in_block(pointerof(space)).should be_true
    ptr = allocator.try_alloc(8192, clear: true)
    Slice.new(ptr, 8192).all?(&.zero?).should be_true
  end
end

describe GC::Immix::ThreadState do
  it "keeps each allocator in a cache line of its own" do
    sizeof(GC::Immix::Allocator).should eq(64)
    {% unless GC::Immix::Threads.has_constant?(:STATE_ALIGNMENT) %}
      # followed by the stdlib's 8-byte `Thread.current_thread`
      ((sizeof(GC::Immix::ThreadState) + 8) % 64).should eq(0)
    {% end %}
    state = GC::Immix::ThreadState.new
    (state.allocator(true).address - state.allocator(false).address).should eq(64)
  end
end

describe GC::Immix::HoleCounter do
  it "knows the hole classes" do
    GC::Immix::MIN_HOLE_GRANULES.should eq(2)
    (0...GC::Immix::HOLE_CLASSES).map { |c| GC::Immix.hole_class_granules(c) }.should eq([8, 4, 2])
  end

  it "counts like a walk over the granules" do
    rng = Random.new(5)
    500.times do |round|
      granules = Array(Bool).new
      while granules.size < 2048
        length = rng.rand(2) == 0 ? rng.rand(1..4) : rng.rand(1..(round % 5 == 0 ? 300 : 12))
        free = rng.rand(2) == 0
        length.times { granules << free if granules.size < 2048 }
      end
      counter = GC::Immix::HoleCounter.new
      granules.each_slice(64) do |bits|
        word = 0_u64
        bits.each_with_index { |free, i| word |= 1_u64 << i if free }
        counter.add(word)
      end
      runs = granules.chunks(&.itself).select(&.[0]).map(&.[1].size)
      counter.free.should eq(runs.sum)
      counter.granules.should eq(runs.select { |size| size >= 2 }.sum)
      largest = runs.max
      counter.hole_class.should eq(largest >= 8 ? 0 : largest >= 4 ? 1 : 2) if largest >= 2
    end
  end
end

describe GC::Immix::BlockInfo do
  it "stays small" do
    sizeof(GC::Immix::BlockInfo).should eq(16)
  end
end
