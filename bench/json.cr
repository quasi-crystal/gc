require "json"
require "./support/bench"

n = Bench.arg(2_000)
checksum = 0_i64
n.times do |i|
  doc = JSON.build do |json|
    json.array do
      100.times do |j|
        json.object do
          json.field "id", i * 1000 + j
          json.field "name", "user#{j}"
          json.field "tags", ["a", "b", "c#{j}"]
          json.field "score", j * 1.5
        end
      end
    end
  end
  parsed = JSON.parse(doc)
  checksum += parsed.as_a.sum { |o| o["id"].as_i64 + o["tags"].as_a.size }
end
Bench.report(checksum)
