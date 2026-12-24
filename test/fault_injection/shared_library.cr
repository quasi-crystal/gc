# Built as a shared library that shared_library.c loads with `dlopen`: its
# thread-local variables, which the collector's state is one of, don't sit at the
# same offset from the thread pointer in every thread, unlike those of an executable.
def names(w : Int32) : Array(String)
  Array.new(100) { |i| "name #{w}-#{i}" }
end

ready = Atomic(Int32).new(0)
collected = Atomic(Bool).new(false)
kept = Atomic(Int32).new(0)
threads = Array.new(4) do |w|
  Thread.new do
    strings = Array.new(20_000) { |i| "#{w}-#{i}" }
    names = names(w)
    ready.add(1)
    until collected.get
      Thread.yield
    end
    kept.add(1) if names == names(w) && strings.each_with_index.all? { |s, i| s == "#{w}-#{i}" }
  end
end
until ready.get == 4
  Thread.yield
end
GC.collect
50_000.times { |i| "other #{i}" }
collected.set(true)
threads.each(&.join)
puts "kept: #{kept.get} of 4"
