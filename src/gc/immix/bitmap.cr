module GC::Immix
  # 64-bit words: bit `i` is bit `i & 63` of word `i >> 6`. Words are
  # `1 << shift` apart in memory so several bitmaps can be interleaved
  # (see `ImmixSpace`).
  struct Bitmap
    def initialize(@words : UInt64*, @shift : Int32 = 0)
    end

    @[AlwaysInline]
    def [](w : UInt64) : UInt64
      @words[w << @shift]
    end

    @[AlwaysInline]
    def []=(w : UInt64, value : UInt64) : UInt64
      @words[w << @shift] = value
    end

    @[AlwaysInline]
    def word_pointer(w : UInt64) : UInt64*
      @words + (w << @shift)
    end

    @[AlwaysInline]
    def set(i : UInt64) : Nil
      p = word_pointer(i >> 6)
      p.value = p.value | (1_u64 << (i & 63))
    end

    @[AlwaysInline]
    def clear(i : UInt64) : Nil
      p = word_pointer(i >> 6)
      p.value = p.value & ~(1_u64 << (i & 63))
    end

    @[AlwaysInline]
    def set?(i : UInt64) : Bool
      (self[i >> 6] & (1_u64 << (i & 63))) != 0
    end

    # Returns the index of the highest set bit in `[lower, i]`, or -1.
    def find_prev(i : UInt64, lower : UInt64) : Int64
      w = i >> 6
      lower_w = lower >> 6
      word = self[w] & (UInt64::MAX >> (63 &- (i & 63)))
      loop do
        if word != 0
          index = (w << 6) &+ 63 &- word.leading_zeros_count
          return index >= lower ? index.to_i64! : -1_i64
        end
        return -1_i64 if w == lower_w
        w &-= 1
        word = self[w]
      end
    end

    # Returns the index of the lowest set bit in `[i, upper)`, or -1.
    def find_next(i : UInt64, upper : UInt64) : Int64
      return -1_i64 if i >= upper
      w = i >> 6
      upper_w = (upper &- 1) >> 6
      word = self[w] & (UInt64::MAX << (i & 63))
      loop do
        if word != 0
          index = (w << 6) &+ word.trailing_zeros_count
          return index < upper ? index.to_i64! : -1_i64
        end
        return -1_i64 if w == upper_w
        w &+= 1
        word = self[w]
      end
    end
  end
end
