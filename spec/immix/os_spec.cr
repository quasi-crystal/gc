# Control groups.
{% skip_file unless flag?(:linux) %}

require "../spec_helper"

private def quota(content : String) : UInt64
  file = File.tempfile("cpu.max", &.print(content))
  GC::Immix::OS.read_quota(file.path.to_unsafe)
ensure
  file.try &.delete
end

describe GC::Immix::OS do
  it "reads CPU quotas, rounded up" do
    quota("max 100000\n").should eq(UInt64::MAX)
    quota("100000 100000\n").should eq(1)
    quota("150000 100000\n").should eq(2)
    quota("400000 100000\n").should eq(4)
    quota("1000 100000\n").should eq(1)
  end

  it "ignores files it can't read or understand" do
    quota("").should eq(UInt64::MAX)
    quota("100000\n").should eq(UInt64::MAX)
    quota("100000 0\n").should eq(UInt64::MAX)
    GC::Immix::OS.read_quota("/nonexistent/cpu.max".to_unsafe).should eq(UInt64::MAX)
  end

  it "finds the quota of the process" do
    GC::Immix::OS.cpu_quota.should be > 0
  end
end
