# PE, as loaded by Windows. Reading images needs nothing from Windows, so that specs
# can do it anywhere; the rest is at the end.
module GC::Immix
  module Roots
    # A loaded module, given by its base address.
    struct PeImage
      DOS_MAGIC        =     0x5a4d_u16 # "MZ"
      SIGNATURE        = 0x00004550_u32 # "PE"
      PE32_PLUS        =     0x020b_u16
      SECTION_SIZE     =             40
      SECTION_READ     = 0x40000000_u32
      SECTION_WRITE    = 0x80000000_u32
      FILE_HEADER_SIZE =             24 # with the signature

      def initialize(@base : UInt8*)
      end

      private def headers : UInt8*
        @base + (@base + 0x3c).as(UInt32*).value
      end

      def valid? : Bool
        !@base.null? && @base.as(UInt16*).value == DOS_MAGIC && headers.as(UInt32*).value == SIGNATURE &&
          (headers + FILE_HEADER_SIZE).as(UInt16*).value == PE32_PLUS
      end

      # Yields the start and end of each section that the program can write to.
      def each_writable_section(& : UInt8*, UInt8* ->) : Nil
        sections = (headers + 6).as(UInt16*).value
        section = headers + FILE_HEADER_SIZE + (headers + 20).as(UInt16*).value
        wanted = SECTION_READ | SECTION_WRITE
        while sections > 0
          if (section + 36).as(UInt32*).value & wanted == wanted
            start = @base + (section + 12).as(UInt32*).value
            yield start, start + (section + 8).as(UInt32*).value
          end
          section += SECTION_SIZE
          sections &-= 1
        end
      end
    end

    {% if flag?(:win32) %}
      MAX_MODULES = 1024

      # The writable sections of all modules.
      private def self.each_static_range(&) : Nil
        own = own_module
        yield_sections(own) { |start, stop| yield start, stop }

        # (Reads the loader's list without taking its lock, so it can fail while
        # that is changing.)
        modules = uninitialized StaticArray(UInt8*, MAX_MODULES)
        size = 0_u32
        found = OS.keep_error do
          (1..10).any? do
            LibGCImmix.K32EnumProcessModules(LibC.GetCurrentProcess, modules.to_unsafe, sizeof(typeof(modules)), pointerof(size)) != 0
          end
        end
        Debug.fatal("cannot list the modules of the process") unless found
        count = Math.min(size.unsafe_div(sizeof(UInt8*)), MAX_MODULES)
        i = 0
        while i < count
          base = modules.to_unsafe[i]
          yield_sections(base) { |start, stop| yield start, stop } unless base == own
          i += 1
        end
      end

      # Yields the parts of the writable sections that can be read: a program can
      # change the protection of its pages.
      private def self.yield_sections(base : UInt8*, &) : Nil
        image = PeImage.new(base)
        return unless image.valid?
        image.each_writable_section do |start, stop|
          while start < stop
            break if LibC.VirtualQuery(start.as(Void*), out info, sizeof(LibC::MEMORY_BASIC_INFORMATION)) == 0
            region_stop = info.baseAddress.as(UInt8*) + info.regionSize
            last = Math.min(stop, region_stop)
            if info.state == LibC::MEM_COMMIT && info.protect & LibGCImmix::PAGE_READABLE != 0 && info.protect & LibGCImmix::PAGE_GUARD == 0
              yield start, last
            end
            start = last
          end
        end
      end

      # The base address of the module of this code.
      private def self.own_module : UInt8*
        LibC.VirtualQuery(pointerof(@@static_ranges).as(Void*), out info, sizeof(LibC::MEMORY_BASIC_INFORMATION))
        info.allocationBase.as(UInt8*)
      end
    {% end %}
  end
end

{% if flag?(:win32) %}
  lib LibGCImmix
    PAGE_READABLE =  0xee # PAGE_READONLY, _READWRITE, _WRITECOPY, and the same with _EXECUTE
    PAGE_GUARD    = 0x100

    fun K32EnumProcessModules(process : Void*, modules : UInt8**, size : UInt32, needed : UInt32*) : Int32
  end
{% end %}
