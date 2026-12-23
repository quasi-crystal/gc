require "../spec_helper"

describe GC::Immix::AddressTable do
  it "puts, finds and deletes keys, growing as needed" do
    table = GC::Immix::AddressTable(Int32).new
    1000.times { |i| table.put(0x1000_u64 + i * 16, i) }
    table.size.should eq(1000)
    table.has_key?(0x1000_u64 + 16 * 500).should be_true
    table.has_key?(0x1008_u64).should be_false

    table.delete(0x1000_u64 + 16 * 500).should be_true
    table.delete(0x1000_u64 + 16 * 500).should be_false
    table.size.should eq(999)
  end

  it "iterates and deletes while iterating" do
    table = GC::Immix::AddressTable(Int32).new
    100.times { |i| table.put(0x1000_u64 + i * 16, i) }
    seen = 0
    table.each_and_delete do |_, value|
      seen += 1
      value.even?
    end
    seen.should eq(100)
    table.size.should eq(50)
    table.put(0x1000_u64, 7) # reuses a tombstone
    table.size.should eq(51)
  end

  it "reads values at known keys and clears" do
    table = GC::Immix::AddressTable(Int32).new
    table.put(0x1000_u64, 10)
    table.value_at(0x1000_u64).should eq(10)

    table.clear
    table.empty?.should be_true
    table.size.should eq(0)
    table.has_key?(0x1000_u64).should be_false
    table.put(0x1000_u64, 30)
    table.value_at(0x1000_u64).should eq(30)
  end

  # Compares both strategies (visiting the granules of a small range, the slots
  # of a small table) with a plain filter, with unaligned keys and tombstones.
  {4, 300, 5000}.each do |count|
    it "deletes ranges from a table of #{count} keys" do
      random = Random.new(42)
      table = GC::Immix::AddressTable(Int32).new
      keys = Set(UInt64).new
      count.times do |i|
        key = 0x10000_u64 + random.rand(count * 64)
        table.put(key, i)
        keys << key
      end

      200.times do
        start = 0x10000_u64 + random.rand(count * 64)
        size = random.rand(2) == 0 ? random.rand(64).to_u64 : random.rand(count * 8).to_u64
        table.delete_range(start, size)
        keys.reject! { |key| start <= key < start + size }
        table.size.should eq(keys.size)
        keys.all? { |key| table.has_key?(key) }.should be_true

        key = 0x10000_u64 + random.rand(count * 64)
        table.put(key, 0)
        keys << key
      end

      table.delete_range(0x10000_u64, 1_u64 << 40)
      table.empty?.should be_true
    end
  end
end
