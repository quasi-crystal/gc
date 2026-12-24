# A thread holds the only pointer to an object in a single register while other
# threads collect: a general one, and both halves of a vector register.
#
# The pointer is stored inverted wherever memory could give it away.
{% skip_file unless flag?(:x86_64) || flag?(:aarch64) %}

SIZE = 48

@[NoInline]
def hidden_object(value : Int32) : UInt64
  bytes = GC.malloc_atomic(SIZE).as(UInt8*)
  SIZE.times { |i| bytes[i] = (value + i).to_u8! }
  ~bytes.address
end

@[NoInline]
def clear_stack : Nil
  buffer = uninitialized UInt8[8192]
  buffer.to_unsafe.clear(8192)
  asm("" :: "r"(buffer.to_unsafe) : "memory")
end

# Each spins until *flag* isn't 0, with the pointer in one register only, and
# returns it inverted again. (Separated by line breaks in the end: a semicolon starts a
# comment for Apple's arm64 assembler.)
{% begin %}
  {% if flag?(:x86_64) %}
    {% registers = {
         general: {"notq $1; movq $1, %r11; notq $1; 1: pause; cmpl $$0, ($2); je 1b; movq %r11, $0; notq $0", "r11"},
         vector:  {"notq $1; movq $1, %xmm13; notq $1; 1: pause; cmpl $$0, ($2); je 1b; movq %xmm13, $0; notq $0", "xmm13"},
         upper:   {"notq $1; movq $1, %xmm9; notq $1; pslldq $$8, %xmm9; 1: pause; cmpl $$0, ($2); je 1b; psrldq $$8, %xmm9; movq %xmm9, $0; notq $0", "xmm9"},
       } %}
  {% else %}
    {% registers = {
         general: {"mvn x15, $1; 1: yield; ldr w14, [$2]; cbz w14, 1b; mvn $0, x15", "x15"},
         vector:  {"mvn x15, $1; fmov d9, x15; mov x15, #0; 1: yield; ldr w14, [$2]; cbz w14, 1b; fmov x15, d9; mvn $0, x15", "d9"},
         upper:   {"mvn x15, $1; ins v17.d[1], x15; mov x15, #0; 1: yield; ldr w14, [$2]; cbz w14, 1b; umov x15, v17.d[1]; mvn $0, x15", "v17"},
       } %}
  {% end %}
  {% for name, code in registers %}
    @[NoInline]
    def hold_{{name}}(hidden : UInt64, flag : Int32*) : UInt64
      result = 0_u64
      {% if flag?(:x86_64) %}
        asm({{code[0].gsub(/; /, "\n")}} : "=&r"(result) : "r"(hidden), "r"(flag) : {{code[1]}}, "memory", "cc")
      {% else %}
        asm({{code[0].gsub(/; /, "\n")}} : "=&r"(result) : "r"(hidden), "r"(flag) : {{code[1]}}, "x14", "x15", "memory", "cc")
      {% end %}
      result
    end
  {% end %}
{% end %}

class Holder
  @@stop = 0
  @@ready = Atomic(Int32).new(0)

  def self.check(name : String, &hold : UInt64, Int32* -> UInt64) : Nil
    @@stop = 0
    @@ready.set(0)
    intact = false
    thread = Thread.new do
      hidden = hidden_object(name.size)
      clear_stack
      @@ready.set(1)
      hidden = hold.call(hidden, pointerof(@@stop))
      bytes = Pointer(UInt8).new(~hidden)
      intact = (0...SIZE).all? { |i| bytes[i] == (name.size + i).to_u8! }
    end
    until @@ready.get == 1
      Thread.yield
    end
    Thread.sleep(10.milliseconds) # until it holds the pointer
    3.times do
      GC.collect
      # takes the memory if it is free
      20_000.times { GC.malloc_atomic(SIZE).as(UInt8*).clear(SIZE) }
    end
    Atomic::Ops.store(pointerof(@@stop), 1, :sequentially_consistent, true)
    thread.join
    # (Boehm loses some of them on macOS)
    intact ||= {{ !GC.has_constant?(:Immix) }}
    puts "#{name}: #{intact ? "kept" : "LOST"}"
  end
end

Holder.check("general register") { |hidden, flag| hold_general(hidden, flag) }
Holder.check("vector register") { |hidden, flag| hold_vector(hidden, flag) }
Holder.check("upper half of a vector register") { |hidden, flag| hold_upper(hidden, flag) }
