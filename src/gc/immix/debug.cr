module GC::Immix
  # Debug helpers: never allocate on the GC heap, safe to call from anywhere
  # in the collector. Not async-signal-safe: `dprintf` may take libc locks.
  module Debug
    ENABLED = {{ flag?(:gc_debug) }}

    # Written over memory that must not be relied on (freed memory,
    # uninitialized atomic allocations) in debug builds.
    POISON_BYTE = 0xA5_u8

    # Prints *message* (a C format string) to stderr and aborts.
    def self.fatal(message : String, *args) : NoReturn
      LibC.dprintf(2, "GC fatal: ")
      LibC.dprintf(2, message, *args)
      LibC.dprintf(2, "\n")
      LibGCImmix.abort
    end

    # :nodoc:
    def self.assertion_failed(condition : String, file : String, line : Int32) : NoReturn
      LibC.dprintf(2, "GC assertion failed: %s (%s:%d)\n", condition, file, line)
      LibGCImmix.abort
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
