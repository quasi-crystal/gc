# The collector starts and works under `ulimit -v`, honours explicit sizes,
# recovers from the full mark stacks small limits bring, and running out of
# the heap ends cleanly. Children re-run this program under a limit (in KiB),
# each with a timeout.

IMMIX = {{ GC.has_constant?(:Immix) }}

class Cell
  property next : Cell?
  property name : String

  def initialize(@next, @name)
  end
end

# Scanning a comb node leaves most of its leaves waiting on the mark stack
# while the rest of the list is marked: far more entries than a small stack
# holds. (Each leaf has a heap pointer, so the node's last one, to the next
# node, leaves the marker's pointer queue before the leaves are done.)
class Comb
  class Leaf
    getter name : String

    def initialize(@name)
    end
  end

  LEAVES =     62
  NODES  = 28_000
  # the leaf with a name of its own: one of those a full stack drops
  UNIQUE = 40

  getter leaves : StaticArray(Leaf, 62)
  getter next : Comb?

  def initialize(i : Int32, shared : String, @next)
    @leaves = StaticArray(Leaf, 62).new { |j| Leaf.new(j == UNIQUE ? i.to_s : shared) }
  end
end

def allocate_in_threads : Bool
  threads = Array.new(4) do |t|
    Thread.new do
      keep = [] of Array(Cell)
      100.times do |i|
        cells = Array.new(500) { |j| Cell.new(nil, "#{t}-#{i}-#{j}") }
        keep << cells if i % 10 == 0
        Bytes.new(100_000 + i * 1000)
        Bytes.new(3 << 20) if i % 50 == 0
      end
      raise "corrupted" unless keep.each_with_index.all? { |c, k| c[499].name == "#{t}-#{k * 10}-499" }
    end
  end
  threads.each &.join

  done = Channel(Int32).new
  8.times { spawn { done.send String.build { |io| 1000.times { |i| io << i } }.bytesize } }
  big = IO::Memory.new
  2000.times { |i| big.write(Bytes.new(4096, (i % 251).to_u8)) }
  8.times.sum { done.receive } == 8 * 2890 && big.to_slice[1999 * 4096] == (1999 % 251).to_u8
end

def comb : Bool
  shared = String.new("shared".to_slice) # on the heap, unlike a literal
  head = nil
  Comb::NODES.times { |i| head = Comb.new(i, shared, head) }
  2.times do
    GC.collect
    # reuse whatever a collection wrongly freed
    100_000.times { |i| Comb::Leaf.new((100_000 + i).to_s) }
  end
  i = Comb::NODES
  while node = head
    i -= 1
    return false unless node.leaves[Comb::UNIQUE].name == i.to_s && node.leaves[Comb::LEAVES - 1].name == "shared"
    head = node.next
  end
  i == 0
end

# Huge objects the huge space has no room for go to the large object space.
def huge_fallback : Bool
  keep = Array.new(150) do |i|
    pointer = GC.malloc_atomic(2 << 20).as(UInt8*)
    pointer.value = i.to_u8
    pointer
  end
  # beyond any slot of a 1 GiB huge space, and back to one that fits
  grown = GC.malloc_atomic(3 << 20).as(UInt8*)
  grown[(3 << 20) - 1] = 7_u8
  grown = GC.realloc(grown.as(Void*), 200 << 20).as(UInt8*)
  large = GC.malloc_atomic(100 << 10).as(UInt8*)
  large[(100 << 10) - 1] = 9_u8
  large = GC.realloc(large.as(Void*), 5 << 20).as(UInt8*)
  GC.collect
  grown[(3 << 20) - 1] == 7 && large[(100 << 10) - 1] == 9 &&
    keep.each_with_index.all? { |pointer, i| pointer.value == i.to_u8 }
end

# Allocates and keeps objects of *size* bytes until there is no memory left.
# (Each hangs off a small one, so that collections needn't scan them.)
def exhaust(size : Int32) : NoReturn
  list = Pointer(Void*).null
  loop do
    cell = GC.malloc(2 * sizeof(Void*)).as(Void**)
    cell[0] = list.as(Void*)
    cell[1] = GC.malloc_atomic(size)
    list = cell
  end
end

case ARGV[0]?
when "hello"
  puts "hello"
  exit
when "threads"
  exit allocate_in_threads ? 0 : 1
when "comb"
  exit comb ? 0 : 1
