require "../spec_helper"
require "../support/filled_spaces"

private def new_los(size = 64_u64 << 20, huge_pages = false)
  region = GC::Immix::Region.new
  region.reserve(size, GC::Immix::HUGE_PAGE_SIZE.to_u64).should be_true
  los = GC::Immix::LargeObjectSpace.new
  los.setup(region.base, size, huge_pages).should be_true
  los
end

describe GC::Immix::LargeObjectSpace do
  it "allocates zeroed, page-aligned objects and resolves interior pointers" do
    los = new_los
    a = los.alloc(3, false, 0)
    b = los.alloc(5, false, 0)
    a.should eq(1) # page 0 is never used
    b.should eq(4)
    address = los.page_address(b)
    Slice.new(address, 5 * 4096).all?(&.zero?).should be_true
    los.find_object((address + 3 * 4096 + 17).address).should eq(b)
    los.find_object(address.address - 1).should eq(a)
    los.find_object((address + 5 * 4096).address).should eq(0)
  end

  it "reuses and coalesces freed runs" do
    los = new_los
    a = los.alloc(4, false, 0)
    b = los.alloc(4, false, 0)
    c = los.alloc(4, false, 0)
    los.alloc(1, false, 0) # keeps the top above c
    los.free(a)
    los.free(c)
    los.free(b) # coalesces a, b and c
    los.alloc(12, false, 0).should eq(a)
    los.find_object(los.page_address(b).address).should eq(a)
  end

  it "does not resolve pointers into freed objects" do
    los = new_los
    a = los.alloc(4, false, 0)
    los.alloc(1, false, 0)
    los.free(a)
    los.find_object((los.page_address(a) + 4096 * 2).address).should eq(0)
  end

  it "zeroes reused memory for pointerful objects" do
    los = new_los
    a = los.alloc(2, true, 0)
    los.alloc(1, false, 0)
    los.page_address(a).clear(8192)
    los.page_address(a).value = 42
    los.free(a)
    b = los.alloc(2, false, 0)
    b.should eq(a)
    los.page_address(b).value.should eq(0)
  end

  it "grows objects in place" do
    los = new_los
    a = los.alloc(2, false, 0)
    los.grow(a, 6, 0).should be_true # at the top
    b = los.alloc(2, false, 0)
    los.grow(a, 7, 0).should be_false # b is in the way
    los.free(b)
    los.grow(a, 8, 0).should be_true # into the freed run
    los.pages(a).should eq(8)
  end

  it "uses a free run at the top before extending the top" do
    los = new_los
    a = los.alloc(2, false, 0)
    b = los.alloc(3, false, 0)
    los.free(b) # dirty, so it stays a free run at the top
    c = los.alloc(5, false, 0)
    c.should eq(b)
    los.free(c)
    los.grow(a, 9, 0).should be_true # through the free run and beyond
    los.pages(a).should eq(9)
    los.top.should eq(10)
    los.verify
  end

  it "sweeps unmarked objects" do
    los = new_los
    a = los.alloc(2, false, 0)
    b = los.alloc(2, false, 0)
    los.mark(b).should be_true
    los.mark(b).should be_false
    los.sweep.should eq(2_u64 * 4096)
    los.find_object(los.page_address(a).address).should eq(0)
    los.find_object(los.page_address(b).address).should eq(b)
    los.marked?(b).should be_false
  end

  it "sweeps past a dead object that coalesces with the following free run" do
    los = new_los
    a = los.alloc(3, false, 0)
    b = los.alloc(1, false, 0)
    c = los.alloc(2, false, 0)
    d = los.alloc(2, false, 0)
    los.free(b) # free run of 1 page between a and c
    los.mark(c)
    los.mark(d)
    # freeing a merges it with b's run: the walk must not mistake the merged
    # run's tail (b's page) for a run start and skip c
    los.sweep.should eq(4_u64 * 4096)
    los.marked?(c).should be_false
    los.marked?(d).should be_false
    los.find_object(los.page_address(a).address).should eq(0)
    los.alloc(4, false, 0).should eq(a)
  end

  it "takes a free run that is about as long as needed" do
    los = new_los
    tight = los.alloc(40, false, 0)
    los.alloc(1, false, 0)
    long = los.alloc(60, false, 0)
    los.alloc(1, false, 0)
    los.free(tight)
    los.free(long)
    los.alloc(37, true, 0).should eq(tight)
    los.alloc(37, true, 0).should eq(long)
    los.verify
  end

  it "returns free runs at once if asked to" do
    los = new_los
    a = los.alloc(16, false, 0)
    los.alloc(1, false, 0)
    los.page_address(a).value = 42_u8
    los.free(a)
    los.age_free_runs
    los.page_address(a).value.should_not eq(0)
    los.age_free_runs(release: true)
    los.page_address(a).value.should eq(0)
    los.verify
  end

  it "requests huge pages only around big objects" do
    los = new_los(huge_pages: true)
    per_page = GC::Immix::LargeObjectSpace::PAGES_PER_HUGE_PAGE
    big = GC::Immix::LargeObjectSpace::HUGE_PAGE_OBJECT_PAGES
    first = (GC::Immix::HUGE_PAGE_START >> GC::Immix::PAGE_SHIFT).to_u32
    los.alloc(big, false, 0) # before the first huge page
    while los.top < first + 2 * per_page - 1
      los.alloc(1, false, 0)
    end
    (0...4).map { |i| los.entry(first + i * per_page).value.huge? }.should eq([false] * 4)
    page = los.alloc(big, false, 0) # in the second and the third
    page.should eq(first + 2 * per_page - 1)
    (0...4).map { |i| los.entry(first + i * per_page).value.huge? }.should eq([false, true, true, false])
    los.alloc(big - 1, false, 0)
    small = los.top - big + 1
    until los.top > first + 3 * per_page
      small = los.alloc(1, false, 0)
    end
    los.entry(first + 3 * per_page).value.huge?.should be_false
    los.grow(small, big, 0).should be_true
    los.entry(first + 3 * per_page).value.huge?.should be_true
  end

  it "respects the committed memory limit" do
    los = new_los
    los.alloc(1000, false, 100_u64 * 4096).should eq(0)
  end
end
