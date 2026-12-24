# Threads that collect again and again must let others have the allocation lock.
# Measures how long another thread waits for it, with a method that only takes the lock.

IMMIX = {{ GC.has_constant?(:Immix) }}

{% if flag?(:linux) %}
  # Every collection interrupts a sleep, and Linux adds the timer slack (50 us) to the time
  # that remains. With collections more often than that, the sleep below would never end.
  lib LibC
    PR_SET_TIMERSLACK = 29
    fun prctl(option : Int, ...) : Int
  end

  LibC.prctl(LibC::PR_SET_TIMERSLACK, 1_u64)
{% end %}

stop = Atomic(Bool).new(false)
collectors = Array.new(3) do
  Thread.new do
    until stop.get
      GC.collect
    end
  end
end

# How long each of up to 300 waits took, in milliseconds, sorted.
def measure : Array(Float64)
  waits = [] of Float64
  start = Time.instant
  while waits.size < 300 && (Time.instant - start).total_seconds < 15
    before = Time.instant
    GC.disable
    waits << (Time.instant - before).total_milliseconds
    GC.enable
    Thread.sleep(100.microseconds) # so that the others have the lock again
  end
  waits.sort!
end

# Not the longest wait, and the best of three measurements: the lock goes to any thread that
# waits, so the collectors can pass it on among themselves for a while, and a busy machine
# may have no CPU for a thread that was woken up. (On an idle machine with 24 CPUs, 99% of the
# waits took up to 7 to 23 ms, and 68 to 117 ms without the hand-over. With 4 CPUs, this
# may not notice that it is missing.)
LIMIT = {{ flag?(:gc_debug) ? 500 : 50 }} # (collections with checks take much longer)
fair = !IMMIX
report = [] of String
3.times do
  break if fair
  waits = measure
  most = waits[(waits.size * 0.99).to_i]? || 0.0
  fair = waits.size >= 20 && most < LIMIT
  average = waits.sum / Math.max(waits.size, 1)
  report << "#{waits.size} waits: average #{average.round(2)} ms, 99% up to #{most.round(1)} ms, longest #{waits.last?.try &.round(1)} ms"
end
stop.set(true)
collectors.each(&.join)
puts "waiting threads get the lock: #{fair}"
report.each { |line| STDERR.puts line } if ENV["VERBOSE"]? || !fair
