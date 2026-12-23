# Allocation from several threads. The work is fixed, so the times of different
# thread counts compare directly.
#
#   parallel <workload> <threads> <scale>
#
# `trees`: private object graphs that die young. `server`: requests with strings,
# hashes and a shared cache. `pipeline`: objects that another thread drops.
# `switch`: pairs of fibers that wait for each other. `buffers`: I/O buffers of
# 16 to 64 KiB. `spawn`: short-lived threads. `fibers`: many suspended fibers,
# `deep`: with 32 KiB of frames each. Without a workload, runs a few of them.
#
# PROBE=1 adds a thread that watches the clock and reports how long the world
# stood still (any GC).
require "./support/bench"
require "wait_group"

class Tree
  def initialize(@left : Tree?, @right : Tree?)
  end

  def self.build(depth : Int32) : Tree
    depth == 0 ? new(nil, nil) : new(build(depth - 1), build(depth - 1))
  end

  def count : Int64
    1_i64 + (@left.try(&.count) || 0_i64) + (@right.try(&.count) || 0_i64)
  end
end

module Workload
  # Runs *jobs* fibers on *threads* threads and adds up what they return.
  def self.run(threads : Int32, jobs : Int32, &block : Int32 -> Int64) : Int64
    context = Fiber::ExecutionContext::Parallel.new("workers", threads)
    total = Atomic(Int64).new(0)
    group = WaitGroup.new(jobs)
    jobs.times do |job|
      context.spawn do
        total.add(block.call(job))
        group.done
      end
    end
    group.wait
    total.get
  end

  def self.trees(threads : Int32, scale : Int32) : Int64
    run(threads, 48) do |job|
      keep = Tree.build(10)
      sum = 0_i64
      (4 * scale).times { |i| sum += Tree.build(4 + i % 8).count }
      sum + keep.count
    end
  end

  CACHE = Array(Hash(String, String)?).new(4096, nil)

  def self.server(threads : Int32, scale : Int32) : Int64
    run(threads, 192) do |job|
      bytes = 0_i64
      (15 * scale).times do |i|
        id = job &* 7919 &+ i
        request = "GET /items/#{id % 5000}?page=#{i % 10}&sort=name HTTP/1.1\r\n" \
                  "Host: example.org\r\nUser-Agent: bench/#{job}\r\nAccept: text/html\r\n" \
                  "Cookie: session=#{id}; theme=dark\r\n\r\n"
        headers = {} of String => String
        request.each_line do |line|
          name, _, value = line.partition(": ")
          headers[name] = value unless value.empty?
        end
        query = request.lines.first.split(' ')[1].partition('?')[2].split('&').map(&.split('='))
        body = String.build do |io|
          io << "<html>"
          20.times { |n| io << "<li id=" << n << '>' << headers["Host"] << query[0][1] << "</li>" }
          io << "</html>"
        end
        CACHE.to_unsafe[id % 4096] = headers
        bytes += body.bytesize + headers.size
        Fiber.yield if i % 4 == 0
      end
      bytes
    end
  end

  def self.pipeline(threads : Int32, scale : Int32) : Int64
    channels = Array.new(16) { Channel(Array(String)).new(32) }
    run(threads, 32) do |job|
      channel = channels[job // 2]
      if job.even?
        (60 * scale).times { |i| channel.send Array.new(40) { |k| "#{i}:#{k}" } }
        channel.close
        0_i64
      else
        sum = 0_i64
        while batch = channel.receive?
          sum += batch.sum(&.bytesize)
          # half of the batches are freed explicitly, by this thread
          batch.each { |s| GC.free(s.as(Void*)) } if batch.size.even? && batch[0].bytesize.odd?
        end
        sum
      end
    end
  end

  def self.switch(threads : Int32, scale : Int32) : Int64
    pairs = Array.new(48) { {Channel(String).new, Channel(String).new} }
    run(threads, 96) do |job|
      there, back = pairs[job // 2]
      sum = 0_i64
      (300 * scale).times do |i|
        if job.even?
          there.send i.to_s
          sum += back.receive.bytesize
        else
          back.send there.receive
        end
      end
      sum
    end
  end

  def self.buffers(threads : Int32, scale : Int32) : Int64
    run(threads, 48) do |job|
      sum = 0_i64
      (100 * scale).times do |i|
        buffer = Bytes.new((16 + (job + i) % 48) * 1024)
        buffer[i % buffer.size] = 1
        sum += buffer.size + buffer[0]
      end
      sum
    end
  end

  def self.spawn(threads : Int32, scale : Int32) : Int64
    total = 0_i64
    (10 * scale).times do |round|
      contexts = Array.new(threads) do |t|
        sum = 0_i64
        {Fiber::ExecutionContext::Isolated.new("t") { sum = Tree.build(8).count }, -> { sum }}
      end
      contexts.each { |c, _| c.wait }
      total = contexts.sum { |_, s| s.call }
    end
    total // threads
  end

  def self.fibers(threads : Int32, scale : Int32, depth = 0) : Int64
    run(threads, 1000 * scale) do |job|
      descend(depth) do
        sum = 0_i64
        10.times do |i|
          data = Array.new(10) { |j| "#{job}:#{i}:#{j}" }
          Fiber.yield
          sum += data.sum(&.bytesize)
        end
        sum
      end
    end
  end

  # Each level has a frame of about 1 KiB.
  @[NoInline]
  def self.descend(depth : Int32, &block : -> Int64) : Int64
    return block.call if depth == 0
    frame = uninitialized UInt64[128]
    frame.to_unsafe[depth] = depth.to_u64
    pointerof(frame).as(UInt64*)[0] = frame.to_unsafe.address
    result = descend(depth - 1, &block)
    result + (frame.to_unsafe[depth] == depth ? 0 : 1)
  end

  def self.call(name : String, threads : Int32, scale : Int32) : Int64
    case name
    when "trees"    then trees(threads, scale)
    when "server"   then server(threads, scale)
    when "pipeline" then pipeline(threads, scale)
    when "switch"   then switch(threads, scale)
    when "buffers"  then buffers(threads, scale)
    when "spawn"    then spawn(threads, scale)
    when "fibers"   then fibers(threads, scale)
    when "deep"     then fibers(threads, scale, 32)
    else                 abort "unknown workload #{name}"
    end
  end
end

# Gaps of more than 50 us between two looks at the clock.
module Probe
  GAPS = [] of Int64
  @@stop = false

  def self.start : Fiber::ExecutionContext::Isolated
    Fiber::ExecutionContext::Isolated.new("probe") do
      last = Time.instant
      until @@stop
        now = Time.instant
        gap = (now - last).total_nanoseconds.to_i64
        GAPS << gap if gap > 50_000
        last = now
      end
    end
  end

  def self.stop : Nil
    @@stop = true
  end

  def self.report : Nil
    gaps = GAPS.sort
    return if gaps.empty?
    p = ->(q : Float64) { gaps[(q * (gaps.size - 1)).to_i] // 1000 }
    STDERR.puts "pauses: n=#{gaps.size} total=#{gaps.sum // 1_000_000}ms p50=#{p.call(0.5)} p90=#{p.call(0.9)} p99=#{p.call(0.99)} max=#{p.call(1.0)} us"
  end
end

name = ARGV[0]?
threads = (ARGV[1]? || "8").to_i
scale = (ARGV[2]? || "10").to_i
probe = Probe.start if ENV["PROBE"]?
start = Time.instant
sum = name ? Workload.call(name, threads, scale) : %w(trees server pipeline).sum { |w| Workload.call(w, threads, scale * 3) }
seconds = (Time.instant - start).total_seconds
if probe
  Probe.stop
  probe.wait
  Probe.report
end
STDERR.puts "time: #{seconds.round(4)}"
Bench.report(sum)
