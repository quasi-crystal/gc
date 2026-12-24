require "c/stdlib"
require "c/string"

# C bindings the stdlib's `LibC` doesn't provide; kept in a separate lib to
# avoid clashing with user or stdlib definitions. What only some systems have is
# next to its use.
lib LibGCImmix
  fun abort : NoReturn
  fun atexit(func : ->) : LibC::Int
  fun memset(dest : Void*, c : LibC::Int, n : LibC::SizeT) : Void*
  fun memcpy(dest : Void*, src : Void*, n : LibC::SizeT) : Void*
  fun memmove(dest : Void*, src : Void*, n : LibC::SizeT) : Void*

  # *rw*: 0 = read, 1 = write; *locality*: 0 (none) to 3 (keep in all
  # caches); *cache_type*: 1 = data.
  fun prefetch = "llvm.prefetch.p0"(address : Void*, rw : Int32, locality : Int32, cache_type : Int32)
end
