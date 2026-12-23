# Threads that collect again and again must let others have the allocation lock:
# `fork` takes it too. Without that, this could take minutes instead of a second.
# (The Boehm GC gets through a few forks per second only.)

IMMIX = {{ GC.has_constant?(:Immix) }}

lib LibStarvation
  fun waitpid(pid : LibC::PidT, status : Int32*, options : Int32) : LibC::PidT
end

stop = Atomic(Bool).new(false)
collectors = Array.new(3) do
  Thread.new do
    until stop.get
      GC.collect
    end
  end
end

start = Time.instant
forks = 0
while forks < (IMMIX ? 400 : 10) && (Time.instant - start).total_seconds < 15
  pid = LibC.fork
  LibC._exit(0) if pid == 0
  LibStarvation.waitpid(pid, nil, 0)
  forks += 1
end
stop.set(true)
collectors.each(&.join)
puts "all forks: #{forks >= (IMMIX ? 400 : 10)}"
