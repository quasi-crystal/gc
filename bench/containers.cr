# Containers of 8 KiB to 2 MiB that grow, live for a while and die: hashes,
# arrays of references and of numbers, buffers and strings, as in a program that
# indexes documents.
require "./support/bench"

class Document
  getter words : Array(String)
  getter index : Hash(String, Int32)
  getter offsets : Array(Int64)
  getter text : String

  def initialize(@words, @index, @offsets, @text)
  end
end

rnd = Random.new(11)
vocabulary = Array.new(20_000) { |i| "word#{i * 7919 % 100_003}" }
documents = Array(Document?).new(64, nil)
checksum = 0_i64
Bench.arg(1200).times do |round|
  # most documents are small, a few big
  size = 500 << (rnd.rand(100) < 70 ? rnd.rand(3) : rnd.rand(8))
  words = [] of String
  index = {} of String => Int32
  offsets = [] of Int64
  text = String.build do |io|
    size.times do |i|
      word = vocabulary[rnd.rand(vocabulary.size)]
      offsets << io.bytesize.to_i64
      words << word
      index[word] = i
      io << word << ' '
    end
  end
  io = IO::Memory.new
  offsets.each { |offset| io.write_bytes(offset.to_i32) }
  checksum &+= io.bytesize &+ text.bytesize &+ index.size
  documents[rnd.rand(documents.size)] = Document.new(words, index, offsets, text)
  if document = documents[rnd.rand(documents.size)]
    sorted = document.words.sort_by { |w| w.bytesize }
    checksum &+= document.index[sorted[-1]]
  end
end
Bench.report(checksum)
