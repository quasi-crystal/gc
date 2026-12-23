# Finalizer dependency ordering and resurrection. Exact collection-round
# latency is tested separately; stress collections may legitimately advance it.

IMMIX = {{ GC.has_constant?(:Immix) }}

def check_finalizers(condition : Bool) : Nil
  raise "finalizer dependency check failed" if IMMIX && !condition
end

def clear_dead_stack : Nil
  {% if GC.has_constant?(:Immix) %}
    GC::Immix::Roots.clear_stack
  {% end %}
  nil
end

def collect_clean : Nil
  clear_dead_stack
  GC.collect
  clear_dead_stack
  nil
end

# A stale word on some stack may keep an object alive, so there are several of
# each kind, and not all of them have to be finalized.
COPIES = 16

# At least half were finalized, and none twice.
def finalized?(counts : Array(Int32)) : Bool
  counts.all?(&.<=(1)) && counts.count(1) >= COPIES // 2
end

class ResB
  class_getter counts = Array(Int32).new(COPIES, 0)

  def initialize(@index : Int32)
  end

  def finalize
    ResB.counts[@index] += 1
    nil
  end
end

class ResA
  class_getter saved = Array(ResA?).new(COPIES, nil)
  class_getter counts = Array(Int32).new(COPIES, 0)

  def initialize(@index : Int32, @b : ResB)
  end

  def finalize
    ResA.counts[@index] += 1
    ResA.saved[@index] = self
    nil
  end
end

@[NoInline]
def resurrection_phase : Nil
  Thread.new do
    COPIES.times { |i| ResA.new(i, ResB.new(i)) }
    nil
  end.join
  collect_clean
  check_finalizers(finalized?(ResA.counts))
  check_finalizers(ResB.counts.all?(0)) # reachable through a (resurrected) ResA
  ResA.saved.fill(nil)
  4.times { collect_clean }
  check_finalizers(finalized?(ResB.counts))
  collect_clean
  check_finalizers(finalized?(ResB.counts))
  nil
end

resurrection_phase

class ChainC
  class_getter counts = Array(Int32).new(COPIES, 0)

  def initialize(@index : Int32)
  end

  def finalize
    check_finalizers(ChainB.counts[@index] == 1)
    ChainC.counts[@index] += 1
    nil
  end
end

class ChainB
  class_getter counts = Array(Int32).new(COPIES, 0)

  def initialize(@index : Int32, @c : ChainC)
  end

  def finalize
    check_finalizers(ChainA.counts[@index] == 1)
    ChainB.counts[@index] += 1
    nil
  end
end

class ChainA
  class_getter counts = Array(Int32).new(COPIES, 0)

  def initialize(@index : Int32, @b : ChainB)
  end

  def finalize
    ChainA.counts[@index] += 1
    nil
  end
end

@[NoInline]
def chain_phase : Nil
  Thread.new do
    COPIES.times { |i| ChainA.new(i, ChainB.new(i, ChainC.new(i))) }
    nil
  end.join
  4.times { collect_clean }
  check_finalizers(finalized?(ChainA.counts) && finalized?(ChainB.counts) && finalized?(ChainC.counts))
  collect_clean
  check_finalizers(finalized?(ChainA.counts) && finalized?(ChainB.counts) && finalized?(ChainC.counts))
  nil
end

chain_phase

class Independent
  @@count = 0

  def self.count
    @@count
  end

  def finalize
    @@count += 1
    nil
  end
end

@[NoInline]
def independent_phase : Nil
  Thread.new do
    32.times { Independent.new }
    nil
  end.join
  collect_clean
  check_finalizers(16 <= Independent.count <= 32) # (a stale word may keep one)
  nil
end

independent_phase

{% if GC.has_constant?(:Immix) %}
  class CycleB
    class_getter counts = Array(Int32).new(COPIES, 0)

    property a : CycleA?

    def initialize(@index : Int32)
      @a = nil
    end

    def finalize
      CycleB.counts[@index] += 1
      nil
    end
  end

  class CycleA
    class_getter counts = Array(Int32).new(COPIES, 0)

    property b : CycleB?

    def initialize(@index : Int32)
      @b = nil
    end

    def finalize
      CycleA.counts[@index] += 1
      nil
    end
  end

  @[NoInline]
  def cycle_phase : Nil
    Thread.new do
      COPIES.times do |i|
        a = CycleA.new(i)
        b = CycleB.new(i)
        a.b = b
        b.a = a
      end
      nil
    end.join
    4.times { collect_clean }
    check_finalizers(finalized?(CycleA.counts) && finalized?(CycleB.counts))
    collect_clean
    check_finalizers(finalized?(CycleA.counts) && finalized?(CycleB.counts))
    nil
  end

  cycle_phase
{% end %}

puts "finalizer dependencies ok"
