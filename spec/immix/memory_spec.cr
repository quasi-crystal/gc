require "../spec_helper"

private alias OS = GC::Immix::OS

# What the collector relies on, for every system.
describe GC::Immix::OS do
  page = OS.page_size

  it "commits memory that reads as zero, and keeps what is there already" do
    size = page * 8
    ptr = OS.reserve(size)
    ptr.null?.should be_false
    OS.commit(ptr, page * 2).should be_true
    ptr.to_slice(page * 2).all?(&.zero?).should be_true
    ptr[page] = 7_u8
    OS.commit(ptr, size).should be_true
    ptr[page].should eq(7)
    (ptr + page * 2).to_slice(page * 6).all?(&.zero?).should be_true
    OS.release(ptr, size)
  end

  it "discards memory that reads as zero afterwards, and nothing around it" do
    size = page * 8
    ptr = OS.map(size)
    3.times do # (advice may work once)
      ptr.to_slice(size).fill(0xff_u8)
      # neither start nor end is at the border of a page
      start = page + 100
      stop = page * 6 - 100
      OS.discard(ptr + start, stop - start).should be_true
      (ptr + start).to_slice(stop - start).all?(&.zero?).should be_true
      ptr.to_slice(start).all?(&.== 0xff).should be_true
      (ptr + stop).to_slice(size - stop).all?(&.== 0xff).should be_true
      # still accessible
      ptr[page * 3] = 1_u8
    end
    OS.release(ptr, size)
  end

  it "doesn't discard less than a page" do
    ptr = OS.map(page * 2)
    ptr.to_slice(page * 2).fill(0xff_u8)
    OS.discard(ptr + 1, page).should be_false
    ptr.to_slice(page * 2).all?(&.== 0xff).should be_true
    OS.release(ptr, page * 2)
  end

  it "reserves the heap where few numbers look like pointers" do
    ptr = OS.reserve_heap(64_u64 << 30)
    ptr.null?.should be_false
    ptr.address.should be >= 1_u64 << 40
    OS.release(ptr, 64_u64 << 30)
  end

  it "knows the process and the machine" do
    page.popcount.should eq(1)
    OS.available_cpus.should be >= 1
    OS.physical_memory.should be > 64_u64 << 20
    {% unless flag?(:dragonfly) %}
      before = OS.resident_bytes
      before.should be > 0
      size = 64_u64 << 20
      ptr = OS.map(size)
      ptr.to_slice(size).fill(1_u8)
      OS.resident_bytes.should be_close(before + size, 16 << 20)
      OS.release(ptr, size)
    {% end %}
  end

  it "has a clock that doesn't go back" do
    start = OS.monotonic_ns
    sleep 5.milliseconds
    (OS.monotonic_ns - start).should be_close(5_000_000, 500_000_000)
    (OS.monotonic_ns - start).should be >= 4_000_000
  end
end

private class Shared
  # (With an initializer, the first `pointerof` would run that again.)
  @@mutex = uninitialized OS::Mutex
  @@count = 0
  @@word = uninitialized UInt32

  # The zero-filled memory of a class variable must be a free lock.
  def self.count_up(threads : Int32, rounds : Int32) : Int32
    pointerof(@@mutex).clear
    @@count = 0
    Array.new(threads) do
      Thread.new do
        rounds.times do |i|
          pointerof(@@mutex).value.lock
          count = @@count
          Thread.yield if i % 64 == 0
          @@count = count + 1
          pointerof(@@mutex).value.unlock
        end
      end
    end.each(&.join)
    @@count
  end

  def self.try_twice : {Bool, Bool, Bool}
    pointerof(@@mutex).clear
    mutex = pointerof(@@mutex)
    first = mutex.value.try_lock
    second = false
    Thread.new { second = mutex.value.try_lock }.join
    mutex.value.unlock
    third = mutex.value.try_lock
    mutex.value.unlock
    {first, second, third}
  end

  {% unless flag?(:win32) %}
    # (there it needs the collector's semaphore)
    # Two threads take turns: if one wake-up is lost, this never ends.
    def self.take_turns(rounds : Int32) : UInt32
      @@word = uninitialized UInt32
      word = pointerof(@@word)
      players = Array.new(2) do |me|
        Thread.new do
          rounds.times do |i|
            turn = (i * 2 + me).to_u32
            while (value = GC::Immix::Atomics.load(word)) != turn
              OS.wait(word, value)
            end
            GC::Immix::Atomics.store(word, turn + 1)
            OS.wake(word, Int32::MAX)
          end
        end
      end
      players.each(&.join)
      @@word
    end
  {% end %}
end

describe GC::Immix::OS::Mutex do
  it "excludes other threads" do
    Shared.count_up(4, 5_000).should eq(20_000)
  end

  it "can be tried" do
    Shared.try_twice.should eq({true, false, true})
  end
end

{% unless flag?(:win32) %}
  describe "GC::Immix::OS.wait" do
    it "loses no wake-up" do
      Shared.take_turns(5_000).should eq(10_000)
    end
  end
{% end %}
