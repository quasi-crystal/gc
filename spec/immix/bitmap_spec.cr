require "../spec_helper"

private def bitmap(words = 8)
  GC::Immix::Bitmap.new(Pointer(UInt64).malloc(words))
end

describe GC::Immix::Bitmap do
  it "sets, tests and clears bits" do
    map = bitmap
    map.set(0_u64)
    map.set(63_u64)
    map.set(64_u64)
    map.set?(0_u64).should be_true
    map.set?(1_u64).should be_false
    map[0_u64].should eq(1_u64 | (1_u64 << 63))
    map[1_u64].should eq(1_u64)
    map.clear(63_u64)
    map.set?(63_u64).should be_false
  end

  it "finds the previous set bit within bounds" do
    map = bitmap
    map.set(5_u64)
    map.set(130_u64)
    map.find_prev(130_u64, 0_u64).should eq(130)
    map.find_prev(129_u64, 0_u64).should eq(5)
    map.find_prev(300_u64, 0_u64).should eq(130)
    map.find_prev(129_u64, 6_u64).should eq(-1)
    map.find_prev(4_u64, 0_u64).should eq(-1)
  end

  it "finds the next set bit within bounds" do
    map = bitmap
    map.set(5_u64)
    map.set(200_u64)
    map.find_next(0_u64, 512_u64).should eq(5)
    map.find_next(5_u64, 512_u64).should eq(5)
    map.find_next(6_u64, 512_u64).should eq(200)
    map.find_next(6_u64, 200_u64).should eq(-1)
    map.find_next(201_u64, 512_u64).should eq(-1)
  end
end

describe "GC::Immix::Bitmap with a stride" do
  it "interleaves words" do
    words = Pointer(UInt64).malloc(16)
    a = GC::Immix::Bitmap.new(words, 2)
    b = GC::Immix::Bitmap.new(words + 1, 2)
    a.set(65_u64)
    b.set(0_u64)
    words[4].should eq(2_u64)
    words[1].should eq(1_u64)
    a.find_next(0_u64, 256_u64).should eq(65)
    b.find_prev(200_u64, 0_u64).should eq(0)
  end
end
