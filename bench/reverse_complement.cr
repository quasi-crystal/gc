# Reads DNA line by line, and reverses and translates it as a whole: strings and
# buffers of tens of megabytes that die soon, and many short ones.
require "./support/bench"

LINE = 60

def reverse_complement(sequence : String, output : IO) : Nil
  sequence = sequence.reverse.tr("ACGT", "TGCA")
  0.step(to: sequence.size, by: LINE, exclusive: true) do |i|
    output << sequence[i, LINE] << '\n'
  end
end

lines = Bench.arg(500_000)
rng = Random.new(5)
input = String.build do |io|
  3.times do |i|
    io << ">sequence " << i << '\n'
    (lines * (i + 1) // 6).times do
      bits = rng.next_u
      LINE.times { |j| io << "ACGT"[(bits >> (j % 16 * 2)) & 3] }
      io << '\n'
    end
  end
end

output = IO::Memory.new
sequence = IO::Memory.new
input.each_line do |line|
  if line.starts_with?('>')
    reverse_complement(sequence.to_s, output)
    sequence.clear
    output << line << '\n'
  else
    sequence << line
  end
end
reverse_complement(sequence.to_s, output)

checksum = 5381_u32
output.to_slice.each { |byte| checksum = checksum &* 33 &+ byte }
Bench.report(checksum)
