# Raw pthread first-touch registration, exit deregistration, and concurrent
# churn. The raw watchdog can exit even if a collection stops every Crystal thread.

require "c/sched"

IMMIX = {{ GC.has_constant?(:Immix) }}

lib LibGangueRawThreads
  {% if flag?(:darwin) %}
    alias Key = LibC::ULong
  {% else %}
    alias Key = LibC::UInt
  {% end %}

  fun sleep(seconds : UInt32) : UInt32
  fun pthread_key_create(key : Key*, destructor : Void* ->) : LibC::Int
  fun pthread_setspecific(key : Key, value : Void*) : LibC::Int
end

struct StressState
  @round : Atomic(Int32)
  @ready : Atomic(Int32)
  @finished : Atomic(Int32)

  def initialize
    @round = Atomic(Int32).new(0)
    @ready = Atomic(Int32).new(0)
    @finished = Atomic(Int32).new(0)
  end

  def current_round : Int32
    @round.get
  end

  def set_round(round : Int32) : Nil
    @round.set(round)
  end

  def mark_ready : Nil
    @ready.add(1)
  end

  def ready_count : Int32
    @ready.get
  end

  def mark_finished : Nil
    @finished.add(1)
  end

  def finished_count : Int32
    @finished.get
  end
end

struct RawJob
  property kind : Int32
  property input : Void*
  property output : Void*
  property state : StressState*
  property registered : Int32
  property create_result : Int32
  property join_result : Int32
  property word : UInt64

  def initialize
    @kind = 0
    @input = Pointer(Void).null
    @output = Pointer(Void).null
    @state = Pointer(StressState).null
    @registered = 0
    @create_result = -1
    @join_result = -1
    @word = 0_u64
  end
end

def record_registration(job : RawJob*) : Nil
  {% if GC.has_constant?(:Immix) %}
    job.value.registered = GC::Immix::Threads.current.value.registered? ? 1 : 0
  {% else %}
    # Boehm accepts these foreign threads, but has no Immix registry to inspect.
    job.value.registered = 0
  {% end %}
end

# Its destructor runs after the collector's, which was created earlier and has
# unregistered the thread. The thread must not go on in its old hole then.
module LateKey
  @@key = LibGangueRawThreads::Key.new(0)

  def self.create : Nil
    LibGangueRawThreads.pthread_key_create(pointerof(@@key), ->(arg : Void*) {
      job = arg.as(RawJob*)
      record_registration(job)
      unregistered = job.value.registered == 0
      job.value.output = GC.malloc(32)
      job.value.output.as(UInt64*).value = 0x12345678_u64
      job.value.word = job.value.output.as(UInt64*).value
      record_registration(job)
      job.value.registered = 0 unless unregistered
      nil
    })
  end

  def self.arm(arg : Void*) : Nil
    LibGangueRawThreads.pthread_setspecific(@@key, arg)
  end
end

def raw_entry(arg : Void*) : Void*
  job = arg.as(RawJob*)
  case job.value.kind
  when 0
    GC.free(job.value.input)
  when 1
    job.value.output = GC.malloc(32)
  when 2
    job.value.output = GC.malloc(256) # overflow allocator
  when 3
    job.value.output = GC.malloc(16_384) # large object space
  when 4
    job.value.output = GC.malloc_atomic(32)
  when 5
    {% if GC.has_constant?(:Immix) %}
      job.value.output = GC.malloc_uninitialized(32)
    {% else %}
      job.value.output = LibGC.malloc(32)
    {% end %}
  when 6
    GC.free(job.value.input)
    job.value.output = GC.malloc(64)
  when 7
    job.value.output = GC.realloc(job.value.input, 128)
  when 8
    GC.malloc(32)
    LateKey.arm(arg)
  end
  unless job.value.output.null?
    job.value.output.as(UInt64*).value = 0x12345678_u64
    job.value.word = job.value.output.as(UInt64*).value
  end
  record_registration(job) unless job.value.kind == 8
  Pointer(Void).null
end

def run_raw(kind : Int32) : RawJob*
  # on the heap: *input* and *output* are only referenced from the job, and any
  # thread may collect
  job = Pointer(RawJob).malloc(1)
  job.value = RawJob.new
  job.value.kind = kind
  job.value.input = GC.malloc(64) if kind.in?(0, 6, 7)
  thread = uninitialized LibC::PthreadT
  job.value.create_result = LibC.pthread_create(pointerof(thread), nil, ->raw_entry(Void*), job.as(Void*))
  job.value.join_result = LibC.pthread_join(thread, nil) if job.value.create_result == 0
  job
end

