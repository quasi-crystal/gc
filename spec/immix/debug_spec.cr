require "../spec_helper"

private def format(message : String, *args) : String
  values = [] of UInt64
  args.each do |arg|
    values << case arg
    in Int     then arg.to_u64!
    in String  then arg.to_unsafe.address
    in Pointer then arg.address
    end
  end
  values << 0_u64
  buffer = Bytes.new(GC::Immix::Debug::MESSAGE_SIZE)
  size = GC::Immix::Debug.format(buffer.to_unsafe, message.to_unsafe, values.to_unsafe)
  String.new(buffer[0, size])
end

describe GC::Immix::Debug do
  it "formats messages like printf" do
    format("no values, 100%%\n").should eq("no values, 100%\n")
    format("%d %d %lld", 0, -12, Int64::MIN).should eq("0 -12 -9223372036854775808")
    format("%u %llu %zu", -1, UInt64::MAX, 4096_u64).should eq("4294967295 18446744073709551615 4096")
    format("0x%llx %x %p", 0xdeadbeef00_u64, 255, Pointer(Void).new(0xabc_u64)).should eq("0xdeadbeef00 ff 0xabc")
    format("[%s] [%s]", "text", "").should eq("[text] []")
  end

  it "cuts long messages" do
    long = "x" * 2000
    format("%s", long).should eq("x" * 1024)
    format(long).should eq("x" * 1024)
    format("#{"x" * 1020}%llu", UInt64::MAX).should eq("#{"x" * 1020}1844")
    format("half %").should eq("half ")
  end
end
