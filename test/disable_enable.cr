# GC.disable/GC.enable from several threads at once while they allocate: the
# counter must neither lose increments (collections would be re-enabled while
# a thread still has them disabled) nor decrements (collections would stay
# disabled forever).

WORKERS    =      8
ITERATIONS = 20_000

{% if flag?(:execution_context) || (!flag?(:preview_mt) && !flag?(:without_mt)) %}
  CONTEXT = Fiber::ExecutionContext::Parallel.new("workers", 4)

  def start(&block : ->) : Nil
    CONTEXT.spawn { block.call }
  end
{% else %}
  def start(&block : ->) : Nil
    spawn { block.call }
  end
{% end %}

done = Channel(Bool).new
WORKERS.times do |w|
  start do
    ok = true
    begin
      ITERATIONS.times do |i|
        GC.disable
        s = "#{w}-#{i}"
        ok &&= s == "#{w}-#{i}"
        if i % 7 == 0
          GC.disable
          GC.enable
        end
        GC.enable
        Fiber.yield if i % 1000 == 0
      end
    rescue ex
      puts "worker #{w}: #{ex.message}"
      ok = false
    end
    done.send ok
  end
end
results = Array.new(WORKERS) { done.receive }
puts "workers ok: #{results.all?}"

# every disable was undone: one more enable is an error
begin
  GC.enable
  puts "enable: no error"
rescue ex
  puts "enable: #{ex.message}"
end

GC.disable
GC.enable
GC.collect
puts "collect ok"

# `GC.disable` waits for a collection that another thread has started.
stop = Atomic(Bool).new(false)
collector = Thread.new do
  until stop.get
    GC.collect
    Thread.sleep(50.microseconds) # or the other thread may never get the lock
  end
end

# Returns when this thread was just stopped: by a collection, which isn't over yet.
def wait_for_pause : Nil
  start = last = Time.instant
  loop do
    now = Time.instant
    return if now - last > 50.microseconds || now - start > 10.milliseconds
    last = now
  end
end

changed = 0
100.times do
  wait_for_pause
  GC.disable
  number = GC.prof_stats.gc_no
  Thread.sleep(100.microseconds)
  changed += 1 if GC.prof_stats.gc_no != number
  GC.enable
end
stop.set(true)
collector.join
puts "collections while disabled: #{changed}"
