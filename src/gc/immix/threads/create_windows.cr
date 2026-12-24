# Threads on Windows. There is no `fork`.
require "c/process"

lib LibGCImmix
  THREAD_ACCESS = 0x0010004a # SYNCHRONIZE, THREAD_QUERY_INFORMATION, _GET_CONTEXT, _SUSPEND_RESUME
end

module GC::Immix
  # :nodoc:
  record ThreadStart, start : Void* -> LibC::UInt, arg : Void*

  module Threads
    # Creates a thread that registers itself with the collector; the parameters
    # are those of `_beginthreadex`. Null (and `errno`) on failure.
    def self.create(security : Void*, stack_size : LibC::UInt, start : Void* -> LibC::UInt, arg : Void*,
                    flags : LibC::UInt, id : LibC::UInt*) : Void*
      data = LibC.malloc(sizeof(ThreadStart)).as(ThreadStart*)
      Debug.fatal("malloc of ThreadStart failed") if data.null?
      data.value = ThreadStart.new(start, arg)
      add_pending_root(arg)

      handle = LibC._beginthreadex(security, stack_size, ->(data : Void*) {
        info = data.as(ThreadStart*).value
        LibC.free(data)
        Threads.run_registered(info.arg) { info.start.call(info.arg) }
      }, data.as(Void*), flags, id)

      if handle.null?
        lock
        remove_pending_root(arg)
        unlock
        LibC.free(data.as(Void*))
      end
      handle
    end

    # Called once, when the heap is initialized.
    def self.setup : Nil
      OS.create_semaphore
    end

    private def self.identify_thread(state : ThreadState*) : Nil
      process = LibC.GetCurrentProcess
      # (`GetCurrentThread` is the same number in every thread)
      if LibC.DuplicateHandle(process, LibC.GetCurrentThread, process, out handle, LibGCImmix::THREAD_ACCESS, 0, 0) == 0
        Debug.fatal("DuplicateHandle failed: %u", LibC.GetLastError)
      end
      state.value.handle = handle.as(Void*)

      environment = 0_u64
      {% if flag?(:x86_64) %}
        asm("movq %gs:0x30, $0" : "=r"(environment) ::: "volatile")
      {% else %}
        asm("mov $0, x18" : "=r"(environment) ::: "volatile")
      {% end %}
      state.value.environment = Pointer(UInt8).new(environment)
    end

    private def self.release_thread(state : ThreadState*) : Nil
      OS.keep_error { LibC.CloseHandle(state.value.handle.as(LibC::HANDLE)) }
    end
  end
end
