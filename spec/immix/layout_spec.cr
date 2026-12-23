require "../spec_helper"

private GIB       = 1_u64 << 30
private TIB       = 1_u64 << 40
private UNLIMITED = UInt64::MAX

private def gib(n) : UInt64
  GIB * n
end

private def plan(available : UInt64, *, space = 0_u64, huge = 0_u64, markers = 8_u64, markers_set = false, physical : UInt64? = nil)
  GC::Immix::Layout.plan(space, huge, markers, markers_set, available, physical || gib(16))
end

describe GC::Immix::Layout do
  it "reserves generously without a limit" do
    layout = plan(UNLIMITED)
    layout.space_size.should eq(gib(32))
    layout.huge_size.should eq(TIB * 4)
    layout.stack_size.should eq(gib(4))
    layout.markers.should eq(8)
  end

  it "lets the spaces grow with the physical memory" do
    plan(UNLIMITED, physical: gib(256)).space_size.should eq(gib(256))
    plan(UNLIMITED, physical: gib(256) - 4096).space_size.should eq(gib(256))
    plan(UNLIMITED, physical: 0_u64).space_size.should eq(gib(32))
    plan(UNLIMITED, physical: UInt64::MAX).space_size.should eq(GC::Immix::MAX_SPACE_SIZE)
  end

  it "fits everything into a limit, leaving room for the program" do
    [200_u64 << 20, 500_u64 << 20, GIB, gib(2), gib(4), gib(16), gib(100), TIB, (TIB * 100)].each do |available|
      layout = plan(available)
      layout.reservation_bytes.should be <= available - Math.min(available // 4, gib(16))
      layout.space_size.divisible_by?(GC::Immix::SPACE_ALIGNMENT).should be_true
      layout.huge_size.divisible_by?(GC::Immix::HUGE_SPACE_ALIGNMENT).should be_true
      layout.stack_size.divisible_by?(2 << 20).should be_true
    end
  end

  it "drops the huge space, and markers, under small limits" do
    small = plan(GIB)
    small.huge_size.should eq(0)
    small.markers.should eq(4)
    small.space_size.should be >= 128_u64 << 20

    large = plan(gib(100))
    large.space_size.should eq(gib(32))
    large.huge_size.should be >= gib(4)
    large.markers.should eq(8)

    plan(GIB, markers_set: true).markers.should eq(8)
  end

  it "takes explicit sizes as they are" do
    layout = plan(GIB, space: gib(64), huge: (TIB * 8))
    layout.space_size.should eq(gib(64))
    layout.huge_size.should eq((TIB * 8))

    layout = plan(gib(16), space: GIB)
    layout.space_size.should eq(GIB)
    layout.huge_size.should be >= gib(4)
    layout = plan(gib(16), huge: gib(2))
    layout.huge_size.should eq(gib(2))
    layout.space_size.should be > gib(2)
  end

  it "doesn't wrap around for absurd sizes" do
    plan(UNLIMITED, huge: UInt64::MAX - GIB + 1).reservation_bytes.should eq(UInt64::MAX)
  end

  it "shrinks what it derived, the huge space first" do
    layout = plan(UNLIMITED)
    while layout.huge_size > layout.space_size
      layout.shrink.should be_true
      layout.space_size.should eq(gib(32))
    end
    while layout.shrink
    end
    layout.space_size.should eq(16_u64 << 20)
    layout.huge_size.should eq(0)
    layout.stack_size.should eq(2_u64 << 20)
  end

  it "never shrinks explicit sizes" do
    layout = plan(UNLIMITED, space: GIB, huge: gib(2))
    while layout.shrink
    end
    layout.space_size.should eq(GIB)
    layout.huge_size.should eq(gib(2))
  end
end
