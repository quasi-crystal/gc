module GC::Immix
  # A growable array of `T` in a reserved region outside the heap; never
  # allocates on the GC heap and is not scanned by the collector.
  struct Stack(T)
    @region : Region
    @size : UInt64

    def initialize
      @region = Region.new
      @size = 0_u64
    end

    def setup(max_bytes : UInt64) : Bool
      initialize
      @region.reserve(max_bytes)
    end

    # Whether *count* more values fit.
    def room?(count : UInt64) : Bool
      @region.commit((@size &+ count) &* sizeof(T))
    end

    @[AlwaysInline]
    def push(value : T) : Nil
      offset = (@size &+ 1) &* sizeof(T)
      unless @region.commit(offset)
        Debug.fatal("GC internal stack overflow (%zu bytes)", offset)
      end
      @region.base.as(T*)[@size] = value
      @size &+= 1
    end

    @[AlwaysInline]
    def empty? : Bool
      @size == 0
    end

    # Pops the last value; the stack must not be empty.
    @[AlwaysInline]
    def pop : T
      @size &-= 1
      @region.base.as(T*)[@size]
    end

    def size : UInt64
      @size
    end

    def [](index : UInt64) : T
      @region.base.as(T*)[index]
    end

    def clear : Nil
      @size = 0_u64
    end
  end

  # An open addressing hash table keyed by addresses greater than TOMBSTONE
  # (real aligned addresses qualify), stored in memory mapped outside the heap,
  # so its keys are *not* roots.
  struct AddressTable(V)
    EMPTY        =  0_u64
    TOMBSTONE    =  1_u64
    MIN_CAPACITY = 64_u64

    # Golden-ratio hash multiplier for 64-bit keys.
    HASH_MULTIPLIER = 0x9E3779B97F4A7C15_u64

    @keys : UInt64*
    @values : V*
    @capacity : UInt64
    @size : UInt64
    @used : UInt64

    def initialize
      @keys = Pointer(UInt64).null
      @values = Pointer(V).null
      @capacity = @size = @used = 0_u64
    end

    def size : UInt64
      @size
    end

    def empty? : Bool
      @size == 0
    end

    def put(key : UInt64, value : V) : Nil
      rehash if (@used &+ 1) &* 2 > @capacity
      index = probe(key)
      if @keys[index] <= TOMBSTONE
        @size &+= 1
        @used &+= 1 if @keys[index] == EMPTY
        @keys[index] = key
      end
      @values[index] = value
    end

    def has_key?(key : UInt64) : Bool
      return false if @size == 0
      @keys[probe(key)] == key
    end

    def delete(key : UInt64) : Bool
      return false if @size == 0
      index = probe(key)
      return false unless @keys[index] == key
      delete_at(index)
      true
    end

    # Deletes all keys in the *size* bytes from *start*. Visits either the
    # granules of the range or the table's slots, whichever are fewer.
    def delete_range(start : UInt64, size : UInt64) : Nil
      return if @size == 0 || size == 0
      granule = start >> GRANULE_SHIFT
      last = (start &+ size &- 1) >> GRANULE_SHIFT
      if last &- granule >= @capacity
        each_and_delete { |key, _| key &- start < size }
        return
      end

      mask = @capacity &- 1
      while granule <= last
        # all keys in a granule share one probe sequence
        index = first_slot(granule)
        until (key = @keys[index]) == EMPTY
          delete_at(index) if key > TOMBSTONE && key &- start < size
          index = (index &+ 1) & mask
        end
        granule &+= 1
      end
    end

    # Value for a key known to be present.
    def value_at(key : UInt64) : V
      index = probe(key)
      Immix.assert @keys[index] == key
      @values[index]
    end

    def clear : Nil
      unless @keys.null?
        LibGCImmix.memset(@keys.as(Void*), 0, @capacity &* sizeof(UInt64))
      end
      @size = @used = 0_u64
    end

    # Yields each key and value; the block returns whether to delete the entry.
    def each_and_delete(& : UInt64, V -> Bool) : Nil
      i = 0_u64
      while i < @capacity
        key = @keys[i]
        if key > TOMBSTONE
          delete_at(i) if yield key, @values[i]
        end
        i &+= 1
      end
    end

    private def delete_at(index : UInt64) : Nil
      @keys[index] = TOMBSTONE
      @size &-= 1
    end

    # Where the probe sequence of the keys in *granule* starts.
    @[AlwaysInline]
    private def first_slot(granule : UInt64) : UInt64
      (granule &* HASH_MULTIPLIER) >> 32 & (@capacity &- 1)
    end

    # Returns the slot of *key*, or the slot where it would be inserted.
    private def probe(key : UInt64) : UInt64
      mask = @capacity &- 1
      index = first_slot(key >> GRANULE_SHIFT)
      tombstone = UInt64::MAX
      loop do
        k = @keys[index]
        return k == EMPTY && tombstone != UInt64::MAX ? tombstone : index if k == EMPTY || k == key
        tombstone = index if k == TOMBSTONE && tombstone == UInt64::MAX
        index = (index &+ 1) & mask
      end
    end

    # Rehashes based on live @size, which also removes tombstones. After many
    # deletions the new table can be smaller than the old one.
    private def rehash : Nil
      old_keys, old_values, old_capacity = @keys, @values, @capacity
      capacity = Math.max(MIN_CAPACITY, @size &* 4)
      capacity = 1_u64 << (64 &- (capacity &- 1).leading_zeros_count)

      @keys = OS.map(capacity &* (sizeof(UInt64) &+ sizeof(V))).as(UInt64*)
      @values = (@keys + capacity).as(V*)
      @capacity = capacity
      @size = @used = 0_u64

      i = 0_u64
      while i < old_capacity
        put(old_keys[i], old_values[i]) if old_keys[i] > TOMBSTONE
        i &+= 1
      end
      OS.release(old_keys.as(UInt8*), old_capacity &* (sizeof(UInt64) &+ sizeof(V))) unless old_keys.null?
    end
  end
end