when "huge-fallback"
  exit huge_fallback ? 0 : 1
when "exhaust-small"
  exhaust(64)
when "exhaust-large"
  exhaust(100_000)
when "exhaust-huge"
  exhaust(3 << 20)
end

# Seconds a child may take. One that runs out of address space may hang
# instead of dying: the stdlib leaves the program idle when a fiber it needs
# (a worker's loop, an initializer) fails for want of a stack.
TIMEOUT = 120

def child(mode : String, limit : Int32?, env = {} of String => String) : {Process::Status, String, String}
  executable = Process.executable_path || raise "no executable path"
  command = "exec \"$0\" \"$@\""
  command = "ulimit -v #{limit} && #{command}" if limit
  # One `malloc` arena: glibc reserves 64 MiB for each further one as long as
  # that fits, so whether the fiber stacks still do is chance at some limits
  # (with Boehm too), and not what is tested here.
  process = Process.new("timeout", ["-s", "KILL", TIMEOUT.to_s, "/bin/sh", "-c", command, executable, mode],
    env: {"GC_STRESS" => "0", "MALLOC_ARENA_MAX" => "1"}.merge(env),
    output: Process::Redirect::Pipe, error: Process::Redirect::Pipe)
  # the children print little, so reading one pipe after the other is fine
  started = Time.instant
  output = process.output.gets_to_end
  error = process.error.gets_to_end
  status = process.wait
  error += "(killed after #{TIMEOUT} s)\n" if !status.success? && started.elapsed >= TIMEOUT.seconds
  {status, output, error}
end

def check(label : String, ok : Bool, details = "") : Bool
  puts "#{label}: #{ok ? "ok" : "wrong"}"
  STDERR.puts details unless ok
  ok
end

all_ok = true
{100_000_000, 16_000_000, 4_000_000, 1_000_000}.each do |limit|
  status, output, error = child("hello", limit)
  all_ok &= check("#{limit} KiB hello", status.success? && output == "hello\n", error)
  status, _, error = child("threads", limit)
  all_ok &= check("#{limit} KiB threads", status.success?, error)
end

status, output, error = child("hello", 250_000)
all_ok &= check("250000 KiB hello", status.success? && output == "hello\n", error)

{"1", "4"}.each do |markers|
  status, _, error = child("comb", 500_000, {"GC_MARKERS" => markers, "GC_DEBUG_STATS" => "1"})
  # (with helpers taking over work, a stack rarely fills up)
  recovered = !IMMIX || markers != "1" || error.includes?("mark stack overflows")
  all_ok &= check("full mark stacks, #{markers} markers", status.success? && recovered,
    error.lines.last(5).join('\n'))
end

status, _, error = child("huge-fallback", nil, {"GC_HUGE_SPACE_SIZE" => "1g"})
all_ok &= check("small huge space", status.success?, error)

# Boehm has no such settings, and reports running out of memory differently
ok = true
if IMMIX
  status, _, error = child("hello", 4_000_000, {"GC_SPACE_SIZE" => "256m", "GC_DEBUG_STATS" => "1"})
  ok = status.success? && error.includes?("GC layout: Immix and LOS 256 MiB each")
end
all_ok &= check("explicit size", ok, error)

{ {"GC_SPACE_SIZE" => "64g"}, {"GC_HUGE_SPACE_SIZE" => "64g"} }.each do |env|
  ok = true
  if IMMIX
    status, output, error = child("hello", 4_000_000, env)
    ok = !status.success? && output.empty? && error.includes?("GC fatal: cannot reserve")
  end
  all_ok &= check("#{env.first_key} beyond the limit", ok, error)
end

{
  {"small objects", "exhaust-small", 500_000, {} of String => String},
  {"large objects", "exhaust-large", 500_000, {} of String => String},
  {"huge objects", "exhaust-huge", 500_000, {} of String => String},
  {"all spaces", "exhaust-huge", nil, {"GC_SPACE_SIZE" => "64m", "GC_HUGE_SPACE_SIZE" => "1g"}},
}.each do |label, mode, limit, env|
  ok = true
  if IMMIX
    status, output, error = child(mode, limit, env)
    ok = status.exit_code? == 1 && output.empty? &&
         error.matches?(/\AOut of memory: failed to allocate \d+ bytes\n\z/)
  end
  all_ok &= check("out of memory, #{label}", ok, error)
end

exit all_ok ? 0 : 1
