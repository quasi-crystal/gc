# For systems that can't move pages from one address to another and leave the
# source mapped.
module GC::Immix
  module OS
    @[AlwaysInline]
    def self.can_move? : Bool
      false
    end

    # Moves the contents of [*from*, *from* + *size*) to *to*; *from* reads as zero
    # afterwards. (Not used: `Heap` copies huge objects itself if `can_move?` is
    # false.)
    def self.move(from : UInt8*, to : UInt8*, size : UInt64) : Nil
      Debug.fatal("cannot commit %zu bytes", size) unless commit(to, size)
      LibGCImmix.memcpy(to, from, size)
      LibGCImmix.memset(from, 0, size) unless discard(from, size)
    end

    # There are no huge pages, or nothing to ask for.
    @[AlwaysInline]
    def self.use_huge_pages(ptr : UInt8*, size : UInt64) : Nil
    end

    @[AlwaysInline]
    def self.avoid_huge_pages(ptr : UInt8*, size : UInt64) : Nil
    end
  end
end
