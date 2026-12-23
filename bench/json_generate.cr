# Serializes many records into one JSON document in memory: a few strings and
# buffers of tens of megabytes beside a large, long-lived heap.
require "json"
require "./support/bench"

struct Measurement
  include JSON::Serializable

  def initialize(@id : Int32, @value : Float64, @name : String, @flags : Hash(String, Bool))
  end
end

n = Bench.arg(400_000)
rng = Random.new(11)
data = Array.new(n) do |i|
  Measurement.new(i, rng.rand(1_000_000) / 64, "sensor #{rng.rand(10_000)}", {"valid" => i.odd?})
end

checksum = 0_i64
3.times do
  io = IO::Memory.new
  {"measurements": data, "count": n}.to_json(io)
  document = io.to_s
  checksum += document.bytesize
  document.to_slice.each_slice(4096, reuse: true) { |part| checksum += part[0] }
end
Bench.report(checksum)
