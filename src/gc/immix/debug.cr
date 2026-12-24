module GC::Immix
  # Debug helpers: never allocate on the GC heap, safe to call from anywhere
  # in the collector, also while the world is stopped.
  module Debug
    ENABLED = {{ flag?(:gc_debug) }}

    # Written over memory that must not be relied on (freed memory,
    # uninitialized atomic allocations) in debug builds.
    POISON_BYTE = 0xA5_u8

    MESSAGE_SIZE = 1024

    # (Never inlined, like what follows: errors must not make the code that checks
    # for them bigger. `Heap.drain` got 3% longer otherwise.)
    #
    # Prints *message* to stderr. Understands `%d`, `%u`, `%x`, `%s`, `%p` and `%%`,
    # with `l`, `ll` or `z` for 64-bit numbers, like `printf`, whose C versions take
    # locks or call `malloc`. Cuts messages of more than `MESSAGE_SIZE` bytes.
    @[NoInline]
    def self.print(message : String, *args) : Nil
      values = uninitialized UInt64[16]
      args.each_with_index { |arg, i| values.to_unsafe[i] = word(arg) }
      buffer = uninitialized UInt8[MESSAGE_SIZE]
      OS.write_error(buffer.to_unsafe, format(buffer.to_unsafe, message.to_unsafe, values.to_unsafe))
    end

    private def self.word(value : Int) : UInt64
      value.to_u64!
    end

    private def self.word(value : Pointer) : UInt64
      value.address
    end

    private def self.word(value : String) : UInt64
      value.to_unsafe.address
    end

    # Writes the message to *buffer* and returns its length.
    @[NoInline]
    def self.format(buffer : UInt8*, message : UInt8*, values : UInt64*) : Int32
      size = 0
      while (c = message.value) != 0 && size < MESSAGE_SIZE
        message += 1
        if c != '%'.ord
          buffer[size] = c
          size += 1
          next
        end
        wide = false
        while (c = message.value) == 'l'.ord || c == 'z'.ord
          wide = true
          message += 1
        end
        break if c == 0
        message += 1
        if c == '%'.ord
          buffer[size] = c
          size += 1
          next
        end
        value = values.value
        values += 1
        case c
        when 'd'.ord
          # (`word` has extended the sign)
          if value.to_i64! < 0
            buffer[size] = '-'.ord.to_u8!
            size += 1
            value = 0_u64 &- value
          end
          size = format_number(buffer, size, value, 10_u64)
        when 's'.ord
          string = Pointer(UInt8).new(value)
          while size < MESSAGE_SIZE && (c = string.value) != 0
            buffer[size] = c
            size += 1
            string += 1
          end
        when 'p'.ord
          size = format_number(buffer, size, value, 16_u64, prefix: true)
        else
          value &= UInt32::MAX unless wide
          size = format_number(buffer, size, value, c == 'x'.ord ? 16_u64 : 10_u64)
        end
      end
      size
    end

    @[NoInline]
    private def self.format_number(buffer : UInt8*, size : Int32, value : UInt64, base : UInt64, prefix : Bool = false) : Int32
      digits = uninitialized UInt8[24]
      count = 0
      loop do
        digit = value.unsafe_mod(base).to_u8!
        digits.to_unsafe[count] = digit < 10 ? '0'.ord.to_u8! &+ digit : 'a'.ord.to_u8! &+ digit &- 10
        count += 1
        value = value.unsafe_div(base)
        break if value == 0
      end
      if prefix
        digits.to_unsafe[count] = 'x'.ord.to_u8!
        digits.to_unsafe[count + 1] = '0'.ord.to_u8!
        count += 2
      end
      while count > 0 && size < MESSAGE_SIZE
        count -= 1
        buffer[size] = digits.to_unsafe[count]
        size += 1
      end
      size
    end

    # Prints *message* (see `print`) to stderr and aborts.
    @[NoInline]
    def self.fatal(message : String, *args) : NoReturn
      print("GC fatal: ")
      print(message, *args)
      print("\n")
      OS.abort
    end

    # :nodoc:
    def self.assertion_failed(condition : String, file : String, line : Int32) : NoReturn
      print("GC assertion failed: %s (%s:%d)\n", condition, file, line)
      OS.abort
    end

    @[AlwaysInline]
    def self.poison(pointer : Pointer, size : UInt64) : Nil
      {% if flag?(:gc_debug) %}
        LibGCImmix.memset(pointer, POISON_BYTE.to_i32, size)
      {% end %}
    end
  end

  # Checks *condition* in `-Dgc_debug` builds, aborts with the source location.
  # Compiles to nothing otherwise, so the condition must not have side effects.
  macro assert(condition)
    {% if flag?(:gc_debug) %}
      unless {{condition}}
        ::GC::Immix::Debug.assertion_failed({{condition.stringify}}, {{condition.filename || "?"}}, {{condition.line_number || 0}})
      end
    {% end %}
  end
end
