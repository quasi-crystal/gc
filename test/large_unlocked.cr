# Large and huge objects are cleared and copied without the allocation lock:
# collections by other threads, and a `fork`, may come at any point of it.

lib LibLargeTest
  fun waitpid(pid : Int32, status : Int32*, options : Int32) : Int32
  fun alarm(seconds : UInt32) : UInt32
end

class Node
  getter value : Int32

  def initialize(@value)
  end
end

module Test
  @@stop = Atomic(Int32).new(0)
  @@errors = Atomic(Int32).new(0)

  def self.stop? : Bool
    @@stop.get != 0
  end

  def self.stop : Nil
    @@stop.set(1)
  end

  def self.error : Nil
    @@errors.add(1)
  end

  def self.errors : Int32
    @@errors.get
  end

  # Grows an array of references through `realloc`, in place and by moving, next
  # to buffers that leave memory full of ones behind.
  def self.grow(count : Int32, seed : Int32) : Nil
    nodes = [] of Node?
    numbers = [] of Int64
    count.times do |i|
      nodes << Node.new(i ^ seed)
      numbers << (i ^ seed).to_i64
      Bytes.new(8_200 + i % 50_000, 0xff_u8) if i % 512 == 0
    end
    count.times do |i|
      error unless nodes[i].try(&.value) == i ^ seed && numbers[i] == i ^ seed
    end
  end

  # New objects read as zero, whatever was in their memory before.
  def self.clear(size : Int32) : Nil
    Bytes.new(size, 0xff_u8)
    pointers = Pointer(Void*).malloc(size // 8)
    error unless Slice.new(pointers.as(UInt64*), size // 8).all?(&.zero?)
    Slice.new(pointers.as(UInt64*), size // 8).fill(UInt64::MAX)
    GC.free(pointers.as(Void*)) if size.odd?
  end
end

workers = Array.new(3) do |t|
  Thread.new do
    2.times do |round|
      # one array grows past 2 MiB, into the huge object space
      Test.grow(round == 1 && t == 0 ? 300_000 : 10_000, t)
      8.times { |i| Test.clear((9_000 << i) + t) }
    end
  end
end

collector = Thread.new do
  until Test.stop?
    GC.collect
    Thread.sleep(200.microseconds)
  end
end

forks_ok = 0
5.times do
  pid = LibC.fork
  if pid == 0
    LibLargeTest.alarm(60)
    GC.collect
    Test.clear(100_000)
    GC.collect
    LibC._exit(Test.errors == 0 ? 0 : 1)
  end
  status = -1
  while LibLargeTest.waitpid(pid, pointerof(status), 0) != pid
  end
  forks_ok += 1 if status == 0
end

workers.each(&.join)
Test.stop
collector.join
puts "errors: #{Test.errors}"
puts "forks: #{forks_ok}"
