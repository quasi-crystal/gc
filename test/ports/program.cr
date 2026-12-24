# Uses what depends on the system: threads, fibers, finalizers, huge objects,
# explicit frees. See check.sh.
class Finalized
  @@count = Atomic(Int32).new(0)

  def self.count
    @@count.get
  end

  def finalize
    @@count.add(1)
  end
end

100.times { Finalized.new }
channel = Channel(Int32).new
4.times { |i| spawn { channel.send(Array.new(10_000) { |j| (i + j).to_s }.size) } }
sum = 0
4.times { sum += channel.receive }
thread = Thread.new { GC.collect }
thread.join
buffer = Bytes.new(3 << 20, 1_u8)
buffer = buffer.to_unsafe.realloc(20 << 20)
GC.free(buffer.as(Void*))
GC.collect
puts sum, Finalized.count > 50, GC.stats.heap_size > 0

# The numbers that check.sh compares with the system's headers.
{% for name in LibGCImmix.constants %}
  {% puts "GC_CONSTANT #{name} #{LibGCImmix.constant(name)}" %}
{% end %}
{% for name in %w(CAPTURE_SIZE SIG_SUSPEND) %}
  {% if GC::Immix::Threads.has_constant?(name) %}
    {% puts "GC_CONSTANT #{name.id} #{GC::Immix::Threads.constant(name)}" %}
  {% end %}
{% end %}
