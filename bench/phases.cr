# A long-running program with phases: load a large structure, process it
# (much garbage, little growth), drop most of it, then serve small requests
# until the next load. What is left of a round is spread over its blocks.
# With PHASES set, prints the RSS after each phase to stderr.
require "./support/bench"

class Record
  getter name : String
  getter tags : Array(String)
  property previous : Record?

  def initialize(@name, @tags, @previous)
  end
end

def report(phase) : Nil
  return unless ENV["PHASES"]?
  pages = File.read("/proc/self/statm").split[1].to_i64
  STDERR.puts "phase: #{phase.ljust(10)} rss=#{pages * 4 // 1024} MB"
end

@[NoInline]
def load_and_process(n, round, rng, kept) : Int64
  checksum = 0_i64
  records = Array(Record).new
  index = {} of String => Record
  n.times do |i|
    name = "record-#{round}-#{i}"
    tags = Array.new(rng.rand(1..6)) { |j| "tag#{(i &+ j) % 5000}" }
    record = Record.new(name, tags, records.last?)
    records << record
    index[name] = record
  end
  report "loaded"
  (n // 2).times do
    record = index["record-#{round}-#{rng.rand(n)}"]
    line = record.tags.join(',')
    checksum += line.split(',').sum(&.size)
  end
  report "processed"
  records.each(&.previous = nil)
  records.each_with_index { |record, i| kept << record if i % 100 == round }
  checksum
end

@[NoInline]
def serve(requests, pause) : Int64
  checksum = 0_i64
  20.times do |i|
    sleep pause
    (requests // 20).times { |j| checksum += "request #{i} #{j}".split(' ').size }
  end
  checksum
end

n = Bench.arg(400_000)
requests = (ENV["PHASES_REQUESTS"]? || "200000").to_i
idle = (ENV["PHASES_IDLE"]? || "0.4").to_f.seconds
rng = Random.new(7)
checksum = 0_i64
kept = [] of Record
3.times do |round|
  checksum += load_and_process(n, round, rng, kept)
  checksum += serve(requests, idle / 20)
  report "idle"
end
checksum += kept.sum(&.name.size)
Bench.report(checksum)
