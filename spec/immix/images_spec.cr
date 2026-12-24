require "../spec_helper"
require "../../src/gc/immix/roots/mach_o"
require "../../src/gc/immix/roots/pe"

# Bytes of an image as if it was loaded, written field by field.
private class ImageBytes
  getter bytes = Bytes.new(0x4000)

  def put(offset : Int, value : Int) : Nil
    IO::ByteFormat::LittleEndian.encode(value, bytes[offset, sizeof(typeof(value))])
  end

  def base : UInt8*
    bytes.to_unsafe
  end

  def address(offset : Int) : UInt64
    base.address + offset
  end
end

# Where the image was linked to run.
private LINKED = 0x1_0000_0000_u64

private def segment(image, name, at, offset, size, file_offset, prot, flags, sections) : Nil
  name.to_slice.copy_to(image.bytes + (at + 8))
  image.put(at, 0x19_u32)
  image.put(at + 4, (72 + 80 * sections).to_u32)
  image.put(at + 24, LINKED + offset)
  image.put(at + 32, size.to_u64)
  image.put(at + 40, file_offset.to_u64)
  image.put(at + 48, size.to_u64)
  image.put(at + 60, prot.to_u32)
  image.put(at + 64, sections.to_u32)
  image.put(at + 68, flags.to_u32)
end

private def section(image, at, offset, size, type) : Nil
  image.put(at + 32, LINKED + offset)
  image.put(at + 40, size.to_u64)
  image.put(at + 64, type.to_u32)
end

private def mach_image : ImageBytes
  image = ImageBytes.new
  image.put(0, 0xfeedfacf_u32)
  image.put(16, 6_u32) # commands
  at = 32
  segment(image, "__PAGEZERO", at, 0, 0x1000, 0, 0, 0, 0)
  image.put(at + 24, 0_u64)
  image.put(at + 48, 0_u64)
  at += 72
  segment(image, "__TEXT", at, 0, 0x1000, 0x7000, 5, 0, 0) # (an offset in the shared cache)
  at += 72
  segment(image, "__DATA_CONST", at, 0x1000, 0x800, 0x1000, 3, 0x10, 1)
  section(image, at + 72, 0x1000, 0x800, 0)
  at += 72 + 80
  segment(image, "__OBJC_RW", at, 0x1800, 0x800, 0x1800, 3, 0, 1)
  section(image, at + 72, 0x1800, 0x800, 0)
  at += 72 + 80
  image.put(at, 0x32_u32) # LC_BUILD_VERSION
  image.put(at + 4, 24_u32)
  at += 24
  segment(image, "__DATA", at, 0x2000, 0x1000, 0x2000, 3, 0, 4)
  at += 72
  section(image, at, 0x2000, 0x100, 0) # __data
  section(image, at + 80, 0x2100, 48, 0x13)
  section(image, at + 160, 0x2140, 20, 0x11)
  section(image, at + 240, 0x2160, 40, 0x12)
  image
end

describe GC::Immix::Roots::MachImage do
  it "finds the data that the program writes to" do
    bytes = mach_image
    image = GC::Immix::Roots::MachImage.new(bytes.base)
    image.valid?.should be_true
    image.slide.should eq(bytes.base.address &- LINKED)
    ranges = [] of {UInt64, UInt64}
    image.each_data_range { |start, stop| ranges << {start.address, stop.address} }
    ranges.should eq([{bytes.address(0x2000), bytes.address(0x2188)}])
  end

  it "rejects anything else" do
    GC::Immix::Roots::MachImage.new(Pointer(UInt8).null).valid?.should be_false
    GC::Immix::Roots::MachImage.new(ImageBytes.new.base).valid?.should be_false
  end
end

private def pe_image : ImageBytes
  image = ImageBytes.new
  image.put(0, 0x5a4d_u16)
  image.put(0x3c, 0x80_u32)
  nt = 0x80
  image.put(nt, 0x4550_u32)
  image.put(nt + 6, 4_u16)     # sections
  image.put(nt + 20, 0xf0_u16) # size of the optional header
  optional = nt + 24
  image.put(optional, 0x20b_u16)
  {
    {0x1000, 0x300, 0x60000020_u32}, # .text
    {0x2000, 0x210, 0xc0000040_u32}, # .data
    {0x3000, 0x100, 0x40000040_u32}, # .rdata
    {0x3800, 0x500, 0xc0000080_u32}, # .bss
  }.each_with_index do |(offset, size, flags), i|
    at = optional + 0xf0 + i * 40
    image.put(at + 8, size.to_u32)
    image.put(at + 12, offset.to_u32)
    image.put(at + 36, flags)
  end
  image
end

describe GC::Immix::Roots::PeImage do
  it "finds the sections that the program writes to" do
    bytes = pe_image
    image = GC::Immix::Roots::PeImage.new(bytes.base)
    image.valid?.should be_true
    ranges = [] of {UInt64, UInt64}
    image.each_writable_section { |start, stop| ranges << {start.address, stop.address} }
    ranges.should eq([
      {bytes.address(0x2000), bytes.address(0x2210)},
      {bytes.address(0x3800), bytes.address(0x3d00)},
    ])
  end

  it "rejects anything else" do
    GC::Immix::Roots::PeImage.new(Pointer(UInt8).null).valid?.should be_false
    GC::Immix::Roots::PeImage.new(ImageBytes.new.base).valid?.should be_false
  end
end
