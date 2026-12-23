# Finalizer resurrection must not leave a dangling disappearing link in the
# resurrected container, and must preserve a link whose target is independently live.

require "weak_ref"

IMMIX = {{ GC.has_constant?(:Immix) }}

class WeakTarget
  getter id : Int32

  def initialize(@id : Int32)
  end
end

class WeakHolder
  @@saved : WeakHolder? = nil

  getter ref : WeakRef(WeakTarget)

  def initialize(@ref : WeakRef(WeakTarget))
  end

  def finalize
    @@saved = self
  end

  def self.saved : WeakHolder?
    @@saved
  end

  def self.drop : Nil
    @@saved = nil
  end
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

def collect_until_saved : Nil
  4.times do
    collect_clean
    break unless WeakHolder.saved.nil?
  end
end

@[NoInline]
def make_dead_holder : Nil
  Thread.new do
    # Move on from the start of the thread's memory: the stack of a parked runtime
    # thread may still hold that address, and retain what is there.
    32.times { Bytes.new(8).to_unsafe.value = 1; Array(String).new(4) }
    target = WeakTarget.new(1)
    WeakHolder.new(WeakRef.new(target))
    nil
  end.join
  nil
end

@[NoInline]
def make_live_holder(target : WeakTarget) : Nil
  Thread.new do
    # several: a stale word may keep one of them alive (seen with Boehm)
    8.times { WeakHolder.new(WeakRef.new(target)) }
    nil
  end.join
  nil
end

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

all_ok = true
make_dead_holder
collect_until_saved
saved = WeakHolder.saved
all_ok &= check("dead holder resurrected", !saved.nil?)
ref = saved.try(&.ref)
value = ref.try(&.value)
not_dangling = true
if target = value
  not_dangling = !LibGC.base(target.as(Void*)).null?
end
all_ok &= check("dead target not dangling", not_dangling)

WeakHolder.drop
live_target = WeakTarget.new(42)
make_live_holder(live_target)
collect_until_saved
saved = WeakHolder.saved
value = saved.try(&.ref).try(&.value)
live_ok = !saved.nil? && value.same?(live_target)
if target = value
  live_ok &= !LibGC.base(target.as(Void*)).null?
else
  live_ok = false
end
all_ok &= check("live target resurrected", live_ok)
Process.exit(1) unless all_ok
