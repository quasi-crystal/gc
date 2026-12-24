module GC::Immix
  # Conservative roots that don't depend on the stdlib: static data of all
  # loaded modules, the current thread's registers and its stack. Thread-local
  # variables aren't roots, as with Boehm: not all systems tell where they are, and
  # Darwin frees them before a thread can unregister itself.
  #
  # The files in `roots/` read the formats of executables, and define
  # `each_static_range`, which yields the writable static data of all modules.
  module Roots
    @@static_ranges = uninitialized Stack(ScanRange)

    def self.setup : Bool
      @@static_ranges.setup(Layout::ROOTS_STACK_SIZE)
    end

    # Records the writable static data of all loaded modules. Must be called
    # before stopping the world: this may take the lock of the loader, which a
    # stopped thread may hold.
    def self.collect_static : Nil
      @@static_ranges.clear
      each_static_range { |start, stop| add_static(start, stop) }
    end

    # :nodoc:
    def self.add_static(start : UInt8*, stop : UInt8*) : Nil
      @@static_ranges.push(ScanRange.new(start, stop)) if start < stop
    end

    def self.scan_static : Nil
      i = 0_u64
      while i < @@static_ranges.size
        range = @@static_ranges[i]
        Heap.scan_range(range.start, range.stop)
        i &+= 1
      end
    end

    # The registers that `spill_registers` stores, in words.
    {% if flag?(:win32) && flag?(:x86_64) %}
      SPILLED_WORDS = 30
    {% elsif flag?(:aarch64) %}
      SPILLED_WORDS = 20
    {% else %}
      SPILLED_WORDS = 12
    {% end %}

    # Stores the callee-saved registers (may hold the only reference to an
    # object) and the stack pointer into *buffer* (`SPILLED_WORDS`, zeroed). A
    # compiler may move pointers in vector registers, so those count too.
    @[AlwaysInline]
    def self.spill_registers(buffer : UInt64*) : Nil
      {% if flag?(:x86_64) %}
        asm("
          movq %rbx, 0($0)
          movq %rbp, 8($0)
          movq %r12, 16($0)
          movq %r13, 24($0)
          movq %r14, 32($0)
          movq %r15, 40($0)
          movq %rsp, 48($0)
        " :: "r"(buffer) : "memory")
        {% if flag?(:win32) %}
          asm("
            movq %rdi, 56($0)
            movq %rsi, 64($0)
            movups %xmm6, 80($0)
            movups %xmm7, 96($0)
            movups %xmm8, 112($0)
            movups %xmm9, 128($0)
            movups %xmm10, 144($0)
            movups %xmm11, 160($0)
            movups %xmm12, 176($0)
            movups %xmm13, 192($0)
            movups %xmm14, 208($0)
            movups %xmm15, 224($0)
          " :: "r"(buffer) : "memory")
        {% end %}
      {% elsif flag?(:aarch64) %}
        asm("
          stp x19, x20, [$0]
          stp x21, x22, [$0, #16]
          stp x23, x24, [$0, #32]
          stp x25, x26, [$0, #48]
          stp x27, x28, [$0, #64]
          mov x9, sp
          stp x29, x9, [$0, #80]
          stp d8, d9, [$0, #96]
          stp d10, d11, [$0, #112]
          stp d12, d13, [$0, #128]
          stp d14, d15, [$0, #144]
        " :: "r"(buffer) : "x9", "memory")
      {% else %}
        {% raise "gc: unsupported architecture" %}
      {% end %}
    end

    # Scans from the current stack pointer up to *bottom* (the highest
    # address), including the callee-saved registers.
    @[NoInline]
    def self.scan_current_stack(bottom : Void*) : Nil
      registers = uninitialized StaticArray(UInt64, SPILLED_WORDS)
      spill_registers(registers.to_unsafe)
      Heap.scan_running_stack(registers.to_unsafe.as(UInt8*), bottom.as(UInt8*))
    end

    CLEAR_STACK_SIZE = 16 << 10

    # Zeroes the stack below the caller: dead frames of a just-finished
    # collection hold addresses of likely-dead objects that later scans may
    # still see (e.g. a signal handler whose frame doesn't overwrite them).
    # Like Boehm's `GC_clear_stack`.
    @[NoInline]
    def self.clear_stack : Nil
      buffer = uninitialized StaticArray(UInt8, CLEAR_STACK_SIZE)
      LibGCImmix.memset(buffer.to_unsafe.as(Void*), 0, CLEAR_STACK_SIZE)
      # the buffer is "used", so the memset stays
      asm("" :: "r"(buffer.to_unsafe) : "memory")
    end

    # The highest address of the calling thread's stack; null if unknown.
    def self.current_thread_stack_bottom : Void*
      {% if flag?(:win32) %}
        # (the limits of the current fiber, which the stdlib keeps up to date)
        LibC.GetCurrentThreadStackLimits(out _, out high)
        Pointer(Void).new(high)
      {% elsif flag?(:darwin) %}
        LibC.pthread_get_stackaddr_np(LibC.pthread_self)
      {% elsif flag?(:openbsd) %}
        stack = uninitialized LibC::StackT
        return Pointer(Void).null unless LibC.pthread_stackseg_np(LibC.pthread_self, pointerof(stack)) == 0
        stack.ss_sp # (the top, unlike elsewhere)
      {% else %}
        attr = uninitialized LibC::PthreadAttrT
        {% if flag?(:linux) %}
          return Pointer(Void).null unless LibC.pthread_getattr_np(LibC.pthread_self, pointerof(attr)) == 0
        {% else %}
          return Pointer(Void).null unless LibC.pthread_attr_init(pointerof(attr)) == 0
          unless LibC.pthread_attr_get_np(LibC.pthread_self, pointerof(attr)) == 0
            LibC.pthread_attr_destroy(pointerof(attr))
            return Pointer(Void).null
          end
        {% end %}
        address = Pointer(Void).null
        size = LibC::SizeT.new(0)
        unless LibC.pthread_attr_getstack(pointerof(attr), pointerof(address), pointerof(size)) == 0
          LibC.pthread_attr_destroy(pointerof(attr))
          return Pointer(Void).null
        end
        LibC.pthread_attr_destroy(pointerof(attr))
        (address.as(UInt8*) + size).as(Void*)
      {% end %}
    end
  end
end

{% if flag?(:win32) %}
  require "./roots/pe"
{% elsif flag?(:darwin) %}
  require "./roots/mach_o"
{% else %}
  require "./roots/elf"
{% end %}
