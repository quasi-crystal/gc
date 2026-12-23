# `Heap` fills the memory of large and huge objects itself, outside of the lock.
# These do it at once, for the specs and tests of the spaces.
struct GC::Immix::LargeObjectSpace
  def alloc(pages : Int, atomic : Bool, limit : Int, clear : Bool = !atomic) : UInt32
    page, clean = alloc(pages.to_u32, limit.to_u64)
    return page if page == 0
    page_address(page).clear(pages.to_i64 << PAGE_SHIFT) if clear && !clean
    scan(page) unless atomic
    page
  end

  def grow(page : UInt32, pages : Int, limit : Int) : Bool
    old = pages(page)
    grown, clean = try_grow(page, pages.to_u32, limit.to_u64)
    page_address(page &+ old).clear((pages.to_i64 - old) << PAGE_SHIFT) if grown && !clean
    grown
  end
end

struct GC::Immix::HugeSpace
  def alloc(size : UInt64, atomic : Bool, limit : UInt64, clear : Bool = !atomic) : HugeSlot*
    s, dirty = alloc(size, limit)
    return s if s.null?
    Pointer(UInt8).new(s.value.start).clear(dirty) if clear
    scan(s) unless atomic
    s
  end

  def grow(s : HugeSlot*, size : UInt64, limit : UInt64) : Bool
    old = s.value.size
    grown, dirty = try_grow(s, size, limit)
    Pointer(UInt8).new(s.value.start + old).clear(dirty) if grown
    grown
  end

  def move(s : HugeSlot*, size : UInt64, limit : UInt64) : HugeSlot*
    old = s.value.size
    unless GC::Immix::OS.can_move?
      target = alloc(size, s.value.flags & HugeSlot::ATOMIC != 0, limit)
      return target if target.null?
      Pointer(UInt8).new(target.value.start).copy_from(Pointer(UInt8).new(s.value.start), old)
      free(s)
      return target
    end
    target, dirty = relocate(s, size, limit)
    Pointer(UInt8).new(target.value.start + old).clear(dirty) unless target.null?
    target
  end
end
