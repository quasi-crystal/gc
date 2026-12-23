# Mixed-size churn with partial retention: objects of random sizes are
# randomly replaced, grown through realloc and verified, so the holes between
# live objects and the LOS free runs get reused many times.

rng = Random.new(7)
arrays = Array(Array(Int32)?).new(2000, nil)
buffers = Array(IO::Memory?).new(300, nil)
checksum = 0_i64
corrupt = 0

# every array holds `tag + j` at index `j`
valid = ->(a : Array(Int32)) { a.each_with_index.all? { |v, j| v == a[0] &+ j } }

100_000.times do |i|
  case rng.rand(10)
  when 0..5
    slot = rng.rand(arrays.size)
    if a = arrays[slot]
      corrupt += 1 unless valid.call(a)
      checksum &+= a.size
    end
    size = rng.rand(100) < 97 ? rng.rand(1..48) : rng.rand(1_000..30_000)
    arrays[slot] = Array.new(size) { |j| i &+ j }
  when 6, 7
    if a = arrays[rng.rand(arrays.size)]
      rng.rand(1..100).times { a << a[0] &+ a.size }
    end
  when 8
    next unless i % 4 == 0
    slot = rng.rand(buffers.size)
    if io = buffers[slot]
      bytes = io.to_slice
      corrupt += 1 unless bytes.each_with_index.all? { |b, j| b == (bytes[0] &+ j).to_u8! }
      checksum &+= bytes.size
    end
    io = IO::Memory.new
    tag = i.to_u8!
    rng.rand(1..12_000).times { |j| io.write_byte(tag &+ j.to_u8!) }
    buffers[slot] = io
  else
    checksum &+= Array.new(rng.rand(1..300)) { |j| j }.sum
  end
end

arrays.each { |a| corrupt += 1 if a && !valid.call(a) }
puts checksum
puts "corrupt: #{corrupt}"
