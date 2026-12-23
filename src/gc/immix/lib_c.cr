require "c/link"
require "c/pthread"
require "c/stdlib"
require "c/string"
require "c/sys/mman"
require "c/unistd"

# C bindings the stdlib's `LibC` doesn't provide; kept in a separate lib to
# avoid clashing with user or stdlib definitions.
lib LibGCImmix
  MAP_NORESERVE    = 0x4000
  MADV_NOHUGEPAGE  =     15
  MREMAP_MAYMOVE   =      1
  MREMAP_FIXED     =      2
  MREMAP_DONTUNMAP =      4
  SIG_BLOCK        =      0
  SIG_UNBLOCK      =      1
  PT_LOAD          =      1
  PT_TLS           =      7
  PF_W             =      2
  RLIMIT_AS        =      9
  ENOMEM           =     12
  EFAULT           =     14
  SC_PAGESIZE      =     30
  SC_PHYS_PAGES    =     85
  SYS_FUTEX        = {{ flag?(:aarch64) ? 98 : 202 }}
  FUTEX_WAIT       = 128 # FUTEX_PRIVATE_FLAG
  FUTEX_WAKE       = 129

  # The C struct. The stdlib's `LibC::DlPhdrInfo` for musl ends after `phnum`.
  struct DlPhdrInfo
    addr : LibC::Elf_Addr
    name : LibC::Char*
    phdr : LibC::Elf_Phdr*
    phnum : LibC::Elf_Half
    adds : LibC::ULongLong
    subs : LibC::ULongLong
    tls_modid : LibC::SizeT
    tls_data : Void*
  end

  fun __errno_location : LibC::Int*
  fun abort : NoReturn
  fun mincore(address : Void*, size : LibC::SizeT, vec : UInt8*) : LibC::Int
  fun atexit(func : ->) : LibC::Int
  fun backtrace(buffer : Void**, size : LibC::Int) : LibC::Int
  fun backtrace_symbols_fd(buffer : Void**, size : LibC::Int, fd : LibC::Int) : Nil
  fun syscall(number : LibC::Long, ...) : LibC::Long
  fun sched_getaffinity(pid : LibC::PidT, size : LibC::SizeT, mask : Void*) : LibC::Int
  fun memset(dest : Void*, c : LibC::Int, n : LibC::SizeT) : Void*
  fun mremap(old_address : Void*, old_size : LibC::SizeT, new_size : LibC::SizeT, flags : LibC::Int, ...) : Void*
  fun memcpy(dest : Void*, src : Void*, n : LibC::SizeT) : Void*
  fun memmove(dest : Void*, src : Void*, n : LibC::SizeT) : Void*

  # *rw*: 0 = read, 1 = write; *locality*: 0 (none) to 3 (keep in all
  # caches); *cache_type*: 1 = data.
  fun prefetch = "llvm.prefetch.p0"(address : Void*, rw : Int32, locality : Int32, cache_type : Int32)
end
