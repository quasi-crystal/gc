# Mach-O, as loaded by dyld. Reading images needs nothing from Darwin, so that specs
# can do it anywhere; the rest is at the end.
module GC::Immix
  module Roots
    # A loaded image, given by the address of its header.
    struct MachImage
      MAGIC             = 0xfeedfacf_u32
      HEADER_SIZE       =             32
      SEGMENT_COMMAND   =       0x19_u32 # LC_SEGMENT_64
      SEGMENT_SIZE      =             72 # without its sections
      SECTION_SIZE      =             80
      PROT_WRITE        =          2_u32
      SEGMENT_READ_ONLY =       0x10_u32 # read-only once dyld has bound it (`__DATA_CONST`)

      def initialize(@header : UInt8*)
      end

      def valid? : Bool
        !@header.null? && u32(@header) == MAGIC
      end

      private def u32(pointer : UInt8*) : UInt32
        pointer.as(UInt32*).value
      end

      private def u64(pointer : UInt8*) : UInt64
        pointer.as(UInt64*).value
      end

      private def each_segment(& : UInt8* ->) : Nil
        commands = u32(@header + 16)
        command = @header + HEADER_SIZE
        while commands > 0
          yield command if u32(command) == SEGMENT_COMMAND
          command += u32(command + 4)
          commands &-= 1
        end
      end

      # How far the image is from the addresses it was linked for: the header is at
      # the start of `__TEXT`. (That is not always at file offset 0: images in the
      # shared cache of system libraries have offsets in the cache's file.)
      def slide : UInt64
        each_segment do |segment|
          return @header.address &- u64(segment + 24) if name?(segment + 8, "__TEXT", 7) # with the 0
        end
        0_u64
      end

      # Yields the start and end of the data in each segment that programs keep their
      # variables in: `__DATA`, `__DATA_DIRTY` and so on, unless it is read-only.
      # (Boehm goes by the name, too. What else is writable belongs to the runtimes of
      # Objective-C and Swift, or holds signed pointers.)
      def each_data_range(& : UInt8*, UInt8* ->) : Nil
        slide = self.slide
        each_segment do |segment|
          next if u32(segment + 60) & PROT_WRITE == 0 || u32(segment + 68) & SEGMENT_READ_ONLY != 0
          next unless name?(segment + 8, "__DATA", 6)
          start = UInt64::MAX
          stop = 0_u64
          each_section_of(segment) do |section|
            address = u64(section + 32)
            size = u64(section + 40)
            next if size == 0
            start = address if address < start
            stop = address &+ size if address &+ size > stop
          end
          yield Pointer(UInt8).new(start &+ slide), Pointer(UInt8).new(stop &+ slide) if start < stop
        end
      end

      # Whether the first *size* bytes at *name* are those of *expected*.
      private def name?(name : UInt8*, expected : String, size : Int32) : Bool
        bytes = expected.to_unsafe
        i = 0
        while i < size
          return false if name[i] != bytes[i]
          i &+= 1
        end
        true
      end

      private def each_section_of(segment : UInt8*, & : UInt8* ->) : Nil
        sections = u32(segment + 64)
        section = segment + SEGMENT_SIZE
        while sections > 0
          yield section
          section += SECTION_SIZE
          sections &-= 1
        end
      end
    end

    {% if flag?(:darwin) %}
      # The variables of all images, those of the system included: a C
      # library may hold a pointer that the program gave it.
      private def self.each_static_range(&) : Nil
        i = 0_u32
        # (the count can change: a null header is past the end)
        while i < LibGCImmix._dyld_image_count
          image = MachImage.new(LibGCImmix._dyld_get_image_header(i))
          image.each_data_range { |start, stop| yield start, stop } if image.valid?
          i &+= 1
        end
      end
    {% end %}
  end
end

{% if flag?(:darwin) %}
  lib LibGCImmix
    fun _dyld_image_count : UInt32
    fun _dyld_get_image_header(index : UInt32) : UInt8*
  end
{% end %}
