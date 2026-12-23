require "../spec_helper"

describe GC::Immix::Atomics do
  it "adds, subtracts and loads through a pointer" do
    value = 10_u64
    GC::Immix::Atomics.add(pointerof(value), 5_u64).should eq(10_u64)
    GC::Immix::Atomics.sub(pointerof(value), 3_u64).should eq(15_u64)
    GC::Immix::Atomics.load(pointerof(value)).should eq(12_u64)
  end
end
