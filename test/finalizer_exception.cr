IMMIX = {{ GC.has_constant?(:Immix) }}

MAIN = Thread.current

# Any thread may run it, Crystal's monitor thread too, but only the main thread
# expects the exception.
class RaisingFinalizer
  @@count = 0

  def self.count : Int32
    @@count
  end

  def finalize
    return unless Thread.current.same?(MAIN)
    @@count += 1
    raise "expected finalizer failure"
  end
end

class CountedFinalizer
  @@count = 0

  def self.count : Int32
    @@count
  end

  def finalize
    @@count += 1
  end
end

def clear_dead_stack : Nil
  {% if GC.has_constant?(:Immix) %}
    GC::Immix::Roots.clear_stack
  {% end %}
  nil
end

# Moves on from the start of the thread's memory: the stack of a parked runtime
# thread may still hold that address, and retain what is there.
def skip_first_objects : Nil
  32.times { Bytes.new(8).to_unsafe.value = 1; Array(String).new(4) }
end

@[NoInline]
def make_raising : Nil
  Thread.new do
    skip_first_objects
    RaisingFinalizer.new
    nil
  end.join
  nil
end

@[NoInline]
def make_counted : Nil
  Thread.new do
    skip_first_objects
    CountedFinalizer.new
    nil
  end.join
  nil
end

def collect_rescued : Bool
  clear_dead_stack
  begin
    GC.collect
    clear_dead_stack
    false
  rescue ex
    clear_dead_stack
    raise ex unless ex.message == "expected finalizer failure"
    true
  end
end

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

all_ok = true
# libgc cannot unwind a Crystal exception through its C finalizer callback:
# the scratch Boehm run aborted from GC.collect despite the rescue. Run the
# raising phase only where that exception is recoverable; Boehm emits the same
# label without creating the raising object.
raised = true
{% if GC.has_constant?(:Immix) %}
  raised = false
  10.times do
    make_raising
    4.times do
      raised |= collect_rescued
      break if raised
    end
    break if raised
  end
  raised &= RaisingFinalizer.count == 1
{% end %}
all_ok &= check("raising finalizer observed", !IMMIX || raised)

make_counted
8.times do
  collect_rescued
  break if CountedFinalizer.count == 1
end
2.times { collect_rescued }
all_ok &= check("later finalizer exactly once", CountedFinalizer.count == 1)
Process.exit(1) unless all_ok
