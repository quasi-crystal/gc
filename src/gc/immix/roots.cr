module GC::Immix
  # Conservative roots that don't depend on the stdlib: static data of all
  # loaded modules, the current thread's TLS, its registers and its stack.
  module Roots
    @@static_ranges = uninitialized Stack(ScanRange)

    def self.setup : Bool
      @@static_ranges.setup(Layout::ROOTS_STACK_SIZE)
    end

    # Records the writable segments (`.data`, `.bss`) of all loaded modules
    # and the current thread's TLS. Must be called before stopping the world:
    # `dl_iterate_phdr` takes the dynamic loader lock, which a suspended
    # thread may hold.
    def self.collect_static : Nil
      @@static_ranges.clear
      LibC.dl_iterate_phdr(->(info : LibC::DlPhdrInfo*, _size : LibC::SizeT, _data : Void*) {
        Roots.add_module(info)
        0
      }, nil)
    end

    def self.scan_static : Nil
      i = 0_u64
      while i < @@static_ranges.size
        range = @@static_ranges[i]
        Heap.scan_range(range.start, range.stop)
        i &+= 1
      end
    end

    # :nodoc:
    def self.add_module(info : LibC::DlPhdrInfo*) : Nil
      base = info.value.addr
      i = 0
      while i < info.value.phnum
        phdr = info.value.phdr + i
        case phdr.value.type
        when LibGCImmix::PT_LOAD
          if phdr.value.flags & LibGCImmix::PF_W != 0
            start = Pointer(UInt8).new(base &+ phdr.value.vaddr)
            @@static_ranges.push(ScanRange.new(start, start + phdr.value.memsz))
          end
        when LibGCImmix::PT_TLS
          if tls = Roots.tls_data(info)
            start = tls.as(UInt8*)
            @@static_ranges.push(ScanRange.new(start, start + phdr.value.memsz))
          end
        end
        i += 1
      end
    end

    # The calling thread's TLS block of a module, or null if it has none.
    def self.tls_data(info : LibC::DlPhdrInfo*) : Void*
      info.as(LibGCImmix::DlPhdrInfo*).value.tls_data
    end

    # Stores the callee-saved registers (may hold the only reference to an
    # object) and the stack pointer into *buffer* (12 words).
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
      {% elsif flag?(:aarch64) %}
        asm("
          stp x19, x20, [$0]
          stp x21, x22, [$0, #16]
          stp x23, x24, [$0, #32]
          stp x25, x26, [$0, #48]
          stp x27, x28, [$0, #64]
          mov x9, sp
          stp x29, x9, [$0, #80]
        " :: "r"(buffer) : "x9", "memory")
      {% else %}
        {% raise "gc: unsupported architecture" %}
      {% end %}
    end

    # Scans from the current stack pointer up to *bottom* (the highest
    # address), including the callee-saved registers.
    @[NoInline]
    def self.scan_current_stack(bottom : Void*) : Nil
      registers = uninitialized StaticArray(UInt64, 12)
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

    def self.current_thread_stack_bottom : Void*
      attr = uninitialized LibC::PthreadAttrT
      return Pointer(Void).null unless LibC.pthread_getattr_np(LibC.pthread_self, pointerof(attr)) == 0
      address = Pointer(Void).null
      size = LibC::SizeT.new(0)
      unless LibC.pthread_attr_getstack(pointerof(attr), pointerof(address), pointerof(size)) == 0
        LibC.pthread_attr_destroy(pointerof(attr))
        return Pointer(Void).null
      end
      LibC.pthread_attr_destroy(pointerof(attr))
      (address.as(UInt8*) + size).as(Void*)
    end
  end
end
