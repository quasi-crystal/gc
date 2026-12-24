# ELF: the loader lists the modules with their segments.
require "c/link"

lib LibGCImmix
  PT_LOAD = 1
  PF_W    = 2
end

module GC::Immix
  module Roots
    # The writable segments (`.data`, `.bss`) of all modules.
    private def self.each_static_range(&) : Nil
      LibC.dl_iterate_phdr(->(info : LibC::DlPhdrInfo*, _size : LibC::SizeT, _data : Void*) {
        Roots.add_module(info)
        0
      }, nil)
    end

    # :nodoc:
    def self.add_module(info : LibC::DlPhdrInfo*) : Nil
      each_writable_segment(info) { |start, stop| add_static(start, stop) }
    end

    private def self.each_writable_segment(info : LibC::DlPhdrInfo*, & : UInt8*, UInt8* ->) : Nil
      i = 0
      while i < info.value.phnum
        phdr = info.value.phdr + i
        if phdr.value.type == LibGCImmix::PT_LOAD && phdr.value.flags & LibGCImmix::PF_W != 0
          start = Pointer(UInt8).new(info.value.addr &+ phdr.value.vaddr)
          yield start, start + phdr.value.memsz
        end
        i += 1
      end
    end

    # Whether the static variable at *address* belongs to the executable, not to a
    # shared library.
    def self.in_executable?(address : UInt64) : Bool
      # The callback replaces the address with 1 or 0. (The stdlib's binding has no
      # return value.)
      result = address
      LibC.dl_iterate_phdr(->(info : LibC::DlPhdrInfo*, _size : LibC::SizeT, data : Void*) {
        value = data.as(UInt64*)
        value.value = Roots.contains?(info, value.value) ? 1_u64 : 0_u64
        1 # the first module is the executable: ends the iteration
      }, pointerof(result).as(Void*))
      result == 1
    end

    # :nodoc:
    def self.contains?(info : LibC::DlPhdrInfo*, address : UInt64) : Bool
      each_writable_segment(info) do |start, stop|
        return true if start.address <= address < stop.address
      end
      false
    end
  end
end
