require "../spec_helper"

{% unless flag?(:win32) || flag?(:darwin) %}
  private class Static
    @@variable = uninitialized Int64

    def self.address : UInt64
      pointerof(@@variable).address
    end
  end

  describe GC::Immix::Roots do
    # If this fails, all still works, but every allocation takes a slower path.
    it "tells whether static data belongs to the executable" do
      GC::Immix::Roots.in_executable?(Static.address).should be_true
      GC::Immix::Roots.in_executable?(LibC.malloc(1).address).should be_false
    end
  end
{% end %}