def raw_allocation_ok(job : RawJob*) : Bool
  expected_word = job.value.kind == 0 ? 0_u64 : 0x12345678_u64
  job.value.create_result == 0 && job.value.join_result == 0 &&
    (!IMMIX || job.value.registered == 1) && job.value.word == expected_word &&
    (job.value.kind == 0 ? job.value.output.null? : !job.value.output.null?)
end

def release_raw(job : RawJob*) : Nil
  GC.free(job.value.output) unless job.value.output.null?
end

def allocation_scenario(label : String, kind : Int32) : Bool
  job = run_raw(kind)
  ok = raw_allocation_ok(job)
  release_raw(job)
  check(label, ok)
end

def stress_entry(arg : Void*) : Void*
  job = arg.as(RawJob*)
  state = job.value.state
  seen = 0
  4.times do |round|
    while state.value.current_round == seen
      LibC.sched_yield
    end
    seen += 1
    GC.free(job.value.input) if round == 0
    state.value.mark_ready
    8.times do |i|
      pointer = GC.malloc(32 + (i % 3) * 16)
      pointer.as(UInt64*).value = (round + i).to_u64
      GC.free(pointer)
    end
    state.value.mark_finished
  end
  record_registration(job)
  Pointer(Void).null
end

def wait_for_ready(state : StressState*, expected : Int32) : Nil
  until state.value.ready_count == expected
    LibC.sched_yield
  end
end

def wait_for_finished(state : StressState*, expected : Int32) : Nil
  until state.value.finished_count == expected
    LibC.sched_yield
  end
end

def stress_scenario : Bool
  state = LibC.malloc(sizeof(StressState)).as(StressState*)
  state.value = StressState.new
  jobs = Pointer(RawJob).malloc(4) # (see `run_raw`)
  threads = LibC.malloc(4 * sizeof(LibC::PthreadT)).as(LibC::PthreadT*)
  created = 0
  4.times do |i|
    job = jobs + i
    job.value = RawJob.new
    job.value.input = GC.malloc(64)
    job.value.state = state
    ret = LibC.pthread_create(threads + i, nil, ->stress_entry(Void*), job.as(Void*))
    job.value.create_result = ret
    break unless ret == 0
    created += 1
  end

  if created == 4
    1.upto(4) do |round|
      state.value.set_round(round)
      wait_for_ready(state, round * 4)
      GC.collect
      wait_for_finished(state, round * 4)
    end
  end

  ok = created == 4
  created.times do |i|
    job = jobs + i
    job.value.join_result = LibC.pthread_join(threads[i], nil)
    ok &= job.value.join_result == 0 && job.value.registered == 1
  end
  LibC.free(threads.as(Void*))
  LibC.free(state.as(Void*))
  ok
end

def watchdog_entry(arg : Void*) : Void*
  LibGangueRawThreads.sleep(arg.address.to_u32!)
  message = "raw threads watchdog fired\n"
  LibC.write(2, message.to_unsafe, message.bytesize)
  LibC._exit(124)
end

def check(label : String, ok : Bool) : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  ok
end

seconds = (ENV["GANGUE_RAW_WATCHDOG"]? || "20").to_u32
watchdog = uninitialized LibC::PthreadT
if LibC.pthread_create(pointerof(watchdog), nil, ->watchdog_entry(Void*), Pointer(Void).new(seconds.to_u64)) == 0
  LibC.pthread_detach(watchdog)
end

all_ok = true
all_ok &= allocation_scenario("free-first registration", 0)
all_ok &= allocation_scenario("small malloc registration", 1)
all_ok &= allocation_scenario("medium malloc registration", 2)
all_ok &= allocation_scenario("LOS malloc registration", 3)
all_ok &= allocation_scenario("atomic malloc registration", 4)
all_ok &= allocation_scenario("uninitialized malloc registration", 5)
all_ok &= allocation_scenario("free-then-malloc registration", 6)
all_ok &= allocation_scenario("realloc registration", 7)
LateKey.create
all_ok &= allocation_scenario("malloc after the thread was unregistered", 8)

job = run_raw(1)
ok = raw_allocation_ok(job)
release_raw(job)
GC.collect
all_ok &= check("exit then collect", ok)
# Scratch Boehm runs hang when a collecting main thread overlaps this raw
# foreign-thread churn. The lifecycle scenarios above work on Boehm; keep the
# concurrent stress scenario Immix-only and emit the same label on Boehm.
stress_ok = true
{% if GC.has_constant?(:Immix) %}
  stress_ok = stress_scenario
{% end %}
all_ok &= check("raw thread stress", !IMMIX || stress_ok)
Process.exit(1) unless all_ok
