# Threads that block every signal, as a library's worker threads often do, don't
# keep a collection waiting: neither one that Crystal creates and that inherits
# the mask, nor a foreign one that blocks the signals before it first allocates,
# nor one that blocks them later and goes on allocating or switching fibers.

require "c/sched"

lib LibC
  fun alarm(seconds : UInt) : UInt
  fun abort : NoReturn
end

SIG_BLOCK = {{ flag?(:linux) ? 0 : 1 }}

# (After a failure, the old mask would be garbage, which can block what stops threads.)
def set_mask(how : Int32, mask : LibC::SigsetT*, previous : LibC::SigsetT*) : Nil
  LibC.abort unless LibC.pthread_sigmask(how, mask, previous) == 0
end

def block_signals(previous : LibC::SigsetT*) : Nil
  all = uninitialized LibC::SigsetT
  LibC.sigfillset(pointerof(all))
  {% unless GC.has_constant?(:Immix) %}
    # Boehm aborts when a thread blocks the signal that suspends it
    LibC.sigdelset(pointerof(all), GC.sig_suspend)
    LibC.sigdelset(pointerof(all), GC.sig_resume)
  {% end %}
  set_mask(SIG_BLOCK, pointerof(all), previous)
end

# Whether the other signals stay blocked.
def sigterm_blocked? : Bool
  mask = uninitialized LibC::SigsetT
  set_mask(SIG_BLOCK, Pointer(LibC::SigsetT).null, pointerof(mask))
  LibC.sigismember(pointerof(mask), LibC::SIGTERM) == 1
end

struct Shared
  property allocated = 0
  property collected = 0
  property kept_mask = false
  property kept_object = false
end

def wait_until_set(flag : Int32*) : Nil
  while Atomic::Ops.load(flag, :sequentially_consistent, true) == 0
    LibC.sched_yield
  end
end

def set(flag : Int32*) : Nil
  Atomic::Ops.store(flag, 1, :sequentially_consistent, true)
end

def work(shared : Shared*) : Nil
  object = GC.malloc(64).as(UInt64*)
  object.value = 42
  set(pointerof(shared.value.@allocated))
  wait_until_set(pointerof(shared.value.@collected))
  shared.value.kept_mask = sigterm_blocked?
  shared.value.kept_object = object.value == 42
end

def collect_during(shared : Shared*) : Nil
  wait_until_set(pointerof(shared.value.@allocated))
  # several: a resume signal left pending must not end the next wait early
  5.times { GC.collect }
  set(pointerof(shared.value.@collected))
end

def report(label : String, shared : Shared*) : Nil
  puts "#{label}: collected, mask #{shared.value.kept_mask ? "kept" : "lost"}, object #{shared.value.kept_object ? "kept" : "lost"}"
end

# ends the process if a collection hangs
LibC.alarm(20)

shared = LibC.malloc(sizeof(Shared)).as(Shared*)
shared.value = Shared.new
previous = uninitialized LibC::SigsetT
block_signals(pointerof(previous))
thread = Thread.new { work(shared) }
set_mask(LibC::SIG_SETMASK, pointerof(previous), Pointer(LibC::SigsetT).null)
collect_during(shared)
thread.join
report "inherited mask", shared

shared.value = Shared.new
foreign = uninitialized LibC::PthreadT
entry = ->(arg : Void*) {
  block_signals(Pointer(LibC::SigsetT).null)
  work(arg.as(Shared*))
  Pointer(Void).null
}
{% if GC.has_constant?(:Immix) %}
  LibC.pthread_create(pointerof(foreign), nil, entry, shared.as(Void*))
{% else %}
  # Boehm only knows the threads created through it
  GC.pthread_create(pointerof(foreign), Pointer(LibC::PthreadAttrT).null, entry, shared.as(Void*))
{% end %}
collect_during(shared)
LibC.pthread_join(foreign, nil)
report "own mask", shared

# (Boehm aborts or hangs)
{% if GC.has_constant?(:Immix) %}
  @[NoInline]
  def with_signals_blocked(&) : Nil
    previous = uninitialized LibC::SigsetT
    block_signals(pointerof(previous))
    yield
    set_mask(LibC::SIG_SETMASK, pointerof(previous), Pointer(LibC::SigsetT).null)
  end

  done = Atomic(Bool).new(false)
  collector = Thread.new do
    until done.get
      GC.collect
      Thread.sleep(50.microseconds) # let the others take the locks
    end
  end
  50.times { with_signals_blocked { 10.times { GC.malloc(20_000) } } }
  spawn do
    until done.get
      Fiber.yield
    end
  end
  50.times { with_signals_blocked { 10.times { Fiber.yield } } }
  done.set(true)
  collector.join
{% end %}
puts "allocating and switching fibers with signals blocked: ok"
